#!/usr/bin/env bash
# Watcher liveness and worktree-tangle guard, called by supervision scripts, by
# sq-stand-to-drain.sh after it empties queued wakes, and by sq-session-start.sh in
# read-only advisory mode whenever session-lock ownership was not verified.
# First, always warn if the Squad primary checkout (SQUAD_ROOT) is on a named
# non-default branch, because that means Squad-on-itself work landed in the
# primary instead of an isolated worktree.
# Then, if a task is in flight (a state/<id>.meta exists) or a process-to-event
# source is registered and supervision is not
# healthy, prints a loud, clearly delimited banner so the agent cannot skim past
# it in the tool output of whatever it was doing - the one channel every harness
# has. Supervision health is MODEL-AWARE (fm_sentry_supervision_verdict in
# bin/sq-stand-to-lib.sh): under the Claude Stop auto-arm model the sentry runs only
# between turns, so mid-turn a fresh beacon with no live sentry is healthy and
# only a stale beacon (beyond SQUAD_GUARD_GRACE) is a genuine lapse; under every
# persistent-sentry harness a live identity-matched sentry with a fresh beacon
# is required. The banner names the true failing condition (a missing live
# sentry process vs a genuinely stale beacon). The full banner is emitted once
# per distinct down-episode in this SQUAD_BASE (keyed to the failing condition, not
# the beacon mtime, which a healthy between-turns sentry advances every poll);
# later guarded commands in the same episode print a one-line reminder instead.
# Episode state lives only under state/.guard-sentry-stale-banner (volatile,
# bounded). Independent alarms (queued wakes, worktree tangle, a degraded event
# path) are never suppressed by that dedup. A live sentry can still be running
# on the poll loop alone with its push event path disabled; that degradation is
# reported on this same surface from the record bin/sq-sentry.sh maintains, so a
# degraded unit is never reported as an all-clear. Normal wake handling (sentry
# briefly down between a wake and the next supervision resume) stays inside the
# grace window and stays silent. Always exits 0: the guard warns, it never
# blocks.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Export overrides first so sourced libraries (sq-stand-to-lib.sh) inherit them.
export SQUAD_ROOT_OVERRIDE
SQUAD_ROOT="${SQUAD_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
SQUAD_BASE="${SQUAD_BASE:-${SQUAD_HOME:-${SQUAD_ROOT_OVERRIDE:-$SQUAD_ROOT}}}"
export SQUAD_BASE
STATE="${SQUAD_STATE_OVERRIDE:-$SQUAD_BASE/state}"
export SQUAD_STATE_OVERRIDE
export SQUAD_CONFIG_OVERRIDE
WATCH="$SCRIPT_DIR/sq-sentry.sh"
GRACE=${SQUAD_GUARD_GRACE:-300}
queue_pending=false
READ_ONLY=${SQUAD_GUARD_READ_ONLY:-0}
case "$READ_ONLY" in 1|true|TRUE|yes|YES) READ_ONLY=1 ;; *) READ_ONLY=0 ;; esac
CONTINUE_LINE=${SQUAD_GUARD_CONTINUE_LINE:-This is a supervision warning only; the guarded operation WILL still run.}

# Volatile, base-scoped episode marker: one line = the current stale-episode key.
# Cleared when the base leaves the unhealthy state so a later episode re-arms.
STALE_BANNER_MARKER="$STATE/.guard-sentry-stale-banner"

# shellcheck source=bin/sq-stand-to-lib.sh
. "$SCRIPT_DIR/sq-stand-to-lib.sh"
# shellcheck source=bin/sq-tangle-lib.sh
. "$SCRIPT_DIR/sq-tangle-lib.sh"
# shellcheck source=bin/sq-supervision-lib.sh
. "$SCRIPT_DIR/sq-supervision-lib.sh"

# Deterministic episode key from the qualitative down-state (the failing
# condition), NOT the beacon mtime: under the auto-arm model a healthy
# between-turns sentry advances that mtime every poll, which made the "same
# episode" key change every turn and re-print the full banner. Keying on the
# failing condition keeps one continuous down-episode stable, while positive
# recovery clears the marker (below) and re-arms the next episode.
fm_guard_stale_episode_key() {
  printf '%s\n' "$1"
}

