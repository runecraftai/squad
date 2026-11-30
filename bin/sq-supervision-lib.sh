# shellcheck shell=bash
# Shared "supervision missing" predicate.
# Usage: . bin/sq-supervision-lib.sh
#
# Reports whether a Squad base needs supervision because it has in-flight
# work (a state/<id>.meta exists), and whether its sentry has a fresh liveness
# beacon
# (state/.last-sentry-beat, touched every poll cycle, within the grace window).
# bin/sq-turnend-guard.sh uses the PID-strict fm_sentry_healthy from
# bin/sq-stand-to-lib.sh for its block decision. bin/sq-guard.sh uses the model-aware
# fm_sentry_supervision_verdict (also in bin/sq-stand-to-lib.sh): under the Claude
# Stop auto-arm model, where the sentry only runs between turns, a fresh beacon
# with no live sentry is healthy; under persistent-sentry harnesses a live
# identity-matched sentry is still required. The status fields here retain the
# beacon-age details used in their messages.

# Portable mtime; Linux stat lacks -f, macOS stat lacks -c.
fm_sup_stat_mtime() {
  if [ "$(uname)" = Darwin ]; then
    stat -f %m "$1" 2>/dev/null
  else
    stat -c %Y "$1" 2>/dev/null
  fi
}

# fm_supervision_status <state-dir> [grace-seconds]
# Populates, for the state dir at $1:
#   SQUAD_SUP_IN_FLIGHT      count of state/*.meta (in-flight tasks)
#   SQUAD_SUP_SOURCES        count of registered process-to-event sources
#   SQUAD_SUP_NEEDED         true/false - in-flight work or a registered event
#                         source (a source is a wait on an external process, not
#                         a task, so it has no metadata)
#   SQUAD_SUP_WATCHER_FRESH  true/false - a sentry beacon within the grace window
#   SQUAD_SUP_BEACON_DESC    human-readable beacon age, for banners ("never" if absent)
#   SQUAD_SUP_QUEUE_PENDING  true/false - state/.stand-to-queue has unread records
# grace-seconds defaults to $SQUAD_GUARD_GRACE, then 300, matching sq-guard.sh.
# Always returns 0; callers read the vars, or use fm_supervision_unhealthy below.
fm_supervision_status() {
  local state=$1 grace=${2:-${SQUAD_GUARD_GRACE:-300}} meta source beat m age
  SQUAD_SUP_IN_FLIGHT=0
  SQUAD_SUP_NEEDED=false
  SQUAD_SUP_WATCHER_FRESH=false
  SQUAD_SUP_BEACON_DESC=never
  SQUAD_SUP_QUEUE_PENDING=false

  for meta in "$state"/*.meta; do
    [ -e "$meta" ] || continue
    SQUAD_SUP_IN_FLIGHT=$((SQUAD_SUP_IN_FLIGHT + 1))
  done
  SQUAD_SUP_SOURCES=0
  for source in "$state"/procevent/*.source; do
    [ -e "$source" ] || continue
    SQUAD_SUP_SOURCES=$((SQUAD_SUP_SOURCES + 1))
  done
  if [ "$SQUAD_SUP_IN_FLIGHT" -gt 0 ] \
    || [ "$SQUAD_SUP_SOURCES" -gt 0 ]; then
    SQUAD_SUP_NEEDED=true
  fi

  beat="$state/.last-sentry-beat"
  if [ -e "$beat" ]; then
    m=$(fm_sup_stat_mtime "$beat")
    if [ -n "$m" ]; then
      age=$(( $(date +%s) - m ))
      SQUAD_SUP_BEACON_DESC="${age}s ago"
      [ "$age" -lt "$grace" ] && SQUAD_SUP_WATCHER_FRESH=true
    else
      # shellcheck disable=SC2034 # Read by callers (sq-guard.sh) after sourcing.
      SQUAD_SUP_BEACON_DESC=unknown
    fi
  fi

  # shellcheck disable=SC2034 # Read by callers (sq-guard.sh) after sourcing.
  [ -s "$state/.stand-to-queue" ] && SQUAD_SUP_QUEUE_PENDING=true
  return 0
}

# fm_supervision_needed <state-dir> [grace-seconds]
# Exit 0 (true) exactly when the base needs a sentry.
fm_supervision_needed() {
  fm_supervision_status "$@"
  [ "$SQUAD_SUP_NEEDED" = true ]
}

# fm_supervision_unhealthy <state-dir> [grace-seconds]
# Exit 0 (true) exactly when supervision is needed and no sentry has a fresh
# beacon. Exit 1 (false) otherwise.
fm_supervision_unhealthy() {
  fm_supervision_status "$@"
  [ "$SQUAD_SUP_NEEDED" = true ] && [ "$SQUAD_SUP_WATCHER_FRESH" = false ]
}

# --- event-path degradation record ------------------------------------------
#
# The sentry's push event path is a latency optimization, never the supervision
# backstop: while it is down the ordinary poll loop still runs. That is exactly
# why switching it off quietly is a lie - the unit looks supervised while the
# sub-second escalation path is gone. This record is the single owner of that
# state, written by bin/sq-sentry.sh and read by the guard and health surfaces.
#
# state/.event-path-degraded holds one "key=value" line per field: status
# (always "degraded"), backend, failures (consecutive event-path failures that
# crossed the threshold), reason (one line, control characters stripped), since
# (epoch of the failure that crossed it), and checked (epoch a live sentry last
# confirmed the record). A record older than the grace window is not current:
# the sentry that wrote it is gone, so callers report the missing sentry rather
# than a stale path claim.
EVENT_PATH_RECORD_NAME=.event-path-degraded

# fm_event_path_record_write <state-dir> <backend> <failures> <reason> <since>
# Publish (or refresh, keeping <since>) the degradation record. Always returns 0:
# a reporting failure must never take supervision down with it.
fm_event_path_record_write() {
  local state=$1 backend=$2 failures=$3 reason=$4 since=$5 file tmp
  file="$state/$EVENT_PATH_RECORD_NAME"
  tmp="$file.tmp.$$"
  printf 'status=degraded\nbackend=%s\nfailures=%s\nreason=%s\nsince=%s\nchecked=%s\n' \
    "$(fm_event_path_clean "$backend")" \
    "$failures" \
    "$(fm_event_path_clean "$reason")" \
    "$since" \
    "$(date +%s)" > "$tmp" 2>/dev/null && mv -f "$tmp" "$file" 2>/dev/null
  rm -f "$tmp" 2>/dev/null || true
  return 0
}

# fm_event_path_clean <text>: one record-safe line, bounded, no control bytes.
fm_event_path_clean() {
  printf '%s' "$1" | tr '\t\r\n' '   ' | tr -d '[:cntrl:]' | cut -c1-400
}

# state/.event-path-confirmed holds the backend:session keys whose capability
# probe passed, one per line, most recent last. Confirmation belongs to each key,
# not to one sentry process, so a restarted sentry honours it, and a switch to
# another push window does not demote a confirmed key. The set is bounded: the
# oldest key is evicted past EVENT_PATH_CONFIRMED_MAX.
EVENT_PATH_CONFIRMED_NAME=.event-path-confirmed
EVENT_PATH_CONFIRMED_MAX=8

# fm_event_path_confirmed_read <state-dir>: print the most recently confirmed key, or nothing.
fm_event_path_confirmed_read() {
  local file line key=""
  file="$1/$EVENT_PATH_CONFIRMED_NAME"
  [ -e "$file" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    [ -z "$line" ] || key=$line
  done < "$file" 2>/dev/null
  printf '%s' "$key"
}

# fm_event_path_confirmed_has <state-dir> <backend:session>: 0 when that key's
# capability probe passed and is still remembered.
fm_event_path_confirmed_has() {
  local file line
  file="$1/$EVENT_PATH_CONFIRMED_NAME"
  [ -e "$file" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    [ "$line" = "$2" ] && return 0
  done < "$file" 2>/dev/null
  return 1
}

# fm_event_path_confirmed_write <state-dir> <backend:session>: record the key a
# capability probe just passed for, moving it to the most-recent slot and keeping
# at most EVENT_PATH_CONFIRMED_MAX keys. Always returns 0.
fm_event_path_confirmed_write() {
  local state=$1 key file tmp line start=0
  local keys=()
  key=$(fm_event_path_clean "$2")
  file="$state/$EVENT_PATH_CONFIRMED_NAME"
  tmp="$file.tmp.$$"
  if [ -e "$file" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      line=$(fm_event_path_clean "$line")
      if [ -n "$line" ] && [ "$line" != "$key" ]; then
        keys+=("$line")
      fi
    done < "$file" 2>/dev/null
  fi
  keys+=("$key")
  if [ "${#keys[@]}" -gt "$EVENT_PATH_CONFIRMED_MAX" ]; then
    start=$(( ${#keys[@]} - EVENT_PATH_CONFIRMED_MAX ))
  fi
  printf '%s\n' "${keys[@]:$start}" > "$tmp" 2>/dev/null && mv -f "$tmp" "$file" 2>/dev/null
  rm -f "$tmp" 2>/dev/null || true
  return 0
}

# fm_event_path_record_clear <state-dir>: drop the record and its abandoned
# temp files. Always returns 0.
fm_event_path_record_clear() {
  local state=$1
  rm -f "$state/$EVENT_PATH_RECORD_NAME" "$state/$EVENT_PATH_RECORD_NAME".tmp.* 2>/dev/null || true
  return 0
}

# fm_event_path_record_read <state-dir>: load the record into the EVENT_PATH_*
# variables. Exit 0 when a well-formed record is present, 1 otherwise, so a
# truncated or hand-damaged file is never reported as a live degradation.
fm_event_path_record_read() {
  local state=$1 file line key value
  EVENT_PATH_STATUS=""
  EVENT_PATH_BACKEND=""
  EVENT_PATH_FAILURES=""
  EVENT_PATH_REASON=""
  EVENT_PATH_SINCE=""
  EVENT_PATH_CHECKED=""
  file="$state/$EVENT_PATH_RECORD_NAME"
  [ -e "$file" ] || return 1
  while IFS= read -r line; do
    key=${line%%=*}
    [ "$key" != "$line" ] || continue
    value=${line#*=}
    case "$key" in
      status) EVENT_PATH_STATUS=$value ;;
      backend) EVENT_PATH_BACKEND=$value ;;
      failures) EVENT_PATH_FAILURES=$value ;;
      reason) EVENT_PATH_REASON=$value ;;
      since) EVENT_PATH_SINCE=$value ;;
      checked) EVENT_PATH_CHECKED=$value ;;
    esac
  done < "$file" 2>/dev/null
  [ "$EVENT_PATH_STATUS" = degraded ] || return 1
  case "$EVENT_PATH_FAILURES" in ''|*[!0-9]*) return 1 ;; esac
  case "$EVENT_PATH_CHECKED" in ''|*[!0-9]*) return 1 ;; esac
  case "$EVENT_PATH_SINCE" in ''|*[!0-9]*) EVENT_PATH_SINCE=0 ;; esac
  return 0
}

# fm_event_path_degraded_desc <state-dir> [grace-seconds]
# Exit 0 and set SQUAD_EVENT_PATH_DESC when a current degradation record exists;
# exit 1 with SQUAD_EVENT_PATH_DESC empty otherwise. "Current" means a live
# sentry confirmed it within the grace window, so a record left behind by a dead
# sentry never claims the path is down today.
fm_event_path_degraded_desc() {
  local state=$1 grace=${2:-${SQUAD_GUARD_GRACE:-300}} age backend reason
  SQUAD_EVENT_PATH_DESC=""
  fm_event_path_record_read "$state" || return 1
  age=$(( $(date +%s) - EVENT_PATH_CHECKED ))
  [ "$age" -le "$grace" ] || return 1
  backend=$(fm_event_path_clean "$EVENT_PATH_BACKEND")
  reason=$(fm_event_path_clean "${EVENT_PATH_REASON:-reason unrecorded}")
  if [ -n "$backend" ]; then
    # shellcheck disable=SC2034 # Read by callers (sq-guard.sh) after sourcing.
    SQUAD_EVENT_PATH_DESC=$(printf 'the %s event path is disabled after %s consecutive event-path failures (%s); polling only until it recovers' \
      "$backend" "$EVENT_PATH_FAILURES" "$reason")
  else
    # shellcheck disable=SC2034 # Read by callers (sq-guard.sh) after sourcing.
    SQUAD_EVENT_PATH_DESC=$(printf 'the event path is disabled after %s consecutive event-path failures (%s); polling only until it recovers' \
      "$EVENT_PATH_FAILURES" "$reason")
  fi
  return 0
}