# Claim the full banner for this episode. Exit 0 = print full banner (this call
# owns the first announcement). Exit 1 = same episode already announced (print
# reminder). The shared wake lock helper owns the race-safety mechanics; the
# re-check under the lock makes concurrent claims idempotent.
fm_guard_claim_stale_banner() {
  local state=$1 key=$2
  local marker="$state/.guard-sentry-stale-banner"
  local lock="$state/.guard-sentry-stale-banner.lock"
  local seen i

  seen=$(cat "$marker" 2>/dev/null || true)
  # Strip a single trailing newline so key comparison is line-content based.
  seen=${seen%$'\n'}
  if [ "$seen" = "$key" ]; then
    return 1
  fi

  i=0
  while [ "$i" -lt 50 ]; do
    if fm_lock_try_acquire "$lock"; then
      seen=$(cat "$marker" 2>/dev/null || true)
      seen=${seen%$'\n'}
      if [ "$seen" = "$key" ]; then
        fm_lock_release "$lock" 2>/dev/null || true
        return 1
      fi
      # Bounded write: one line, no growth across episodes (overwrite).
      printf '%s\n' "$key" > "$marker" || true
      fm_lock_release "$lock" 2>/dev/null || true
      return 0
    fi
    seen=$(cat "$marker" 2>/dev/null || true)
    seen=${seen%$'\n'}
    if [ "$seen" = "$key" ]; then
      return 1
    fi
    # Brief yield; 0.02s is fine on macOS/Linux sleep, fall back to 1s.
    sleep 0.02 2>/dev/null || sleep 1
    i=$((i + 1))
  done
  # Contended past the spin budget: stay loud rather than dropping the alarm.
  return 0
}

fm_guard_stale_banner_seen() {
  local state=$1 key=$2
  local marker="$state/.guard-sentry-stale-banner"
  local seen

  seen=$(cat "$marker" 2>/dev/null || true)
  seen=${seen%$'\n'}
  [ "$seen" = "$key" ]
}

fm_guard_clear_stale_banner() {
  rm -f "$STALE_BANNER_MARKER" 2>/dev/null || true
}

# Worktree-tangle alarm, checked FIRST and independent of in-flight tasks: the
# Squad PRIMARY checkout (SQUAD_ROOT) must stay on its default branch. If a
# operator's branch/commits landed here instead of in its own isolated worktree,
# the primary is stranded on a feature branch - surface it loudly on the very next
# unit action, the same way the sentry-down banner does. Scoped to the primary
# only: detached HEAD (linked worktrees, XO bases) never trips this.
tangle_branch=$(fm_primary_tangle_branch "$SQUAD_ROOT" || true)
if [ -n "$tangle_branch" ]; then
  tangle_default=$(fm_default_branch "$SQUAD_ROOT" 2>/dev/null || echo main)
  trule='━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'
  {
    printf '●%s\n' "$trule"
    printf '●  WORKTREE TANGLE - PRIMARY CHECKOUT IS ON A FEATURE BRANCH\n'
    printf "●  %s is on '%s', not its default branch '%s'.\n" "$SQUAD_ROOT" "$tangle_branch" "$tangle_default"
    printf '●  An operator likely branched/committed in the primary instead of its own worktree.\n'
    printf "●  The work is SAFE on the '%s' ref.\n" "$tangle_branch"
    if [ "$READ_ONLY" -eq 1 ]; then
      printf '●  This read-only session must leave restore work to a session with verified unit-lock ownership.\n'
    else
      printf "●  Restore the primary to '%s':\n" "$tangle_default"
      printf '●      git -C %s checkout %s\n' "$SQUAD_ROOT" "$tangle_default"
      printf "●  then re-validate '%s' in a proper isolated worktree.\n" "$tangle_branch"
    fi
    printf '●%s\n' "$trule"
  } >&2
fi

# Compute supervision need and sentry-beacon freshness via the shared
# grace-based predicate (bin/sq-supervision-lib.sh). Act when work or an event
# source needs supervision.
fm_supervision_status "$STATE" "$GRACE"
in_flight=$SQUAD_SUP_IN_FLIGHT
sources=$SQUAD_SUP_SOURCES
needed=$SQUAD_SUP_NEEDED
beacon_desc=$SQUAD_SUP_BEACON_DESC
fm_sentry_supervision_verdict "$STATE" "$WATCH" "$GRACE" "$SQUAD_BASE"
sentry_healthy=$SQUAD_SENTRY_VERDICT_OK
sentry_down_reason=$SQUAD_SENTRY_VERDICT_REASON
# A live sentry can still be running DEGRADED: the push event path is down and
# only the poll loop is left. That is not an all-clear, so say so on the same
# warning surface, naming the backend, the failure count, and the reason
# (record contract: bin/sq-supervision-lib.sh's event-path section). Reported
# every call on purpose - one line, never deduped away, and never a substitute
# for the sentry-down banner above. Suppressed while supervision is unhealthy:
# the sentry-down banner owns that report, and the record may outlive its sentry.
guard_event_path_degraded_line() {
  local parked_desc
  [ "$sentry_healthy" = true ] || return 0
  if fm_event_path_degraded_desc "$STATE" "$GRACE"; then
    echo "WARNING: supervision DEGRADED - $SQUAD_EVENT_PATH_DESC." >&2
  fi
  while IFS= read -r parked_desc; do
    [ -n "$parked_desc" ] && echo "WARNING: supervision DEGRADED - $parked_desc." >&2
  done < <(fm_event_path_parked_descs "$STATE" "$GRACE")
}

if [ "$needed" = false ]; then
  # Leave the unhealthy state (nothing riding on the sentry): clear so a later
  # work or event-source need + stale combination is a fresh episode even if the
  # beacon is still absent with the same key string.
  [ "$READ_ONLY" -eq 1 ] || fm_guard_clear_stale_banner
  guard_event_path_degraded_line
  exit 0
fi

[ -s "$SQUAD_WAKE_QUEUE" ] && queue_pending=true

# No fresh sentry with tasks in flight is the dangerous state: emit a prominent,
# bordered banner FIRST so it reads as an alarm, not a buried stderr line. Later
# calls in the same episode get a one-line reminder only.
if [ "$sentry_healthy" = false ]; then
  episode_key=$(fm_guard_stale_episode_key "$sentry_down_reason")
  episode_key=${episode_key%$'\n'}
  print_full_banner=0
  if [ "$READ_ONLY" -eq 1 ]; then
    fm_guard_stale_banner_seen "$STATE" "$episode_key" || print_full_banner=1
  elif fm_guard_claim_stale_banner "$STATE" "$episode_key"; then
    print_full_banner=1
  fi
  if [ "$print_full_banner" -eq 1 ]; then
    afk=0
    [ -e "$STATE/.afk" ] && afk=1
    queue_arg=0
    "$queue_pending" && queue_arg=1
    fix=$("$SCRIPT_DIR/sq-supervision-instructions.sh" \
      --read-only "$READ_ONLY" \
      --afk "$afk" \
      --queue-pending "$queue_arg" \
      --repair-line 2>/dev/null || printf '%s\n' 'Repair missing sentry supervision according to the session-start operating block.')
    rule='━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'
    {
      printf '●%s\n' "$rule"
      printf '●  WATCHER DOWN - SUPERVISION IS OFF\n'
      if [ "$sentry_down_reason" = no-sentry ]; then
        sentry_cause=$(printf 'no live sentry process holds this home lock (last beat: %s)' "$beacon_desc")
      else
        sentry_cause=$(printf 'no sentry has a fresh beacon (last beat: %s, grace %ss)' "$beacon_desc" "$GRACE")
      fi
      if [ "$in_flight" -gt 0 ]; then
        printf '●  %s task(s) in flight, but %s.\n' "$in_flight" "$sentry_cause"
      else
        printf '●  %s process-event source(s) registered, but %s.\n' "$sources" "$sentry_cause"
      fi
      if [ "$READ_ONLY" -eq 1 ]; then
        printf '●  This read-only session should report the lapse, not repair it.\n'
      else
        printf '●  Trust the emitted supervision protocol for this harness; do not use shell & for sentry repair.\n'
      fi
      printf '●  %s\n' "$CONTINUE_LINE"
      printf '●  %s\n' "$fix"
      printf '●%s\n' "$rule"
    } >&2
  else
    printf 'WARNING: sentry still down (same stale episode; last beat: %s, grace %ss) - full banner already printed this episode.\n' \
      "$beacon_desc" "$GRACE" >&2
  fi
else
  # Healthy again while work is still in flight: end the episode so a later
  # restale re-prints the full banner.
  [ "$READ_ONLY" -eq 1 ] || fm_guard_clear_stale_banner
fi

guard_event_path_degraded_line

# Queued wakes are an independent hazard; warn whenever they are pending, even if
# a sentry is alive. Kept after the banner so the no-sentry alarm reads first.
# Dedup of the sentry-down banner never suppresses this warning.
if "$queue_pending"; then
  if [ "$READ_ONLY" -eq 1 ]; then
    echo "WARNING: queued wakes pending - left untouched because this session lacks verified unit-lock ownership." >&2
  else
    echo "WARNING: queued wakes pending - drain them with bin/sq-stand-to-drain.sh before anything else." >&2
    echo "After draining queued wakes, sentry supervision needs Stop-owned automatic recovery; inspect the hook registration and startup status before ending the turn." >&2
  fi
fi
exit 0
