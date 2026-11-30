#!/usr/bin/env bash
# Squad sentry.
# Classifies supervision wakes in bash. In normal mode it absorbs benign wakes
# and keeps blocking; it queues and exits only for actionable wakes.
# The no-verb signal and stale path is absorb-only-when-provably-working: a wake
# is absorbed only when the operator shows POSITIVE evidence it is still working (an
# actively-running drill step, or a backend busy signal), and surfaced
# otherwise, so an operator that finishes (or stops and waits) without a current
# working signal is never silently swallowed. A declared external-wait pause is
# the separate idle absorb case, bounded by SQUAD_PAUSE_MAX_SECS (default 3600).
# Idle uncommitted work independently escalates after SQUAD_STALE_ESCALATE_SECS,
# even under a declared pause. Both checks defer to active drill run-steps;
# busy panes and terminal tasks do not enter the dirty-worktree clock.
# A pause ages out once per declaration, asking Squad to confirm or clear it,
# rather than repeating on every poll. Before that it uses the long cadence,
# although its initial no-verb status signal still surfaces in normal mode.
# A third independent rule reads the complete rendered pane: a byte-identical
# viewport that keeps showing a stuck signature (compaction banner, cancelled or
# interrupted turn, error dialog) escalates naming what the pane showed and the
# hash it was taken from, regardless of status, declared pause, or a busy claim;
# an unreadable viewport is logged as cannot-evaluate and never counts as
# progress or as a stall. All three rules name their evidence in the wake reason,
# so the away-mode daemon can escalate that same evidence instead of absorbing it.
# While state/.afk exists, the daemon owns triage and this sentry queues and exits
# on every wake. Printed reason lines:
#   signal: <file>...      status/turn-end signals, surfaced when a listed status
#                          has a commander-relevant verb OR a no-verb signal's crew
#                          is not provably working, unless afk is active
#   stale: <window>        pane staleness alone is absorbed while provably working (with a wedge
#                          timer) regardless of what the status log says - an active
#                          run-step or busy pane outranks even a commander-relevant log
#                          line, since the operator's own log gets no new entry once
#                          Squad hands it to a drill validation. A declared
#                          external-wait pause is absorbed instead with its own long
#                          re-surface cadence, never as a wedge. Only when neither
#                          absorb class applies does the log's last line decide:
#                          terminal (commander-relevant) or non-terminal (no verb),
#                          both surfaced at once. A provably-working stale past the
#                          wedge threshold also surfaces, with an "escalation N"
#                          count in the reason, unless its drill run-step is still
#                          active (a foreground gate or CI wait), which restarts the
#                          idle clock instead; at SQUAD_WEDGE_DEMAND_INSPECT_COUNT
#                          consecutive escalations on the SAME pane, the reason
#                          also carries a "demand-deep-inspection" marker so the
#                          wake payload itself, not just repetition, forces a
#                          closer look instead of another routine supervision
#                          resume. Unless afk is active. A busy claim does not
#                          exempt an unchanged pane, including its rendered
#                          cost/token gauge: it uses the same wedge timer and
#                          names "busy expired without activity" on escalation.
#                          Changing output resets that timer and counter.
#                          A declared paused:/commander-held last status line
#                          still outranks busy and keeps the bounded pause cadence,
#                          except for the named objective reasons below.
#                          Three independent rules append their own evidence to
#                          the same reason: "operator idle with uncommitted work"
#                          past SQUAD_STALE_ESCALATE_SECS, "declared pause aged
#                          out" once past SQUAD_PAUSE_MAX_SECS per declaration, and
#                          "pane signature: <name>" for a byte-identical complete
#                          viewport that keeps showing a stuck signature.
#                          A window whose execution is genuinely terminal - the
#                          shared current-state projection reports no live or
#                          gate-parked run over it, so the dispatch record was
#                          released, the crew is done/failed (including a
#                          terminal drill run over a record that was never
#                          retired), or the only remaining claim is a pane
#                          busy-signature or status-log progress note no agent
#                          in that pane can back - and whose pane has no
#                          attributable agent has nothing to rescue: it never
#                          enters this clock, its per-window and task-keyed
#                          markers are retired, and it therefore also keeps none
#                          of the rules below (the bounded declared pause
#                          re-surface cadence included). A window that still
#                          owns an active or gate-parked run keeps the ordinary
#                          supervision, as does a declared pause or an open keyed
#                          decision whose dispatch record was never released.
#                          Attribution is reread on every poll, so an agent
#                          reappearing in that window resumes ordinary stale
#                          supervision at once, and the first agentless skip of
#                          one unchanged generation is recorded once in the triage
#                          log.
#                          The away-mode daemon applies the same terminal-plus-
#                          agentless boundary to its catch-all scan and pause
#                          migration, so a skipped task stays quiet there too.
#   stale: <window> (<backend>: agent blocked - ...)
#                          a backend's native transition record (bin/sq-transition-lib.sh)
#                          reports the SAME window as `blocked` (a person is
#                          needed: a dialog, approval, or question) - escalated
#                          immediately, never via the wedge timer above, and never
#                          counted as a possible wedge in the first place. Herdr
#                          and a TUIOS daemon whose catalog advertises a verified
#                          subscribe verb reach this through the event-wait push
#                          stream; TUIOS without that capability and Orca are poll
#                          producers, reaching it through
#                          fm_backend_poll_transition on this same per-window loop.
#                          The reason carries the prompt bin/sq-backend.sh's
#                          fm_backend_prompt_summary reads (including numbered
#                          options, and for TUIOS the exact prompt_id an answer
#                          must name) when the backend can supply one. Dedup is the
#                          producer's own per-pane marker (bin/backends/herdr.sh's
#                          escalation marker, bin/backends/tuios.sh's and
#                          bin/backends/orca.sh's for the poll producers),
#                          cleared on a non-blocked edge so a later `->blocked`
#                          re-escalates; TUIOS and Orca additionally clear it on a
#                          changed prompt while still blocked, so a new or changed
#                          prompt always wakes even with no such edge in between. A
#                          backend with no native blocked signal (tmux) never
#                          raises this - it is never guessed from pane text.
#   stale: <window> (pipeline step <step> quiet for <duration>; inspect the step log)
#                          Drill reports quiet activity past step_quiet_warning;
#                          running CI monitors are excluded, executing CI fixes
#                          are not. Once per run/step quiet episode, independent
#                          of pane output, busy claims, and declared pauses.
#   check: <script>: <out> authenticated check output, always actionable
#   check: process-event result captured: <keys>
#                          a durably captured process-to-event result is queued
#                          and has not been surfaced yet; reported once per
#                          captured generation, never again while that record
#                          stays queued and never once it is acknowledged
#   check: rejected unauthenticated state checks: <paths>
#                          unsafe state checks were refused without execution
#   check: rejected unauthenticated PR poll retirement receipts: <paths>
#                          invalid pending retirements were preserved without
#                          running a check or removing poll artifacts
#   heartbeat              unit-scan backstop found an unsurfaced commander-relevant
#                          status, unless afk is active
# For normal supervision, resume the session-start primary-harness protocol
# after each printed reason. Direct duplicate invocations of this script still
# no-op through the sentry singleton lock.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SQUAD_ROOT="${SQUAD_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
SQUAD_BASE="${SQUAD_BASE:-${SQUAD_HOME:-${SQUAD_ROOT_OVERRIDE:-$SQUAD_ROOT}}}"
STATE="${SQUAD_STATE_OVERRIDE:-$SQUAD_BASE/state}"
mkdir -p "$STATE"

# The native event fast-path and only its true dependencies have one narrow
# production owner. The Herdr event-wait smoke test consumes this same owner
# without sourcing the entire sentry graph.
# shellcheck source=bin/sq-push-transition-lib.sh
. "$SCRIPT_DIR/sq-push-transition-lib.sh"
# shellcheck source=bin/sq-pr-lib.sh
. "$SCRIPT_DIR/sq-pr-lib.sh"
# shellcheck source=bin/sq-check-lib.sh
. "$SCRIPT_DIR/sq-check-lib.sh"
# Parent-owned XO missed-report guards: durable pending-reply
# expectations created by sq-send on marked XO requests. The tick is
# cheap when no records exist and never scrapes XO conversation.
# shellcheck source=bin/sq-pending-reply-lib.sh
. "$SCRIPT_DIR/sq-pending-reply-lib.sh"
# shellcheck source=bin/sq-busy-lib.sh
. "$SCRIPT_DIR/sq-busy-lib.sh"
# shellcheck source=bin/sq-stall-detect.sh
. "$SCRIPT_DIR/sq-stall-detect.sh"
# The event-path degradation record: written below, and read by the guard and
# health surfaces that must never report an all-clear over a disabled path.
# shellcheck source=bin/sq-supervision-lib.sh
. "$SCRIPT_DIR/sq-supervision-lib.sh"

WATCH_LOCK="$STATE/.sentry.lock"
WATCH_PATH="$SCRIPT_DIR/sq-sentry.sh"
WATCHER_STALE_GRACE=${SQUAD_SENTRY_STALE_GRACE:-${SQUAD_GUARD_GRACE:-300}}
# The singleton-lock acquisition, EXIT trap, and the blocking supervision loop
# all live below the source guard at the very bottom of this file (see "Main
# entry"). Sourcing this file for unit tests therefore loads the functions -
# including the event-wait splice below - and returns before acquiring the lock
# or starting the loop. Running it as a script executes the runtime exactly as
# before, byte-for-byte.

# Portable stat. macOS (BSD) stat uses `-f <fmt>`; Linux (GNU) stat uses `-c <fmt>`.
# Do NOT use the `stat -f <fmt> ... || stat -c <fmt> ...` fallback form: on Linux
# `stat -f` is *filesystem* stat and writes a partial filesystem dump ("File: ...",
# "Blocks: ...") to stdout before failing, so the fallback's correct output gets
# appended to that garbage. Arithmetic under `set -u` then aborts on the stray
# token (e.g. the word "File" read as an unset variable), which silently kills the
# sentry mid-cycle. Detect the platform once and pick the right form.
if [ "$(uname)" = Darwin ]; then
  stat_mtime() { stat -f %m "$1" 2>/dev/null; }        # epoch seconds of mtime
  stat_sig()   { stat -f '%z:%Fm' "$1" 2>/dev/null; }   # size:mtime signature
else
  stat_mtime() { stat -c %Y "$1" 2>/dev/null; }
  stat_sig()   { stat -c '%s:%Y' "$1" 2>/dev/null; }
fi

POLL=${SQUAD_POLL:-15}                   # seconds between cycles
HEARTBEAT=${SQUAD_HEARTBEAT:-600}        # base seconds between heartbeat scans
HEARTBEAT_MAX=${SQUAD_HEARTBEAT_MAX:-7200}  # heartbeat backoff cap
CHECK_INTERVAL=${SQUAD_CHECK_INTERVAL:-300}  # seconds between *.check.sh sweeps
CHECK_TIMEOUT=${SQUAD_CHECK_TIMEOUT:-30}     # seconds allowed per *.check.sh
SIGNAL_GRACE=${SQUAD_SIGNAL_GRACE:-30}   # seconds to linger after a signal so trailing
                                      # signals (a status write, then the same turn's
                                      # turn-end hook) coalesce into one wake
# Busy state is decided by the semantic contract in bin/sq-busy-lib.sh, which
# is the single owner of per-harness sources, source attribution, and the one
# remaining rendered-text fallback (Grok only).
# Always-on wake triage: most wakes during a long crew validation are benign (a
# working: note or turn-end while a pipeline runs, a no-change heartbeat). Rather
# than wake Squad's LLM for each, this sentry classifies every wake in bash
# and ABSORBS the benign majority - it advances the suppression marker, logs to a
# debug log, and keeps blocking WITHOUT enqueuing or exiting. The no-verb signal
# / stale path is absorb-only-when-provably-working: such a wake is absorbed ONLY
# while the operator shows positive evidence it is still working (an actively-running
# drill step, or a busy pane, via operator_is_provably_working over
# sq-crew-state.sh); an operator that stopped its turn with no running pipeline and no
# busy pane is SURFACED, so a finish reported only through interactive pane menus
# (no done: status) is never swallowed. An ACTIONABLE wake (a commander-relevant
# signal, a no-verb signal whose crew is not provably working, any check, a stale
# pane whose crew is not provably working, a provably-working stale past the
# threshold, or anything unknown) is written to the durable queue and exits, which
# is what wakes the LLM through the background-task completion. The same classifier
# (sq-classify-lib.sh) backs the away-mode daemon; while state/.afk exists the
# daemon owns triage, so this sentry reverts to one-shot (enqueue + exit on every
# wake) and never double-triages - and never runs the costly provably-working read.
STALE_ESCALATE_SECS=${SQUAD_STALE_ESCALATE_SECS:-240}  # idle secs before a provably-working stale escalates as a possible wedge
# Busy claims on static output use this same timer; output progress (including
# a changing rendered cost/token gauge) resets it, independent of turn age.
# A crew that declared a pause is idling on a known external wait, so its stale
# pane is absorbed rather than wedge-escalated, and that declared pause outranks
# a merely busy pane so a foreground long poll cannot force a working verdict.
# A commander-held or paused crew whose agent has confidently exited uses the same
# bounded cadence, while a live or ambiguously read agent still surfaces once.
# These cases re-surface once for a recheck every PAUSE_RESURFACE_SECS - far
# longer than the wedge threshold, but finite so a forgotten hold cannot rot invisibly.
PAUSE_RESURFACE_SECS=${SQUAD_PAUSE_RESURFACE_SECS:-$SQUAD_PAUSE_RESURFACE_SECS_DEFAULT}
PAUSE_MAX_SECS=${SQUAD_PAUSE_MAX_SECS:-3600}  # one age-out escalation per declared pause
# Consecutive reader failures (fm_backend_wait_transition returning 2 -
# connect/subscribe failure) before the push fast-path is reported DEGRADED.
# Crossing it never silences the path: the record in state/.event-path-degraded
# names the backend, the count, and the reason for the guard and health
# surfaces, and the loop keeps retrying with bounded exponential backoff
# (EVENT_CAP_RETRY_BASE_SECS doubling to EVENT_CAP_RETRY_MAX_SECS), re-enabling
# and saying so as soon as a reader wait succeeds again. A failed capability
# probe on a path that has passed before counts toward the same threshold as a
# reader failure. A probe that has never passed for its backend:session key stays
# silent and is retried on the same bounded backoff, so it never latches off.
EVENT_CAP_FAIL_MAX=${SQUAD_EVENT_CAP_FAIL_MAX:-3}
EVENT_CAP_RETRY_BASE_SECS=${SQUAD_EVENT_CAP_RETRY_BASE_SECS:-60}
EVENT_CAP_RETRY_MAX_SECS=${SQUAD_EVENT_CAP_RETRY_MAX_SECS:-900}
case "$EVENT_CAP_RETRY_BASE_SECS" in ''|*[!0-9]*|0) EVENT_CAP_RETRY_BASE_SECS=60 ;; esac
case "$EVENT_CAP_RETRY_MAX_SECS" in ''|*[!0-9]*|0) EVENT_CAP_RETRY_MAX_SECS=900 ;; esac
[ "$EVENT_CAP_RETRY_MAX_SECS" -ge "$EVENT_CAP_RETRY_BASE_SECS" ] || EVENT_CAP_RETRY_MAX_SECS=$EVENT_CAP_RETRY_BASE_SECS
# Per-process memo for the push-capability probe (fm_backend_events_capable runs
# a ~220KB `herdr api schema` read, too heavy to repeat every poll). Keyed by
# "<backend>:<session>"; re-probed only when that key changes, and otherwise only
# on the bounded retry backoff (_event_cap_retry_at) until a probe passes.
_event_cap_key=""
_event_cap_ok=0
_event_cap_confirmed=0    # 1 once a capability probe passed for the current key
_event_cap_fails=0
_event_cap_degraded=0     # 1 once the degraded record is published
_event_cap_degraded_fails=0  # consecutive failures that crossed the threshold for the open episode
_event_cap_since=0        # epoch of the failure that crossed the threshold
_event_cap_retry_at=0     # epoch when the next retry attempt is allowed
_event_cap_backoff=0      # current retry backoff, seconds
_event_cap_reason=""      # reason from the failure that last degraded the path
# The shared current-state projection behind window_is_terminal_and_agentless
# forks sq-crew-state.sh, which may make a bounded drill call. The sentry keeps
# its verdict per task generation instead of re-reading it for every agentless
# window on every poll: a generation is the recorded dispatch state, the pane's
# agent attribution, and the live meta/status/busy-record/dispatch signatures
# that projection consumes, refreshed at most once per TERMINAL_PROBE_SECS so an
# external transition (a drill run that reaches a terminal step) is still picked
# up while the pane stays agentless. The verdict is persisted rather than held in
# a shell variable: the signal scan runs inside command substitutions, so a
# variable written there would be lost with the subshell and the scan and the
# window pass would each pay for their own projection. The file is reset when
# this sentry process starts, so the next process re-reads a generation.
TERMINAL_PROBE_SECS=300
TERMINAL_PROBE_MEMO_FILE="$STATE/.terminal-probe"
_terminal_probe_hit=""

terminal_probe_reset() {
  rm -f -- "$TERMINAL_PROBE_MEMO_FILE"
}

# afk_present: 0 while the away-mode flag exists. When set, the daemon wraps this
# sentry and owns triage, so the sentry must behave one-shot (enqueue + exit on
# every wake) and let the daemon classify - never absorb here, or the daemon's
# digest/injection layer would never see the wake.
afk_present() { [ -e "$STATE/.afk" ]; }

hash_pane() {
  if command -v md5 >/dev/null 2>&1; then md5 -q; else md5sum | cut -d' ' -f1; fi
}

# window_is_busy: 0 (busy) iff the task's harness is PROVABLY working, through
# the semantic busy-state contract (bin/sq-busy-lib.sh). Only an exact busy
# verdict returns 0: idle, unknown, and dead all return 1, so a converted
# adapter whose semantic state is missing, malformed, stale, or unverified is
# treated as not-provably-working and surfaces rather than being absorbed.
# <tail40> is the same bounded capture already read for hashing and is
# consumed only by the Grok-scoped fallback inside the contract.
window_is_busy() {  # <window> <tail40>
  local w=$1 tail40=$2 task meta verdict
  task=$(window_to_task "$w" "$STATE")
  meta="$STATE/$task.meta"
  if [ -n "$task" ] && [ -f "$meta" ]; then
    verdict=$(fm_busy_classify_meta "$meta" "$task" "$STATE" "$tail40")
  else
    verdict=$(fm_busy_classify "$(window_backend "$w")" "$w" "$(window_harness "$w")" \
      "${task:-unknown}" "$STATE" "$tail40")
  fi
  [ "${verdict%% *}" = busy ]
}

# terminal_probe_lookup: 0 when a memoized verdict for <task> at <signature> is
# still within TERMINAL_PROBE_SECS, leaving it in _terminal_probe_hit.
terminal_probe_lookup() {  # <task> <signature>
  local task=$1 sig=$2 line rest age verdict now=
  _terminal_probe_hit=""
  [ -f "$TERMINAL_PROBE_MEMO_FILE" ] || return 1
  while IFS= read -r line; do
    [ "${line%%$'\t'*}" = "$task" ] || continue
    rest=${line#*$'\t'}
    [ "${rest%%$'\t'*}" = "$sig" ] || continue
    rest=${rest#*$'\t'}
    age=${rest%%$'\t'*}
    rest=${rest#*$'\t'}
    verdict=${rest%%$'\t'*}
    case "$age" in ''|*[!0-9]*) return 1 ;; esac
    [ -e "$STATE/$task.meta" ] || return 1
    [ -n "$now" ] || now=$(date +%s)
    [ $(( now - age )) -lt "$TERMINAL_PROBE_SECS" ] || return 1
    _terminal_probe_hit=$verdict
    return 0
  done < "$TERMINAL_PROBE_MEMO_FILE"
  return 1
}

# terminal_probe_traced: 1 when the memo already recorded a traced terminal skip
# for <task> at <signature>. A refresh re-confirms the same generation instead of
# starting a new one, so it never repeats the trace.
terminal_probe_traced() {  # <task> <signature>
  local task=$1 sig=$2 line rest logged
  [ -f "$TERMINAL_PROBE_MEMO_FILE" ] || { printf '0'; return 0; }
  while IFS= read -r line; do
    [ "${line%%$'\t'*}" = "$task" ] || continue
    rest=${line#*$'\t'}
    [ "${rest%%$'\t'*}" = "$sig" ] || continue
    rest=${rest#*$'\t'}
    rest=${rest#*$'\t'}
    logged=${rest#*$'\t'}
    case "$logged" in 1) printf '1' ;; *) printf '0' ;; esac
    return 0
  done < "$TERMINAL_PROBE_MEMO_FILE"
  printf '0'
}

# terminal_probe_store: replace <task>'s memo entry with <signature> <verdict>
# <logged>, dropping the generations of tasks whose metadata is gone so a
# long-lived sentry's memo stays bounded by the live supervision set.
terminal_probe_store() {  # <task> <signature> <verdict> <logged>
  local task=$1 sig=$2 verdict=$3 logged=$4 memo=$TERMINAL_PROBE_MEMO_FILE
  local tmp="$TERMINAL_PROBE_MEMO_FILE.tmp.$$" memo_lines="" line
  if [ -f "$memo" ]; then
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      [ "${line%%$'\t'*}" = "$task" ] && continue
      [ -e "$STATE/${line%%$'\t'*}.meta" ] || continue
      memo_lines="$memo_lines$line"$'\n'
    done < "$memo"
  fi
  if {
    [ -z "$memo_lines" ] || printf '%s' "$memo_lines"
    printf '%s\t%s\t%s\t%s\t%s\n' "$task" "$sig" "$(date +%s)" "$verdict" "$logged"
  } > "$tmp" 2>/dev/null; then
    mv -f -- "$tmp" "$memo" 2>/dev/null || rm -f -- "$tmp"
  else
    rm -f -- "$tmp"
  fi
}

# A window whose execution is genuinely terminal and whose recorded pane has no
# attributable agent has no live work left to wedge, so it must not enter the
# stale clock at all. Attribution is read first, so a live or ambiguously read
# pane keeps ordinary supervision (and never inherits, or pays for, a projection
# verdict), and only a confidently agentless pane can be skipped. The recorded
# dispatch state is read in place through the shared task_recorded_exec_state
# (bin/sq-classify-lib.sh), never a forked sq-exec-state.sh per window per poll,
# and the shared terminal projection (task_execution_is_terminal in
# bin/sq-classify-lib.sh) decides it for every dispatch state: a released record
# still reports a live or gate-parked run as running, and a record whose
# teardown was refused keeps exactly the busy claim that outlived its operator,
# so neither the release alone nor a done/failed check settles the execution
# side. The verdict is memoized per task generation, which carries the
# attribution and the busy-record/dispatch signatures the projection consumes,
# so a claim that clears, another attempt that starts, or an agent that returns
# all re-read it instead of inheriting a terminal latch. The first agentless
# skip of one unchanged generation is traced once, and re-confirming that
# generation on the refresh cadence does not trace it again. A retained record
# with no dispatch sidecar - meta published before the claim that never landed,
# or removed before the meta on an interrupted teardown - has no recorded state
# to read and is judged by that projection alone.
window_is_terminal_and_agentless() {  # <window> <task> [quiet]
  local w=$1 task=$2 quiet=${3:-0} recorded sig attr
  [ -n "$task" ] || return 1
  attr=$(fm_backend_agent_state "$(window_backend "$w")" "$w" 2>/dev/null || true)
  case "$attr" in
    dead|missing) ;;
    *) return 1 ;;
  esac
  recorded=$(task_recorded_exec_state "$STATE" "$task")
  sig="$recorded|$attr|$(stat_sig "$STATE/$task.meta")|$(stat_sig "$STATE/$task.status")|$(stat_sig "$(fm_busy_record_path "$STATE" "$task")")|$(stat_sig "$STATE/$task.exec")"
  if terminal_probe_lookup "$task" "$sig"; then
    [ "$_terminal_probe_hit" = terminal ] || return 1
    if [ "$quiet" != 1 ] && [ "$(terminal_probe_traced "$task" "$sig")" != 1 ]; then
      triage_log "skipped stale supervision (terminal execution, agentless window): $w"
      terminal_probe_store "$task" "$sig" terminal 1
    fi
    return 0
  fi
  if task_execution_is_terminal "$STATE" "$task" "$recorded"; then
    if [ "$quiet" = 1 ]; then
      terminal_probe_store "$task" "$sig" terminal 0
    else
      [ "$(terminal_probe_traced "$task" "$sig")" = 1 ] \
        || triage_log "skipped stale supervision (terminal execution, agentless window): $w"
      terminal_probe_store "$task" "$sig" terminal 1
    fi
  else
    terminal_probe_store "$task" "$sig" open 0
    return 1
  fi
  return 0
}

window_kind() {
  local w=$1 meta kind
  meta=$(fm_backend_meta_for_window "$w" "$STATE" 2>/dev/null || true)
  if [ -n "$meta" ]; then
    kind=$(grep '^kind=' "$meta" | cut -d= -f2- || true)
    [ -n "$kind" ] || kind=strike
    echo "$kind"
    return 0
  fi
  echo unknown
}

# window_backend: the backend recorded in the meta whose window= matches <w>,
# defaulting to tmux (absent backend= means tmux; the P1 compatibility
# contract) when no matching meta carries the field, or none matches at all.
window_backend() {
  local w=$1 meta backend
  meta=$(fm_backend_meta_for_window "$w" "$STATE" 2>/dev/null || true)
  if [ -n "$meta" ]; then
    backend=$(grep '^backend=' "$meta" | cut -d= -f2- || true)
    [ -n "$backend" ] || backend=tmux
    echo "$backend"
    return 0
  fi
  echo tmux
}

window_harness() {
  local w=$1 meta
  meta=$(fm_backend_meta_for_window "$w" "$STATE" 2>/dev/null || true)
  [ -n "$meta" ] || return 0
  grep '^harness=' "$meta" | cut -d= -f2- || true
}

window_label() {
  local w=$1 task
  task=$(window_to_task "$w" "$STATE")
  [ -n "$task" ] && printf 'sq-%s' "$task"
}

recorded_windows() {
  local meta w seen=
  for meta in "$STATE"/*.meta; do
    [ -e "$meta" ] || continue
    w=$(fm_backend_target_of_meta "$meta")
    [ -n "$w" ] || continue
    case "$seen" in
      *"|$w|"*) continue ;;
    esac
    seen="$seen|$w|"
    printf '%s\n' "$w"
  done
}

# The per-window files this sentry owns, each named "<family><key>" where <key>
# is a backend target mangled by tr ':/.' '___' - the same transform
# sq-teardown.sh and the away-mode daemon apply. Longest family first: ".stale-"
# is a prefix of ".stale-since-" and ".paused-" of its two cadence markers.
SENTRY_WINDOW_MARKER_FAMILIES=".step-quiet-checked- .step-quiet-reported- .wedge-escalations- .deferred-log- .paused-resurfaced- .paused-rechecked- .pause-episode- .dirty-since- .dirty-unreadable- .sig-deferred-log- .sig-reported- .sig-since- .sig-hash- .sig-unreadable- .stale-since- .stale- .paused- .count- .hash-"

# drop_window_markers: reset every piece of per-window bookkeeping this sentry
# keeps for <window> - the pane hash/count, the stale suppressor and its wedge
# timer, the consecutive-escalation counter, the pause cadence markers, and the
# independent pause-era clocks (dirty worktree, pause episode, pane signature).
# This is the reset the wedge-timer contract requires wherever a target's
# pane/hash state must restart from a genuinely fresh classification, applied
# here to the one case that has no pane to re-classify: the task record itself
# is gone.
drop_window_markers() {  # <window>
  local win=$1 key
  [ -n "$win" ] || return 0
  key=$(printf '%s' "$win" | tr ':/.' '___')
  rm -f "$STATE/.hash-$key" "$STATE/.count-$key" "$STATE/.stale-$key" \
    "$STATE/.stale-since-$key" "$STATE/.wedge-escalations-$key" \
    "$STATE/.paused-$key" "$STATE/.paused-rechecked-$key" "$STATE/.paused-resurfaced-$key" \
    "$STATE/.dirty-since-$key" "$STATE/.dirty-unreadable-$key" "$STATE/.pause-episode-$key" \
    "$STATE/.deferred-log-$key" \
    "$STATE/.sig-hash-$key" "$STATE/.sig-since-$key" "$STATE/.sig-reported-$key" "$STATE/.sig-unreadable-$key" \
    "$STATE/.sig-deferred-log-$key" \
    "$STATE/.step-quiet-checked-$key" "$STATE/.step-quiet-reported-$key"
}

# drop_orphan_window_markers: re-derive which keys still belong to a live task
# record and drop the bookkeeping of every key that does not. A key outlives its
# task record on any release that could not resolve the window it released
# (sq-teardown.sh retires these markers from the window it resolved), and a
# survivor is not inert: a stale suppressor whose wedge timer is gone re-enters
# wedge_timer_check's timer-reset branch on every poll, so the pane whose task was
# already torn down keeps generating wedge escalations, and the surviving
# escalation counter makes the next episode on that key continue the old count
# instead of starting fresh. Dropping the whole set for a dead key is the counter
# reset that ends the episode, so a torn-down task cannot age into a repeating
# wedge alarm and a recycled window id starts its own count. Live keys are read
# from the same recorded metadata the poll loop uses, so a target under live
# supervision is never touched.
drop_orphan_window_markers() {
  local w key base family f live=" " dropped=0
  while IFS= read -r w; do
    [ -n "$w" ] || continue
    live="$live$(printf '%s' "$w" | tr ':/.' '___') "
  done < <(recorded_windows)
  for f in "$STATE"/.step-quiet-checked-* "$STATE"/.step-quiet-reported-* "$STATE"/.wedge-escalations-* "$STATE"/.deferred-log-* "$STATE"/.paused-resurfaced-* \
           "$STATE"/.paused-rechecked-* "$STATE"/.pause-episode-* "$STATE"/.dirty-since-* \
           "$STATE"/.dirty-unreadable-* "$STATE"/.sig-deferred-log-* "$STATE"/.sig-reported-* \
           "$STATE"/.sig-since-* "$STATE"/.sig-hash-* "$STATE"/.sig-unreadable-* \
           "$STATE"/.stale-* "$STATE"/.paused-* "$STATE"/.count-* "$STATE"/.hash-*; do
    [ -e "$f" ] || continue
    base=${f##*/}
    key=
    for family in $SENTRY_WINDOW_MARKER_FAMILIES; do
      case "$base" in
        "$family"*) key=${base#"$family"}; break ;;
      esac
    done
    [ -n "$key" ] || continue
    case "$live" in
      *" $key "*) continue ;;
    esac
    rm -f "$f" && dropped=$((dropped + 1))
  done
  [ "$dropped" -eq 0 ] || triage_log "dropped $dropped window marker(s) whose task record is gone"
}

# Consecutive wedge-escalation count for a window past SQUAD_WEDGE_DEMAND_INSPECT_COUNT
# (default 3): a pane that keeps re-wedging on the SAME stale hash - each
# escalation gets absorbed again as "still validating" one poll later, since the
# hash never changes - can otherwise repeat forever with no signal that this is
# no longer a one-off. At the threshold, wedge_timer_check appends a
# "demand-deep-inspection" marker to the wake payload so the wake reason itself
# (not just repetition the supervisor has to notice on its own) forces a closer
# look instead of another routine supervision resume. Reset wherever a window's
# pane/hash state resets to genuinely active (see the two rm-on-reset call sites
# below).
SQUAD_WEDGE_DEMAND_INSPECT_COUNT=${SQUAD_WEDGE_DEMAND_INSPECT_COUNT:-3}

# 0 iff <window>'s task has an active drill run-step (a foreground gate or CI
# monitor): the one signal that a static pane is a declared wait needing no status
# line. A busy pane alone never counts (operator_absorb_verdict reports it as a
# pane source, not run-step).
window_run_step_active() {  # <window>
  [ "$(operator_absorb_verdict "$(window_to_task "$1" "$STATE")")" = "working run-step" ]
}

# Independent of pane staleness: a foreground tool can animate its pane while
# its pipeline log is stuck. Reuse the existing bounded check cadence, and the
# crew helper's branch/code-bound Drill evidence. Query failures and
# non-run-step reads do not prove recovery; retain the one-shot marker until a
# readable run-step read without quiet evidence clears it.
pipeline_step_quiet_check() {  # <window> <task> <key>
  local win=$1 task=$2 checked="$STATE/.step-quiet-checked-$3" reported="$STATE/.step-quiet-reported-$3"
  local line quiet run_id episode step duration reason
  [ "$(age_of "$checked")" -ge "$CHECK_INTERVAL" ] || return 0
  date +%s > "$checked"
  line=$("$SQUAD_CREW_STATE_BIN" "$task" 2>/dev/null) || true
  case "$line" in
    'state: unknown'*) return 0 ;;
    'state: working · source: run-step · '*step_quiet=*) ;;
    state:*'· source: run-step'*) rm -f "$reported"; return 0 ;;
    state:*) return 0 ;;
    *) return 0 ;;
  esac
  quiet=${line#* · step_quiet=}; quiet=${quiet%% · *}
  run_id=${line#* · run_id=}; run_id=${run_id%% · *}
  step=${quiet%%:*}; duration=${quiet#*:}
  case "$run_id:$step:$duration" in *[!A-Za-z0-9_:.-]*) return 0 ;; esac
  [ -n "$run_id" ] && [ -n "$step" ] && [ -n "$duration" ] || return 0
  episode="$run_id:$step"
  [ "$(cat "$reported" 2>/dev/null || true)" != "$episode" ] || return 0
  reason="stale: $win (pipeline step $step quiet for $duration; inspect the step log)"
  fm_wake_append stale "$win" "$reason" || exit 1
  printf '%s' "$episode" > "$reported"
  wake "$reason"
}

busy_static_absorb_finished() {  # <window> <task> <since-file> <escalation-file> <suppressor-file>
  operator_is_finished "$2" || return 1
  # Never latch a finished result: the next poll checks current state again.
  rm -f "$3" "$4" "$5"
  triage_log "absorbed busy (task already finished): $1"
}

suspend_busy_episode() {  # <window> <since-file>
  local task marker epoch
  if ! afk_present; then
    rm -f "$2"
    return 0
  fi
  task=$(window_to_task "$1" "$STATE")
  marker="$STATE/.subsuper-stale-$(printf '%s' "$task" | tr ':/.' '___')"
  [ -e "$marker" ] || return 0
  epoch=$(cat "$marker" 2>/dev/null || date +%s)
  printf -- '-%s\n' "${epoch#-}" > "$marker"
}

# Repeat-poll wedge-timer bookkeeping for an already-classified stale hash
# absorbed as provably-working - repairs a missing/corrupt timer (self-heals a
# sentry restart between recording the hash and recording the timer), or
# escalates once STALE_ESCALATE_SECS have elapsed. Shared by both places a hash
# can be absorbed this way: the plain non-terminal path, and the
# stale_is_terminal-overridden path (a commander-relevant status-log line that
# an active run/busy pane outranked). Reads the operator state only at the
# threshold crossing, never per poll: a still-active run-step there defers the
# escalation and restarts the idle clock, so the wedge limit applies again once
# that step ends.
wedge_timer_check() {  # <window> <since-file> <triage-label> <escalation-count-file> [context]
  local win=$1 since_file=$2 label=$3 escalation_file=$4 context=${5:-} since age n reason
  [ -z "$context" ] || context=", $context"
  since=$(cat "$since_file" 2>/dev/null || true)
  case "$since" in
    ''|*[!0-9]*)
      date +%s > "$since_file"
      triage_log "absorbed $label timer reset: $win"
      ;;
    *)
      age=$(( $(date +%s) - since ))
      if [ "$age" -ge "$STALE_ESCALATE_SECS" ] && window_run_step_active "$win"; then
        date +%s > "$since_file"
        triage_log "absorbed $label (active run-step, wedge deferred): $win"
      elif [ "$age" -ge "$STALE_ESCALATE_SECS" ]; then
        n=$(( $(cat "$escalation_file" 2>/dev/null || echo 0) + 1 ))
        echo "$n" > "$escalation_file"
        reason="stale: $win (idle ${age}s, possible wedge, escalation $n${context})"
        if [ "$n" -ge "$SQUAD_WEDGE_DEMAND_INSPECT_COUNT" ]; then
          reason="stale: $win (idle ${age}s, possible wedge, escalation $n${context}, demand-deep-inspection: same pane has wedge-escalated $n times in a row - do not re-absorb on the run-step/pane state alone)"
        fi
        fm_wake_append stale "$win" "$reason" || exit 1
        rm -f "$since_file"
        wake "$reason"
      fi
      ;;
  esac
}

# Independent of pane hashes and pause suppression: an idle dirty worktree is
# unfinished work, even if a footer keeps changing. Never write the Git index.
# Reset on busy/clean/terminal; a failed read is cannot-evaluate and keeps the
# clock; report once per continuous idle-dirty episode.
dirty_worktree_check() {  # <window> <task> <key> <busy: 0=yes> <last-status>
  local win=$1 task=$2 marker="$STATE/.dirty-since-$3" unreadable="$STATE/.dirty-unreadable-$3" busy=$4 last=$5 wt dirt since age reason
  if [ "$busy" -eq 0 ] || status_is_terminal_verb "$last"; then
    rm -f "$marker" "$unreadable"
    return
  fi
  wt=$(awk '/^worktree=/ {sub(/^worktree=/, ""); print; exit}' "$STATE/$task.meta") || true
  if [ -z "$wt" ] || [ ! -d "$wt" ]; then
    rm -f "$marker" "$unreadable"
    return
  fi
  if ! dirt=$(git --no-optional-locks -C "$wt" status --porcelain --untracked-files=normal 2>/dev/null); then
    if [ ! -e "$unreadable" ]; then
      : > "$unreadable"
      triage_log "cannot evaluate worktree status (git status failed): $win"
    fi
    return
  fi
  rm -f "$unreadable"
  if [ -z "$dirt" ]; then
    rm -f "$marker"
    return
  fi
  since=$(cat "$marker" 2>/dev/null || true)
  case "$since" in
    reported) return ;;
    ''|*[!0-9]*) date +%s > "$marker"; return ;;
  esac
  age=$(( $(date +%s) - since ))
  [ "$age" -ge "$STALE_ESCALATE_SECS" ] || return 0
  if window_run_step_active "$win" || operator_is_finished "$task"; then
    date +%s > "$marker"
    return
  fi
  reason="stale: $win (operator idle with uncommitted work for ${age}s; inspect the unfinished work)"
  fm_wake_append stale "$win" "$reason" || exit 1
  printf 'reported\n' > "$marker"
  wake "$reason"
}

# Keep pause identity and age separate from hash/cadence markers. Return 0
# for expired pauses, so only the ordinary pause cadence suppresses repeats;
# independent pane-signature and terminal evaluation must still run.
# Initial age uses the status mtime (the log has no event timestamps); later
# unrelated appends cannot move the clock. Active runs and busy panes defer.
pause_age_check() {  # <window> <task> <key> <busy: 0=yes>
  local win=$1 task=$2 marker="$STATE/.pause-episode-$3" busy=$4 episode saved since reported age reason valid=1
  episode=$(status_pause_episode "$STATE/$task.status")
  if [ -z "$episode" ]; then rm -f "$marker"; return 1; fi
  saved='' since='' reported=''
  read -r saved since reported 2>/dev/null < "$marker" || true
  case "$since" in ''|*[!0-9]*) valid=0 ;; esac
  if [ "$saved" != "$episode" ] || [ "$valid" -eq 0 ]; then
    since=$(stat_mtime "$STATE/$task.status") || true
    case "$since" in ''|*[!0-9]*) since=$(date +%s) ;; esac
    reported=0
    printf '%s %s 0\n' "$episode" "$since" > "$marker"
  fi
  age=$(( $(date +%s) - since ))
  [ "$age" -ge "$PAUSE_MAX_SECS" ] || return 1
  [ "$busy" -eq 0 ] && return 1
  [ "$reported" = 1 ] && return 0
  if window_run_step_active "$win"; then
    printf '%s %s 0\n' "$episode" "$(date +%s)" > "$marker"
    return 1
  fi
  if operator_is_finished "$task"; then
    printf '%s %s 0\n' "$episode" "$(date +%s)" > "$marker"
    return 0
  fi
  reason="stale: $win (declared pause aged out after ${age}s; confirm or clear the declared pause)"
  fm_wake_append stale "$win" "$reason" || exit 1
  printf '%s %s 1\n' "$episode" "$since" > "$marker"
  wake "$reason"
}

# Explicit cannot-evaluate for the pane-signature rule: an unreadable complete
# viewport is neither progress nor a stall, so it never advances, resets, or
# invents an episode. Logged once per episode per window so a backend without a
# complete-viewport read names the limitation without flooding the triage log.
pane_signature_cannot_evaluate() {  # <window> <key> <limitation>
  local win=$1 key=$2 why=$3 marker="$STATE/.sig-unreadable-$2"
  [ -e "$marker" ] && return 0
  : > "$marker"
  triage_log "cannot evaluate pane signature (${why}): $win"
}

# Name a composer deferral once per distinct stuck signature: the signature name
# and the unchanged-pane hash identify the episode, so a new signature or a
# changed byte re-arms the note. Away mode polls for the whole episode, so an
# unconditional line here would rotate the bounded triage log.
pane_signature_deferral_note() {  # <window> <key> <name> <hash>
  local win=$1 marker="$STATE/.sig-deferred-log-$2" token="$3:$4"
  [ "$(cat "$marker" 2>/dev/null || true)" = "$token" ] && return 0
  printf '%s' "$token" > "$marker"
  triage_log "deferred pane signature ($3, idle pane holds input in its composer): $win"
}

# Third independent objective rule, sharing no timer with the dirty-worktree or
# pause-age rules: the task's complete rendered pane is its actual endpoint, so a
# byte-identical pane that keeps showing a stuck signature (bin/sq-classify-lib.sh's
# pane_signature_classify: a compaction banner, a cancelled/interrupted turn, or an
# error dialog) is stalled evidence regardless of the latest status line, of a
# declared pause, and of a harness busy claim. The escalation names the observed
# signature text and the hash of the complete rendered output it was taken from.
# A changed byte restarts the clock, an active drill run-step defers it, and
# unreadable output is cannot-evaluate (never progress, never a verdict).
pane_signature_check() {  # <window> <task> <key> <backend> <busy: 0=yes> <rendered>
  local win=$1 task=$2 key=$3 backend=$4 busy=$5 rendered=$6
  local hashfile="$STATE/.sig-hash-$3" sincefile="$STATE/.sig-since-$3"
  local reportedfile="$STATE/.sig-reported-$3" deferralfile="$STATE/.sig-deferred-log-$3"
  local sig name observed h since age composer note reason
  rm -f "$STATE/.sig-unreadable-$3"
  if status_is_terminal_verb "$(last_status_state_line "$STATE/$task.status")"; then
    rm -f "$hashfile" "$sincefile" "$reportedfile" "$deferralfile"
    return
  fi
  sig=$(printf '%s\n' "$rendered" | pane_signature_classify) || sig=
  if [ -z "$sig" ]; then
    rm -f "$hashfile" "$sincefile" "$reportedfile" "$deferralfile"
    return
  fi
  name=${sig%%|*}
  observed=${sig#*|}
  h=$(printf '%s' "$rendered" | hash_pane)
  if [ "$(cat "$hashfile" 2>/dev/null || true)" != "$h" ]; then
    printf '%s' "$h" > "$hashfile"
    date +%s > "$sincefile"
    rm -f "$reportedfile" "$deferralfile"
    return
  fi
  since=$(cat "$sincefile" 2>/dev/null || true)
  case "$since" in ''|*[!0-9]*) date +%s > "$sincefile"; return ;; esac
  age=$(( $(date +%s) - since ))
  [ "$age" -ge "$STALE_ESCALATE_SECS" ] || return 0
  [ "$(cat "$reportedfile" 2>/dev/null || true)" = "$name" ] && return 0
  if window_run_step_active "$win" || operator_is_finished "$task"; then
    date +%s > "$sincefile"
    return
  fi
  composer=$(fm_backend_composer_state "$backend" "$win" 2>/dev/null || printf unknown)
  note=
  if [ "$busy" -ne 0 ]; then
    case "$composer" in
      empty) note=', idle empty composer' ;;
      pending|pending-unproven)
        date +%s > "$sincefile"
        pane_signature_deferral_note "$win" "$key" "$name" "$h"
        return 0 ;;
    esac
  fi
  reason="stale: $win (pane signature: ${name} \"${observed}\"${note}, complete rendered output unchanged for ${age}s at hash ${h:0:12}; inspect the stuck pane)"
  fm_wake_append stale "$win" "$reason" || exit 1
  printf '%s' "$name" > "$reportedfile"
  wake "$reason"
}

# The pause-era evidence identity for <key>: a dirty-worktree episode or a live
# pane-signature episode that is still accumulating readable evidence, so away
# mode must let that rule hand off the named evidence instead of pre-empting it
# with a plain window identity. Empty when no rule owns the handoff; a
# cannot-evaluate marker means the rule is not accumulating evidence, so it must
# not suppress the plain handoff.
pause_era_evidence_state() {  # <key>
  local key=$1 evidence
  if [ -e "$STATE/.dirty-since-$key" ] && [ ! -e "$STATE/.dirty-unreadable-$key" ]; then
    evidence=$(cat "$STATE/.dirty-since-$key" 2>/dev/null || true)
    printf 'dirty:%s' "$evidence"
    return 0
  fi
  [ -e "$STATE/.sig-hash-$key" ] && [ ! -e "$STATE/.sig-unreadable-$key" ] || return 1
  evidence=$(cat "$STATE/.sig-hash-$key" 2>/dev/null || true)
  printf 'sig:%s' "$evidence"
}

pause_era_evidence_tracking() {  # <key>
  [ -n "$(pause_era_evidence_state "$1")" ]
}

# Name the pause-era ownership deferral once per distinct evidence state: away
# mode keeps polling for the whole episode, so an unconditional line here would
# rotate the bounded triage log. A new dirty clock or signature hash re-arms the
# note without changing the ownership verdict.
pause_era_deferral_note() {  # <window> <key> <plain|busy>
  local win=$1 key=$2 kind=$3 marker="$STATE/.deferred-log-$2" token
  token=$(pause_era_evidence_state "$key") || return 1
  [ -n "$token" ] || return 1
  [ "$(cat "$marker" 2>/dev/null || true)" = "$token" ] && return 0
  printf '%s' "$token" > "$marker"
  triage_log "deferred $kind handoff (a pause-era rule owns the named evidence): $win"
}

# Absorb a stale pane under a declared external-wait pause (paused:) or a
# dead-agent commander-held transfer, and re-surface it once every
# PAUSE_RESURFACE_SECS for a recheck so it cannot rot invisibly. Called on any
# stale poll once pause_state_class permits the bounded cadence, so it must be
# cheap: it NEVER re-reads crew state. The re-surface age is anchored on the
# status file mtime, not a per-hash marker, so a churny idle pane (a ticking
# clock, a token counter) cannot keep resetting the cadence the way a hash-tied
# timer would. A .paused-resurfaced-<key> throttle marker records the last
# re-surface epoch so, once past the window, it fires once per window rather than
# every poll. Advances the stale suppressor to <hash> and flags the key paused.
handle_paused_stale() {  # <window> <task> <hash>
  local win=$1 task=$2 h=$3 key statusf mtime age rf rf_age reason
  key=$(printf '%s' "$win" | tr ':/.' '___')
  printf '%s' "$h" > "$STATE/.stale-$key"
  : > "$STATE/.paused-$key"
  rm -f "$STATE/.stale-since-$key" "$STATE/.wedge-escalations-$key"
  [ "${pause_cadence_suppressed:-0}" -eq 0 ] || return 0
  statusf="$STATE/$task.status"
  mtime=$(stat_mtime "$statusf") || true
  case "$mtime" in ''|*[!0-9]*) mtime=$(date +%s) ;; esac
  age=$(( $(date +%s) - mtime ))
  rf="$STATE/.paused-resurfaced-$key"
  rf_age=$(age_of "$rf")   # 999999 when no prior re-surface
  if [ "$age" -ge "$PAUSE_RESURFACE_SECS" ] && [ "$rf_age" -ge "$PAUSE_RESURFACE_SECS" ]; then
    reason="stale: $win (paused ${age}s, awaiting external - declared pause, rechecked on a long cadence not a wedge; confirm the wait still holds)"
    fm_wake_append stale "$win" "$reason" || exit 1
    date +%s > "$rf"
    wake "$reason"
  fi
  triage_log "absorbed stale (paused, awaiting external, age ${age}s): $win"
}

clear_pause_state() {  # <window>
  local win=$1 key
  key=${win//:/_}
  key=${key//\//_}
  key=${key//./_}
  rm -f "$STATE/.paused-$key" "$STATE/.paused-rechecked-$key" "$STATE/.paused-resurfaced-$key"
}

clear_pause_tracking() {  # <window>
  local win=$1 key
  key=${win//:/_}
  key=${key//\//_}
  key=${key//./_}
  clear_pause_state "$win"
  rm -f "$STATE/.stale-$key" "$STATE/.stale-since-$key" "$STATE/.wedge-escalations-$key"
}

# Reconcile a declared pause or commander-held status with authoritative crew state.
# Only a confidently dead ordinary crew may recover paused classification after
# sq-crew-state has fallen back to stopped or unknown.
pause_state_class() {  # <window> <task>
  local win=$1 task=$2 key last recheck_file class agent_alive verdict src
  key=${win//:/_}
  key=${key//\//_}
  key=${key//./_}
  last=$(last_status_state_line "$STATE/$task.status")
  recheck_file="$STATE/.paused-rechecked-$key"
  if ! status_is_paused_or_commander_held "$last"; then
    class=$(operator_absorb_class "$task")
    if [ "$class" = paused ]; then
      printf 'paused'
      return
    fi
    rm -f "$recheck_file"
    printf '%s' "$class"
    return
  fi
  if [ -e "$STATE/.paused-$key" ] && [ "$(age_of "$recheck_file")" -lt "$STALE_ESCALATE_SECS" ]; then
    if [ "$(window_kind "$win")" != xo ]; then
      agent_alive=$(fm_backend_agent_alive "$(window_backend "$win")" "$win" 2>/dev/null) || agent_alive=unknown
      if [ "$agent_alive" != dead ]; then
        rm -f "$recheck_file"
        printf 'none'
        return
      fi
    fi
    printf 'paused'
    return
  fi
  verdict=$(operator_absorb_verdict "$task")
  class=${verdict%% *}
  src=${verdict#* }
  if [ "$class" = working ] && [ "$src" = run-step ]; then
    rm -f "$recheck_file"
    printf 'working'
    return
  fi
  if [ "$class" = working ]; then
    # A busy pane alone, with no genuine active run-step, must not override a
    # declared pause - treat it as inconclusive and fall through to the
    # dead-agent recovery check below, same as no absorb-class match at all.
    class=none
  fi
  if [ "$(window_kind "$win")" != xo ]; then
    agent_alive=$(fm_backend_agent_alive "$(window_backend "$win")" "$win" 2>/dev/null) || agent_alive=unknown
    if [ "$agent_alive" != dead ]; then
      rm -f "$recheck_file"
      printf 'none'
      return
    fi
  fi
  [ "$class" = none ] && [ "${agent_alive:-unknown}" = dead ] && class=paused
  case "$class" in
    paused) date +%s > "$recheck_file" ;;
    *) rm -f "$recheck_file" ;;
  esac
  printf '%s' "$class"
}

surface_nonterminal_stale() {  # <window> <hash>
  local win=$1 h=$2 key task last rf rf_age
  key=$(printf '%s' "$win" | tr ':/.' '___')
  task=$(window_to_task "$win" "$STATE")
  last=$(last_status_state_line "$STATE/$task.status")
  if status_is_paused "$last" && [ "${pause_cadence_suppressed:-0}" -eq 1 ]; then
    handle_paused_stale "$win" "$task" "$h"
    return
  fi
  if status_is_paused_or_commander_held "$last" || [ "$(operator_absorb_class "$task")" = paused ]; then
    # A live declared pause or decision-parked run is intentionally surfaced once so Squad can confirm
    # the external wait, but changing pane footer text must not turn that
    # confirmation into a wake on every poll. Use the same per-key cadence marker
    # as pause re-surfacing; its mtime is independent of pane content.
    rf="$STATE/.paused-resurfaced-$key"
    rf_age=$(age_of "$rf")
    if [ -e "$rf" ] && [ "$rf_age" -lt "$PAUSE_RESURFACE_SECS" ]; then
      printf '%s' "$h" > "$STATE/.stale-$key"
      : > "$STATE/.paused-$key"
      rm -f "$STATE/.stale-since-$key" "$STATE/.wedge-escalations-$key"
      # Refresh the throttle marker so a changing pane footer cannot age it past
      # PAUSE_RESURFACE_SECS between polls and re-trigger surfacing on the next
      # first-hash sighting.
      date +%s > "$rf"
      triage_log "absorbed stale (paused live recheck throttle): $win"
      return
    fi
  fi
  fm_wake_append stale "$win" "stale: $win" || exit 1
  printf '%s' "$h" > "$STATE/.stale-$key"
  rm -f "$STATE/.stale-since-$key"
  if status_is_paused_or_commander_held "$last"; then
    : > "$STATE/.paused-$key"
    date +%s > "$STATE/.paused-rechecked-$key"
    date +%s > "$STATE/.paused-resurfaced-$key"
  else
    rm -f "$STATE/.paused-$key" "$STATE/.paused-rechecked-$key" "$STATE/.paused-resurfaced-$key"
  fi
  wake "stale: $win"
}

# Check and heartbeat cadence must survive actionable exits and restarts: the
# sentry may be relaunched before in-memory counters reach their threshold on a
# busy unit. Persist the schedule as file mtimes instead.
age_of() {  # seconds since file mtime; "due immediately" if missing
  local f=$1 m
  m=$(stat_mtime "$f") || { echo 999999; return; }
  echo $(( $(date +%s) - m ))
}

# signal_task_has_record: 0 iff the task a signal file belongs to still has its
# state/<id>.meta. The id is the file's basename without its .status or
# .turn-ended suffix; a live task always has one.
signal_task_has_record() {  # <signal-file>
  local task=${1##*/}
  task=${task%.status}
  task=${task%.turn-ended}
  [ -e "$STATE/$task.meta" ]
}

# A terminal execution with no agent behind its recorded pane is not a fresh
# signal source, even after its dedup signatures are retired. Otherwise the
# still-present status and turn-end files would re-wake on every poll.
signal_task_is_terminal_and_agentless() {  # <signal-file>
  local task=${1##*/} target meta
  task=${task%.status}
  task=${task%.turn-ended}
  meta="$STATE/$task.meta"
  [ -e "$meta" ] || return 1
  target=$(fm_backend_target_of_meta "$meta" 2>/dev/null || true)
  [ -n "$target" ] || return 1
  window_is_terminal_and_agentless "$target" "$task" 1
}

# Keep the first commander-relevant terminal status observable when no agent
# remains. The heartbeat marker records delivery independently of .seen-* so
# the stale skip may still retire every signal signature without repeating the
# notice on later polls.
signal_terminal_notice_is_unsurfaced() {  # <signal-file>
  local f=$1 task last surfaced
  case "$f" in *.status) ;; *) return 1 ;; esac
  task=${f##*/}
  task=${task%.status}
  last=$(last_status_line "$f")
  status_is_commander_relevant "$last" || return 1
  surfaced=$(cat "$(_hb_surfaced_path "$task")" 2>/dev/null || true)
  [ "$surfaced" != "$last" ]
}

# The one owner of the terminal-agentless retirement gate: a signal whose task is
# terminal with no agent left, and whose commander-relevant notice is already
# surfaced (or is not a status notice at all), is retired here instead of being
# reported. Both the scan and the wake-boundary re-validation call this, so the
# pair cannot drift and the re-validation never retires a notice the scan chose
# to keep. Returns 0 when it handled (retired) the file.
retire_terminal_agentless_signal() {  # <signal-file>
  local f=$1 task
  signal_task_is_terminal_and_agentless "$f" || return 1
  signal_terminal_notice_is_unsurfaced "$f" && return 1
  task=${f##*/}
  task=${task%.status}
  task=${task%.turn-ended}
  retire_task_watcher_markers "$STATE" "$task"
  return 0
}

# Layer 2 + 3 signal scan: status files and turn-end markers. Each file is
# compared against a persisted size:mtime signature (.seen-*) rather than
# mtime-vs-a-startup-touch, so signals that land while no sentry is running
# are caught by the next one, and same-second writes cannot slip through a
# strict -nt comparison. Prints one "<seen-file>\t<sig>\t<file>" line per
# changed file; its other writes are the orphan drop and the terminal-agentless
# marker retirement below, and both only run for a file that would otherwise be
# reported. .seen-* is updated only after the wake is either surfaced or
# intentionally absorbed, so a sentry killed mid-cycle never swallows a signal.
# A signal whose task record is gone belongs to a torn-down task that nothing
# supervises: it is dropped with its .seen-* marker here, so a late turn-end
# touch cannot keep waking Squad for a task that no longer exists.
scan_signals() {
  local f sig sf task
  for f in "$STATE"/*.status "$STATE"/*.turn-ended; do
    [ -e "$f" ] || continue
    sf="$STATE/.seen-$(basename "$f" | tr '.' '_')"
    if ! signal_task_has_record "$f"; then
      rm -f "$sf"
      continue
    fi
    sig=$(stat_sig "$f") || continue
    [ "$sig" = "$(cat "$sf" 2>/dev/null)" ] && continue
    task=$(basename "$f"); task=${task%.*}
    if grep -q '^orca_host_workspace_id=' "$STATE/$task.meta" 2>/dev/null; then
      "$SCRIPT_DIR/sq-orca-tab.sh" "$task" sync >&2 || triage_log "Orca tab update deferred for $task"
    fi
    retire_terminal_agentless_signal "$f" && continue
    printf '%s\t%s\t%s\n' "$sf" "$sig" "$f"
  done
  return 0
}

# drop_orphan_signal_entries: filter pending "<seen-file>\t<sig>\t<file>"
# entries down to the ones whose task record still exists, dropping the
# .seen-* marker of an entry whose task record disappeared while the grace
# sleep was in flight. This is the wake-boundary half of the orphan rule: a
# teardown that lands inside SIGNAL_GRACE must not wake Squad for a task that
# nothing supervises any more.
drop_orphan_signal_entries() {  # <pending>...
  local sf sig f
  printf '%s\n' "$@" | while IFS=$(printf '\t') read -r sf sig f; do
    [ -n "$sf" ] || continue
    if ! signal_task_has_record "$f"; then
      rm -f "$sf"
    elif retire_terminal_agentless_signal "$f"; then
      continue
    else
      printf '%s\t%s\t%s\n' "$sf" "$sig" "$f"
    fi
  done
}

# Deliver a durably queued process-event result to Squad. Publication is
# owned by bin/sq-procevent.sh - by the runner at capture time and by reconcile's
# re-announcement - so this decides only whether a queued check record has been
# surfaced yet, then reports it through the same actionable exit every other wake
# uses. Without it a captured result sits on the queue until something else
# happens to wake Squad, which is exactly the missed delivery this repairs.
# Dedup uses the same .seen-* discipline as scan_signals: the durable record is
# always written before its marker, so nothing is suppressed before it is queued,
# and re-announcement, drain-time deduplication, and the handled acknowledgement
# keep their existing owners untouched.
procevent_surfaced_marker() {  # <queue-key>
  printf '%s/.seen-procevent-%s' "$STATE" "$(printf '%s' "$1" | LC_ALL=C od -An -tx1 | tr -d ' \n')"
}

procevent_surface_after_output() {
  local output_status=$1 key marker tmp status=0
  if [ "$output_status" -eq 0 ]; then
    for key in $PROCEVENT_SURFACED; do
      marker=$(procevent_surfaced_marker "$key")
      tmp=$(umask 077; mktemp "$STATE/.seen-procevent.XXXXXX") || { status=1; continue; }
      if ! mv -f -- "$tmp" "$marker"; then
        rm -f -- "$tmp"
        status=1
      fi
    done
  fi
  fm_lock_release "$SQUAD_WAKE_QUEUE_LOCK"
  return "$status"
}

procevent_surface_queued() {
  local key reason
  PROCEVENT_SURFACED=
  [ -s "$SQUAD_WAKE_QUEUE" ] || return 0
  fm_lock_acquire_wait "$SQUAD_WAKE_QUEUE_LOCK"
  while IFS= read -r key; do
    case "$key" in procevent:*) ;; *) continue ;; esac
    [ -e "$(procevent_surfaced_marker "$key")" ] && continue
    PROCEVENT_SURFACED="$PROCEVENT_SURFACED $key"
  done < <(fm_wake_queued_keys_locked check)
  if [ -z "$PROCEVENT_SURFACED" ]; then
    fm_lock_release "$SQUAD_WAKE_QUEUE_LOCK"
    return 0
  fi
  reason="check: process-event result captured:$PROCEVENT_SURFACED"
  SQUAD_WAKE_POST_OUTPUT_ACTION=procevent_surface_after_output
  wake "$reason"
}

run_check_process() {
  local c=$1
  shift
  if [ "${SQUAD_CHECK_FORCE_FALLBACK:-0}" != 1 ] && command -v timeout >/dev/null 2>&1; then
    exec timeout "$CHECK_TIMEOUT" bash "$c" "$@"
  elif [ "${SQUAD_CHECK_FORCE_FALLBACK:-0}" != 1 ] && command -v gtimeout >/dev/null 2>&1; then
    exec gtimeout "$CHECK_TIMEOUT" bash "$c" "$@"
  else
    # shellcheck disable=SC2016  # single quotes are deliberate: Perl expands its own variables.
    exec perl -e 'my $t = shift; my $owned = shift; my $pid = fork; die "fork failed" unless defined $pid; if (!$pid) { setpgrp(0, 0) unless $owned; exec @ARGV } my $group = $owned ? getpgrp(0) : $pid; my $stop = sub { $SIG{HUP} = $SIG{INT} = $SIG{TERM} = "IGNORE"; kill "TERM", -$group; select undef, undef, undef, 0.2; kill "KILL", -$group; waitpid $pid, 0; exit 124 }; local $SIG{ALRM} = $stop; local $SIG{HUP} = $stop; local $SIG{INT} = $stop; local $SIG{TERM} = $stop; alarm $t; waitpid $pid, 0; exit($? >> 8)' "$CHECK_TIMEOUT" "${SQUAD_CHECK_OWNED_GROUP:-0}" bash "$c" "$@"
  fi
}

run_check() {
  ( run_check_process "$@" ) 2>/dev/null || true
}

SQUAD_ACTIVE_CHECK_PID=
SQUAD_ACTIVE_CHECK_PGID=
SQUAD_CHECK_OUTPUT=
SQUAD_CHECK_RESULT=
SQUAD_CHECK_SIGNAL_PENDING=

fm_check_output_cleanup() {
  [ -z "$SQUAD_CHECK_OUTPUT" ] || rm -f -- "$SQUAD_CHECK_OUTPUT"
  SQUAD_CHECK_OUTPUT=
}

fm_active_check_stop() {
  local pid=${SQUAD_ACTIVE_CHECK_PID:-} pgid=${SQUAD_ACTIVE_CHECK_PGID:-} i
  [ -n "$pid" ] || [ -n "$pgid" ] || return 0
  [ -z "$pgid" ] || kill -TERM -- "-$pgid" 2>/dev/null || true
  [ -z "$pid" ] || kill -TERM "$pid" 2>/dev/null || true
  i=0
  while [ -n "$pgid" ] && kill -0 -- "-$pgid" 2>/dev/null && [ "$i" -lt 20 ]; do
    sleep 0.01
    i=$((i + 1))
  done
  [ -z "$pgid" ] || kill -KILL -- "-$pgid" 2>/dev/null || true
  [ -z "$pid" ] || kill -KILL "$pid" 2>/dev/null || true
  [ -z "$pid" ] || wait "$pid" 2>/dev/null || true
  i=0
  while [ -n "$pgid" ] && kill -0 -- "-$pgid" 2>/dev/null && [ "$i" -lt 100 ]; do
    sleep 0.01
    i=$((i + 1))
  done
  if [ -n "$pgid" ] && kill -0 -- "-$pgid" 2>/dev/null; then
    return 1
  fi
  SQUAD_ACTIVE_CHECK_PID=
  SQUAD_ACTIVE_CHECK_PGID=
}

run_check_capture() {
  local pgid
  fm_check_output_cleanup
  SQUAD_CHECK_RESULT=
  SQUAD_CHECK_OUTPUT=$(mktemp "$STATE/.sq-check-output.XXXXXX") || return 1
  chmod 0600 "$SQUAD_CHECK_OUTPUT" || { fm_check_output_cleanup; return 1; }
  SQUAD_CHECK_SIGNAL_PENDING=
  trap 'SQUAD_CHECK_SIGNAL_PENDING=1' HUP INT TERM
  set -m
  ( SQUAD_CHECK_OWNED_GROUP=1 run_check_process "$@" ) > "$SQUAD_CHECK_OUTPUT" 2>/dev/null &
  SQUAD_ACTIVE_CHECK_PID=$!
  SQUAD_ACTIVE_CHECK_PGID=$SQUAD_ACTIVE_CHECK_PID
  set +m
  pgid=$(ps -o pgid= -p "$SQUAD_ACTIVE_CHECK_PID" 2>/dev/null | tr -d '[:space:]')
  trap 'exit 1' HUP INT TERM
  if [ -n "$pgid" ] && [ "$pgid" != "$SQUAD_ACTIVE_CHECK_PGID" ]; then
    fm_active_check_stop || true
    fm_check_output_cleanup
    return 1
  fi
  [ -z "$SQUAD_CHECK_SIGNAL_PENDING" ] || exit 1
  wait "$SQUAD_ACTIVE_CHECK_PID" 2>/dev/null || true
  SQUAD_ACTIVE_CHECK_PID=
  fm_active_check_stop || return 1
  SQUAD_CHECK_RESULT=$(cat "$SQUAD_CHECK_OUTPUT" 2>/dev/null || true)
  fm_check_output_cleanup
}

# Surfaced-marker bookkeeping for the heartbeat backstop is owned by
# sq-push-transition-lib.sh because push and poll paths must write one format.
# Mark every current commander-relevant status as surfaced. Called after the
# heartbeat backstop enqueues its wake, so the same statuses are not re-surfaced
# by the next heartbeat.
mark_all_commander_relevant_surfaced() {
  local f task last
  while IFS=$(printf '\t') read -r f task last; do
    [ -n "$f" ] || continue
    printf '%s' "$last" > "$(_hb_surfaced_path "$task")"
  done < <(scan_commander_relevant_statuses "$STATE")
}

# Cheap heartbeat unit-scan (the always-on twin of the daemon's catch-all). 0 if
# any commander-relevant status has NOT already been surfaced to Squad (its
# content differs from the .hb-surfaced-<task> marker). Pure detect, no side
# effects: the caller enqueues first, then marks surfaced. Because every
# commander-relevant signal/stale already marks itself surfaced when it wakes
# Squad, this normally finds nothing and the heartbeat is absorbed; it
# surfaces only a commander-relevant status the per-wake path absorbed by mistake -
# the fail-safe backstop.
heartbeat_scan_finds_actionable() {
  local f task last surfaced
  while IFS=$(printf '\t') read -r f task last; do
    [ -n "$f" ] || continue
    surfaced=$(cat "$(_hb_surfaced_path "$task")" 2>/dev/null || true)
    [ "$surfaced" = "$last" ] && continue
    return 0
  done < <(scan_commander_relevant_statuses "$STATE")
  return 1
}

# event_wait_or_sleep: the terminal wait of each supervision cycle. For a base
# with push-capable windows (herdr, or TUIOS on a daemon that advertises a
# verified subscribe verb), it replaces the blind `sleep POLL` with a bounded
# wait on the backend's native transition stream, so an operator going
# `blocked` wakes the supervisor sub-second instead of after the stale-pane
# wedge timer. For every other base - no push-capable window, or backend not
# capable - it sleeps POLL, byte-for-byte today's behavior. The poll loop above
# still runs every cycle, so this only ever SHORTENS latency; it can never drop
# an escalation (the poll loop is the permanent fail-closed backstop). This
# preserves the single live supervision cycle: the reader is a short-lived
# subprocess of THIS sentry, not a second sentry, so every guard/beacon/arm/
# turn-end mechanism is unchanged.
#
# A reader that keeps failing is a DEGRADED path, never an off switch: crossing
# EVENT_CAP_FAIL_MAX publishes the durable degradation record the guard and
# health surfaces read (naming the backend, the failure count, and the reason),
# keeps polling, and retries on a bounded exponential backoff. A retry that
# works - a real wait, or a successful capability re-probe - re-enables the path
# and reports the recovery, clearing the record.

# event_path_degrade <backend> <reason>: publish or refresh the degradation
# record and schedule the next bounded retry. Never exits; reporting can never
# take supervision down.
event_path_degrade() {
  local backend=$1 reason=$2 now
  now=$(date +%s)
  _event_cap_reason=$reason
  if [ "$_event_cap_degraded" = 1 ]; then
    _event_cap_backoff=$((_event_cap_backoff * 2))
    [ "$_event_cap_backoff" -le "$EVENT_CAP_RETRY_MAX_SECS" ] || _event_cap_backoff=$EVENT_CAP_RETRY_MAX_SECS
  else
    _event_cap_degraded=1
    _event_cap_degraded_fails=$_event_cap_fails
    _event_cap_since=$now
    _event_cap_backoff=$EVENT_CAP_RETRY_BASE_SECS
  fi
  _event_cap_ok=0
  _event_cap_retry_at=$((now + _event_cap_backoff))
  printf 'sentry: event path DEGRADED - %s disabled after %s consecutive event-path failures (%s); still polling, retrying in %ss\n' \
    "$backend" "$_event_cap_fails" "$reason" "$_event_cap_backoff" >&2
  fm_event_path_record_write "$STATE" "$backend" "$_event_cap_fails" "$reason" "$_event_cap_since" "$_event_cap_key"
}

# event_path_recover <backend>: verified recovery - a reader wait or capability
# re-probe actually worked. Says RECOVERED when a degradation was open.
event_path_recover() {
  local backend=$1
  if [ "$_event_cap_degraded" = 1 ]; then
    printf 'sentry: event path RECOVERED - %s usable again after %s consecutive failures\n' \
      "$backend" "$_event_cap_degraded_fails" >&2
  fi
  event_path_clear
}

# event_path_close <reason>: the path no longer applies (its push window set
# disappeared or its backend:session key changed). Not a recovery: says CLOSED
# with the concrete reason when a degradation was open, then clears it.
event_path_close() {
  local reason=$1
  if [ "$_event_cap_degraded" = 1 ]; then
    printf 'sentry: event path CLOSED - push supervision no longer applies (%s); degradation cleared\n' \
      "$reason" >&2
  fi
  event_path_clear
}

# event_path_switch_key <old-key> <new-key> <present-keys>: the push target moved.
# An open degradation on <old-key> is parked while that key still has push
# windows, so the guard keeps reporting it; with no windows left it is closed
# loudly. A degradation parked on <new-key> resumes at once, still degraded.
event_path_switch_key() {
  local old=$1 new=$2 present=$3 backend
  if [ "$_event_cap_degraded" = 1 ] && [ -n "$old" ]; then
    case "$present" in
      *" $old "*)
        fm_event_path_parked_write "$STATE" "$old" "$_event_cap_degraded_fails" "$_event_cap_since" "$_event_cap_reason"
        printf 'sentry: event path %s stays DEGRADED - its push windows remain while %s is the push target\n' \
          "$old" "$new" >&2
        event_path_clear
        ;;
      *)
        event_path_close "the push window moved from $old to $new"
        ;;
    esac
  else
    event_path_close "the push window moved from ${old:-none} to $new"
  fi
  if fm_event_path_parked_pop "$STATE" "$new"; then
    backend=${new%%:*}
    _event_cap_degraded=1
    _event_cap_degraded_fails=$EVENT_PATH_PARKED_FAILURES
    _event_cap_fails=$EVENT_PATH_PARKED_FAILURES
    _event_cap_since=$EVENT_PATH_PARKED_SINCE
    _event_cap_reason=$EVENT_PATH_PARKED_REASON
    _event_cap_confirmed=1
    _event_cap_backoff=$EVENT_CAP_RETRY_BASE_SECS
    _event_cap_retry_at=0
    printf 'sentry: event path DEGRADED - %s is the push target again after %s consecutive event-path failures (%s); retrying now\n' \
      "$new" "$_event_cap_fails" "$_event_cap_reason" >&2
    fm_event_path_record_write "$STATE" "$backend" "$_event_cap_fails" "$_event_cap_reason" "$_event_cap_since" "$new"
  fi
}

# event_path_sweep_parked <present-keys>: a parked key whose push windows are
# gone is closed loudly and dropped; a parked key that still has windows stays.
event_path_sweep_parked() {
  local key
  while IFS= read -r key; do
    [ -n "$key" ] || continue
    printf 'sentry: event path CLOSED - push supervision no longer applies (no push window remains on %s); degradation cleared\n' \
      "$key" >&2
  done < <(fm_event_path_parked_sweep "$STATE" "$1")
}

event_path_clear() {
  [ "$_event_cap_degraded" != 1 ] || fm_event_path_record_clear "$STATE"
  _event_cap_degraded=0
  _event_cap_degraded_fails=0
  _event_cap_since=0
  _event_cap_retry_at=0
  _event_cap_backoff=0
  _event_cap_reason=""
  return 0
}

# event_path_restore: a sentry starting over a degradation it did not publish
# continues that episode. The inherited path is confirmed by definition (only a
# confirmed path degrades), so the record stays and the retry runs at once.
event_path_restore() {
  local key
  fm_event_path_record_read "$STATE" || return 0
  key=$EVENT_PATH_KEY
  if [ -z "$key" ] || [ "${key%%:*}" != "$EVENT_PATH_BACKEND" ]; then
    key=$(fm_event_path_confirmed_read "$STATE" "$EVENT_PATH_BACKEND")
  fi
  if [ -z "$key" ]; then
    printf 'sentry: event path CLOSED - inherited degradation of %s has no confirmed backend:session; cleared at startup\n' \
      "$EVENT_PATH_BACKEND" >&2
    fm_event_path_record_clear "$STATE"
    return 0
  fi
  _event_cap_key=$key
  _event_cap_confirmed=1
  _event_cap_degraded=1
  _event_cap_fails=$EVENT_PATH_FAILURES
  _event_cap_degraded_fails=$EVENT_PATH_FAILURES
  _event_cap_since=$EVENT_PATH_SINCE
  _event_cap_reason=$EVENT_PATH_REASON
  _event_cap_backoff=$EVENT_CAP_RETRY_BASE_SECS
  _event_cap_retry_at=0
  printf 'sentry: event path DEGRADED - %s carried over from the previous sentry after %s consecutive event-path failures (%s); retrying now\n' \
    "$EVENT_PATH_BACKEND" "$EVENT_PATH_FAILURES" "$EVENT_PATH_REASON" >&2
  fm_event_path_record_write "$STATE" "$EVENT_PATH_BACKEND" "$EVENT_PATH_FAILURES" \
    "$EVENT_PATH_REASON" "$EVENT_PATH_SINCE" "$key"
  return 0
}

# event_cap_schedule_retry: a failed probe that does not degrade the path waits
# on the same bounded backoff as a degradation, with no probe inside the window.
event_cap_schedule_retry() {
  if [ "$_event_cap_backoff" -gt 0 ]; then
    _event_cap_backoff=$((_event_cap_backoff * 2))
    [ "$_event_cap_backoff" -le "$EVENT_CAP_RETRY_MAX_SECS" ] || _event_cap_backoff=$EVENT_CAP_RETRY_MAX_SECS
  else
    _event_cap_backoff=$EVENT_CAP_RETRY_BASE_SECS
  fi
  _event_cap_ok=0
  _event_cap_retry_at=$(( $(date +%s) + _event_cap_backoff ))
}

event_wait_or_sleep() {
  local w b session first_backend="" first_session="" rec rc now detail errfile probeerr
  local windows=() present=" "
  while IFS= read -r w; do
    b=$(window_backend "$w")
    fm_backend_has_push "$b" || continue
    # XO endpoints are supervised via status writes, not pane/agent
    # state (an idle or blocked XO agent pane is healthy by design), so
    # they are excluded from the fast escalation exactly as the stale loop skips
    # them.
    [ "$(window_kind "$w")" = xo ] && continue
    session=${w%%:*}
    present="$present$b:$session "
    if [ -z "$first_backend" ]; then first_backend=$b; first_session=$session; fi
    # One socket connection covers one backend+session; a base normally has a
    # single herdr session. A window in a different backend/session stays on the
    # poll path this cycle.
    if [ "$b" != "$first_backend" ] || [ "$session" != "$first_session" ]; then
      continue
    fi
    windows+=("$w")
  done < <(recorded_windows)

  event_path_sweep_parked "$present"

  if [ "${#windows[@]}" -eq 0 ]; then
    # No push-capable window on this base: the event path does not apply. A
    # degradation left open is closed loudly. The usable state is dropped so a
    # returning window is probed again, while the confirmation for this
    # backend:session is kept.
    event_path_close "no push-capable window remains on this base"
    _event_cap_ok=0
    _event_cap_fails=0
    sleep "$POLL"
    return
  fi

  # Memoized capability verdict (fm_backend_events_capable runs a heavy schema
  # read): the backend/session key is the only thing that resets it, and the
  # confirmation (_event_cap_confirmed) is per key. A passed probe confirms the
  # path usable (_event_cap_ok=1).
  if [ "$_event_cap_key" != "$first_backend:$first_session" ]; then
    event_path_switch_key "$_event_cap_key" "$first_backend:$first_session" "$present"
    _event_cap_key="$first_backend:$first_session"
    _event_cap_ok=0
    _event_cap_confirmed=0
    if fm_event_path_confirmed_has "$STATE" "$_event_cap_key"; then
      _event_cap_confirmed=1
    fi
    if [ "$_event_cap_degraded" != 1 ]; then
      _event_cap_fails=0
    fi
  fi

  if [ "$_event_cap_ok" != 1 ]; then
    now=$(date +%s)
    if [ "$now" -lt "$_event_cap_retry_at" ]; then
      # Inside the backoff window: a degraded path keeps its record fresh (a live
      # sentry still owns it); a never-passed probe waits silently. Either way
      # take the ordinary poll, with no probe read.
      if [ "$_event_cap_degraded" = 1 ]; then
        fm_event_path_record_write "$STATE" "$first_backend" "$_event_cap_fails" \
          "$_event_cap_reason" "$_event_cap_since" "$_event_cap_key"
      fi
      sleep "$POLL"
      return
    fi
    probeerr="$STATE/.event-path-probe.err"
    : >"$probeerr" 2>/dev/null || probeerr=/dev/null
    if fm_backend_events_capable "$first_backend" "$first_session" 2>"$probeerr"; then
      _event_cap_ok=1
      _event_cap_confirmed=1
      _event_cap_fails=0
      fm_event_path_confirmed_write "$STATE" "$first_backend:$first_session"
    else
      # A failed probe on a confirmed path is a reader failure: it counts toward
      # the threshold and degrades visibly past it, naming the probe's own first
      # failing line. Every failed probe schedules the next attempt, so the path
      # is never left without a retry.
      if [ "$_event_cap_confirmed" = 1 ]; then
        _event_cap_fails=$((_event_cap_fails + 1))
        if [ "$_event_cap_fails" -ge "$EVENT_CAP_FAIL_MAX" ]; then
          detail=$(fm_event_path_clean "$(grep -m1 '[^[:space:]]' "$probeerr" 2>/dev/null)")
          event_path_degrade "$first_backend" "capability probe failed${detail:+: $detail}"
          sleep "$POLL"
          return
        fi
      fi
      event_cap_schedule_retry
      sleep "$POLL"
      return
    fi
  fi

  # Keep a clean no-event return from triggering the caller's errexit. A
  # command substitution assignment is itself a failing simple command when
  # the backend reports its normal "wait elapsed" result (rc=1). The reader's
  # stderr is kept so a failure records the backend's own reason rather than a
  # guess.
  errfile="$STATE/.event-path-reader.err"
  : >"$errfile" 2>/dev/null || errfile=/dev/null
  if rec=$(SQUAD_BACKEND_EVENTS_CAPABILITY_CONFIRMED=1 fm_backend_wait_transition "$first_backend" "$first_session" "$POLL" "$STATE" "${windows[@]}" 2>"$errfile"); then
    rc=0
  else
    rc=$?
  fi
  cat "$errfile" >&2 2>/dev/null || true
  case "$rc" in
    0)
      event_path_recover "$first_backend"
      _event_cap_fails=0
      handle_push_transition "$first_backend" "$first_session" "$rec"
      ;;
    2)
      # Event path unusable this cycle (connect/subscribe failure). Count toward
      # the reported-degraded threshold, stay on the poll loop, and once past it
      # keep retrying on the bounded backoff instead of switching off.
      _event_cap_fails=$((_event_cap_fails + 1))
      if [ "$_event_cap_fails" -ge "$EVENT_CAP_FAIL_MAX" ]; then
        detail=$(fm_event_path_clean "$(head -n 1 "$errfile" 2>/dev/null)")
        if [ -n "$detail" ]; then
          event_path_degrade "$first_backend" "connect/subscribe failure: $detail"
        else
          event_path_degrade "$first_backend" "connect/subscribe failure"
        fi
      fi
      sleep "$POLL"
      ;;
    *)
      # 1: a clean full-budget wait with no actionable edge - the reader already
      # blocked ~POLL and proved the path works, so just continue; the next
      # cycle re-scans.
      event_path_recover "$first_backend"
      _event_cap_fails=0
      ;;
  esac
}

# --- Main entry: the runtime below runs only when this file is executed as a
# script. When sourced (unit tests loading the functions above), return here
# before acquiring the singleton lock or entering the blocking loop.
if [ "${BASH_SOURCE[0]}" != "$0" ]; then
  return 0
fi

# Before acquiring the sentry lock or enumerating any runnable check, replace
# or quarantine checks created by older versions. The migration compares bytes
# and reads data only; it never invokes legacy check files through Bash.
"$SCRIPT_DIR/sq-pr-check-migrate.sh" --checks-safe || {
  echo "sentry: PR check migration blocked; refusing to execute state checks" >&2
  exit 1
}

if ! fm_lock_try_acquire "$WATCH_LOCK"; then
  BEAT="$STATE/.last-sentry-beat"
  if [ -n "${SQUAD_LOCK_HELD_PID:-}" ]; then
    if [ -e "$BEAT" ]; then
      beat_age=$(fm_path_age "$BEAT")
      if [ "$beat_age" -ge "$WATCHER_STALE_GRACE" ]; then
        echo "sentry: lock held by live pid $SQUAD_LOCK_HELD_PID but heartbeat is stale for ${beat_age}s (>${WATCHER_STALE_GRACE}s); inspect or stop that sentry before re-arming." >&2
        exit 1
      fi
    elif [ "$(fm_path_age "$WATCH_LOCK")" -ge "$WATCHER_STALE_GRACE" ]; then
      echo "sentry: lock held by live pid $SQUAD_LOCK_HELD_PID but no heartbeat exists; inspect or stop that sentry before re-arming." >&2
      exit 1
    fi
    echo "sentry: already running pid $SQUAD_LOCK_HELD_PID"
  else
    echo "sentry: already running"
  fi
  exit 0
fi
sentry_cleanup() {
  terminal_probe_reset
  fm_active_check_stop || return 1
  fm_check_output_cleanup
  fm_custom_check_snapshot_cleanup
  fm_lock_release "$WATCH_LOCK"
}
trap sentry_cleanup EXIT
trap 'exit 1' HUP INT TERM
terminal_probe_reset
# This sentry's own pid, as recorded in the lock by fm_lock_claim (which writes
# ${BASHPID:-$$} from this same main shell). Read directly, never via a command
# substitution, so it matches the stored holder pid for the self-eviction check.
WATCHER_PID=${BASHPID:-$$}
printf '%s\n' "$SQUAD_BASE" > "$WATCH_LOCK/sq-home" || true
printf '%s\n' "$WATCH_PATH" > "$WATCH_LOCK/sentry-path" || true
SQUAD_WATCH_DELIVERY_PID=$WATCHER_PID
SQUAD_WATCH_DELIVERY_IDENTITY=$(fm_pid_identity "$WATCHER_PID" 2>/dev/null || true)
printf '%s\n' "$SQUAD_WATCH_DELIVERY_IDENTITY" > "$WATCH_LOCK/pid-identity" 2>/dev/null || true

[ -e "$STATE/.last-heartbeat" ] || touch "$STATE/.last-heartbeat"

event_path_restore

# A merged poll may have queued its terminal wake and then lost the process
# between receipt publication and fixed-path removal.
# Finish only identity-bound retirement receipts before any check can run.
if ! fm_pr_poll_retirement_recover_all "$STATE" "$SCRIPT_DIR/sq-pr-poll.sh"; then
  reason="check: rejected unauthenticated PR poll retirement receipts:$SQUAD_PR_POLL_RETIREMENT_REJECTED"
  fm_wake_append check pr-poll-retirement "$reason" || exit 1
  touch "$STATE/.last-check"
  wake "$reason"
fi

while :; do
  # Self-eviction: if the singleton lock no longer names this process, a second
  # sentry has taken over (e.g. a transient duplicate from a racy arm). Stand
  # down so the rightful singleton continues alone. The EXIT trap's release
  # no-ops because the lock pid is not ours, so the survivor's lock is untouched.
  # This makes any duplicate self-resolve within one poll instead of persisting
  # and doubling every wake.
  if [ "$(cat "$WATCH_LOCK/pid" 2>/dev/null || true)" != "$WATCHER_PID" ]; then
    exit 0
  fi

  # Liveness beacon for sq-guard.sh: a fresh mtime here means a sentry is
  # alive. Supervision scripts warn when this goes stale with tasks in flight.
  touch "$STATE/.last-sentry-beat"

  # Parent-owned XO pending-reply reconciliation: resolve correlated
  # parent reports, observe backend busy/idle turn completion, send one recovery
  # repost after grace, and escalate once if the recovery turn is also missed.
  # No conversation scraping; unresolved records are never silently expired.
  fm_pending_reply_tick "$STATE" || true

  # Process-to-event liveness repair. This never discovers a result by polling:
  # each registered source has its own child blocking on that source, and this
  # only republishes results already captured durably and restarts a source
  # whose owner is gone. It is a no-op with nothing registered.
  if [ -d "$STATE/procevent" ]; then
    SQUAD_BASE="$SQUAD_BASE" "$SCRIPT_DIR/sq-procevent.sh" reconcile >/dev/null 2>&1 || true
  fi
  # Then deliver any queued-but-unsurfaced result, including one a runner
  # published while this sentry was between cycles.
  procevent_surface_queued

  # Slow per-task checks (Squad writes these, e.g. a merged-PR poll).
  # Time-based via .last-check mtime so the cadence survives sentry restarts.
  # Evaluated BEFORE the signal scan: wake() exits the cycle, so a check placed
  # after the signal scan would be starved whenever a chatty sibling operator
  # keeps producing signals - the slow poll (e.g. merge detection) would then
  # never run until the unit went quiet. Checks are due only every
  # CHECK_INTERVAL, so most cycles skip this block and fall straight through.
  if [ "$(age_of "$STATE/.last-check")" -ge "$CHECK_INTERVAL" ]; then
    rejected_checks=
    for c in "$STATE"/*.check.sh; do
      [ -e "$c" ] || continue
      is_pr_poll=0
      id=$(basename "$c" .check.sh)
      if fm_pr_poll_snapshot_capture "$STATE" "$id" "$SCRIPT_DIR/sq-pr-poll.sh"; then
        is_pr_poll=1
        provider=$SQUAD_PR_POLL_SNAPSHOT_PROVIDER
        url=$SQUAD_PR_POLL_SNAPSHOT_URL
        host=$SQUAD_PR_POLL_SNAPSHOT_HOST
        path=$SQUAD_PR_POLL_SNAPSHOT_PATH
        number=$SQUAD_PR_POLL_SNAPSHOT_NUMBER
        run_check_capture "$SCRIPT_DIR/sq-pr-poll.sh" --validated \
          "$provider" "$url" "$host" "$path" "$number" || exit 1
        out=$SQUAD_CHECK_RESULT
      elif fm_custom_check_snapshot_prepare "$STATE" "$id"; then
        custom_snapshot=$SQUAD_CUSTOM_CHECK_SNAPSHOT
        run_check_capture "$custom_snapshot" || exit 1
        out=$SQUAD_CHECK_RESULT
        fm_custom_check_snapshot_cleanup
      else
        fm_custom_check_snapshot_cleanup
        rejected_checks="$rejected_checks $c"
        continue
      fi
      if [ -n "$out" ]; then
        reason="check: $c: $out"
        fm_wake_append check "$c" "$reason" || exit 1
        if [ "$is_pr_poll" -eq 1 ] && [ "$out" = merged ]; then
          if fm_pr_poll_retirement_publish "$STATE" "$id" "$SCRIPT_DIR/sq-pr-poll.sh" "$out"; then
            fm_pr_poll_retirement_recover_one "$STATE" "$id" "$SCRIPT_DIR/sq-pr-poll.sh" \
              || triage_log "merged PR poll retirement remains recoverable for $id"
          else
            triage_log "merged PR poll retirement deferred because its canonical snapshot changed for $id"
          fi
        fi
        touch "$STATE/.last-check"
        wake "$reason"
      fi
    done
    if [ -n "$rejected_checks" ]; then
      reason="check: rejected unauthenticated state checks:$rejected_checks"
      fm_wake_append check unauthenticated-state-checks "$reason" || exit 1
      touch "$STATE/.last-check"
      wake "$reason"
    fi
    touch "$STATE/.last-check"
  fi

  # On the first changed signal, linger one grace period and re-scan before
  # classifying: an operator's final status write and the same turn's turn-end
  # hook land seconds apart, and reporting them as separate actionable wakes
  # costs a full Squad turn each. The re-scan also picks up a newer
  # signature for an already-pending file (last wins below), and re-validates
  # the union so a teardown that completes during the grace sleep cannot wake
  # Squad for a task whose record is gone.
  pending=$(scan_signals)
  if [ -n "$pending" ]; then
    sleep "$SIGNAL_GRACE"
    pending=$(drop_orphan_signal_entries "$pending" "$(scan_signals)")
  fi
  if [ -n "$pending" ]; then
    files=""
    while IFS=$(printf '\t') read -r sf sig f; do
      [ -n "$sf" ] || continue
      case " $files " in *" $f "*) ;; *) files="$files $f" ;; esac
    done <<EOF
$pending
EOF
    reason="signal:$files"
    # A provably-busy pane around a context compaction looks identical to a
    # provably-busy pane doing ordinary work, so without this check the
    # compaction-without-status override below would never run (the
    # provably-working clause absorbs it first). Compute it unconditionally
    # whenever the cheap, no-drill-call clauses have not already decided the
    # wake is actionable - cheaper than the provably-working check, so it does
    # not change which clause pays for the bounded drill call.
    compaction_reason=""
    # shellcheck disable=SC2086  # $files is a space-separated status-path list (ids carry no spaces)
    if ! afk_present && ! signal_reason_is_actionable $files; then
      # shellcheck disable=SC2086
      compaction_reason=$(signal_compaction_needs_attention $files) || true
    fi
    # Triage: a signal is ACTIONABLE when any of these holds (cheapest first):
    #   - the away-mode daemon owns triage (afk) and wants every wake;
    #   - any status file carries a commander-relevant verb;
    #   - or it is a no-verb wake (a bare turn-end, a working: note) whose crew is
    #     NOT provably working AND NOT paused - the operator stopped its turn with
    #     no actively-running pipeline and no busy pane, so it may be done (even via
    #     an interactive menu that wrote no done: status), waiting on a decision, or
    #     wedged. Absorbing such a turn-end is exactly the swallowed-finish this
    #     change guards against. A paused operator is expected to idle (declared
    #     external wait), so its turn-end is absorbed like the stale path's
    #     handle_paused_stale.
    #   - or the compaction-without-status override matched (bin/sq-classify-lib.sh):
    #     a young, status-silent task whose busy-state event is "compaction" is
    #     surfaced even though its pane otherwise looks provably busy, bounded to
    #     one wake per distinct compaction (see sq-classify-lib.sh for the full bound).
    # Actionable -> enqueue, advance .seen-* markers, exit. Benign (a no-verb wake
    # whose crew IS provably working, or a paused operator) in always-on mode ->
    # advance the markers so it will not re-fire, log, and keep blocking without
    # enqueuing. The provably-working check is the only costly one (it may run a
    # bounded drill call), so the || ordering evaluates it ONLY for a non-afk,
    # no-commander-verb signal.
    # shellcheck disable=SC2086  # $files is a space-separated status-path list (ids carry no spaces)
    if afk_present || signal_reason_is_actionable $files || { ! signal_operator_provably_working $files && ! signal_operator_is_paused $files; } || [ -n "$compaction_reason" ]; then
      [ -n "$compaction_reason" ] && reason="signal:$files $compaction_reason"
      while IFS=$(printf '\t') read -r sf sig f; do
        [ -n "$sf" ] || continue
        fm_wake_append signal "$(basename "$f")" "$reason" || exit 1
      done <<EOF
$pending
EOF
      # Mark the compaction notified only now that every append above
      # actually succeeded (see sq-classify-lib.sh's
      # operator_compaction_mark_notified for why marking first would be
      # unsafe), mirroring the .seen-*/mark_surfaced advance right below.
      # shellcheck disable=SC2086
      [ -n "$compaction_reason" ] && signal_compaction_mark_notified $files
      while IFS=$(printf '\t') read -r sf sig f; do
        [ -n "$sf" ] || continue
        printf '%s' "$sig" > "$sf"
        mark_surfaced "$f"
      done <<EOF
$pending
EOF
      wake "$reason"
    else
      while IFS=$(printf '\t') read -r sf sig f; do
        [ -n "$sf" ] || continue
        printf '%s' "$sig" > "$sf"
      done <<EOF
$pending
EOF
      triage_log "absorbed benign $reason"
    fi
  fi

  # Layer 1 backbone: pane staleness. Two consecutive identical hashes mean the
  # operator finished, is waiting, or may be wedged, even when claiming busy.
  # Each distinct stale hash is surfaced, absorbed, or timed toward escalation once (.stale-*
  # remembers the hash already classified). Before any of that, re-derive which
  # keys still belong to a live task record: bookkeeping whose task record is gone
  # is dropped, so a released window ends supervision instead of resuming an
  # episode it no longer owns.
  drop_orphan_window_markers
  while IFS= read -r w; do
    key=${w//:/_}
    key=${key//\//_}
    key=${key//./_}
    # A target re-derives its task from live metadata on every poll. With no
    # state/<id>.meta left (a completed teardown, or a task record removed for any
    # other reason) there is no task to supervise here: drop the target's
    # bookkeeping and skip it rather than classify a pane that belongs to nobody.
    if [ -z "$(fm_backend_meta_for_window "$w" "$STATE" 2>/dev/null || true)" ]; then
      drop_window_markers "$w"
      triage_log "dropped unsupervised target (task record gone): $w"
      continue
    fi
    kind=$(window_kind "$w")
    task=$(window_to_task "$w" "$STATE")
    if window_is_terminal_and_agentless "$w" "$task"; then
      drop_window_markers "$w"
      retire_task_watcher_markers "$STATE" "$task"
      continue
    fi
    last=$(last_status_state_line "$STATE/$task.status")
    if ! status_is_paused_or_commander_held "$last" && [ -e "$STATE/.paused-$key" ]; then
      clear_pause_tracking "$w"
    fi
    if [ "$kind" = xo ] && ! status_is_paused "$last"; then
      continue
    fi
    backend=$(window_backend "$w")
    # A backend that can poll-produce a transition record (TUIOS always, and
    # Orca; TUIOS runs this even when its stream is usable) produces its
    # normalized transition record (bin/sq-transition-lib.sh) right here on the
    # ordinary poll instead of through the event-wait splice above. A fresh
    # actionable (blocked) record
    # hands off to the same handle_push_transition consumer herdr's stream
    # uses, which wakes and never returns; "still blocked, already escalated"
    # (rc=1) and "previously escalated, current read ambiguous" (rc=3) both
    # skip the stale/wedge machinery below for this window entirely, so a
    # person-needed pane is never counted as a possible wedge; anything else
    # (rc=2: not currently blocked, or the backend cannot poll-produce at all)
    # falls through to the existing detection unchanged.
    if fm_backend_can_poll_transition "$backend"; then
      poll_record=$(fm_backend_poll_transition "$backend" "$STATE" "${w%%:*}" "$w" 2>/dev/null) && poll_rc=0 || poll_rc=$?
      case "$poll_rc" in
        0) handle_push_transition "$backend" "${w%%:*}" "$poll_record" ;;
        1|3) continue ;;
      esac
    fi
    if [ "$kind" = strike ]; then
      pipeline_step_quiet_check "$w" "$task" "$key"
    fi
    tail40=$(fm_backend_capture "$backend" "$w" 40 "$(window_label "$w")" 2>/dev/null) || continue
    key=$(printf '%s' "$w" | tr ':/.' '___')
    hf="$STATE/.hash-$key"
    cf="$STATE/.count-$key"
    sf="$STATE/.stale-$key"
    ssf="$STATE/.stale-since-$key"
    ewf="$STATE/.wedge-escalations-$key"
    pf="$STATE/.paused-$key"   # flag: this key's stale is using the bounded pause cadence
    prev=$(cat "$hf" 2>/dev/null || true)
    # Busy match: a backend's native semantic state when available (herdr), else
    # the last 6 non-blank lines only (the TUI footer area, where every verified
    # harness renders its busy indicator) so busy-looking strings in displayed
    # content cannot suppress stale detection. Read once per window per poll and
    # reused below so a busy verdict is consistent within one cycle.
    if window_is_busy "$w" "$tail40"; then busy_now=0; else busy_now=1; fi
    if [ "$kind" != xo ]; then
      dirty_worktree_check "$w" "$task" "$key" "$busy_now" "$last"
    fi
    # Age-out suppresses the pause cadence only, never this window's other rules.
    pause_cadence_suppressed=0
    if status_is_paused "$last"; then
      if pause_age_check "$w" "$task" "$key" "$busy_now"; then
        pause_cadence_suppressed=1
      fi
    else
      rm -f "$STATE/.pause-episode-$key"
    fi
    busy_expirable=0
    episode_busy=0
    case "$(cat "$sf" 2>/dev/null || true)" in
      busy:*|busy-afk:*) episode_busy=1 ;;
    esac
    rendered_ok=0
    if [ "$busy_now" -eq 0 ] || [ "$episode_busy" -eq 1 ]; then
      rendered=$(fm_backend_capture_rendered "$backend" "$w" "$(window_label "$w")" 2>/dev/null) && rendered_ok=1
    fi
    # A busy claim expires only on the whole rendered pane (including the
    # footer cost/token gauge), so progress above the bottom 40 lines counts.
    # An unreadable viewport hashes the tail for pause tracking only and never expires.
    if [ "$busy_now" -eq 0 ] && [ "$rendered_ok" -eq 1 ]; then
      h=$(printf '%s' "$rendered" | hash_pane)
      busy_expirable=1
    else
      h=$(printf '%s' "$tail40" | hash_pane)
    fi
    if [ "$episode_busy" -eq 1 ] && [ "$rendered_ok" -eq 0 ]; then
      suspend_busy_episode "$w" "$ssf"
      continue
    fi
    # Busy suppressors are classed so they cannot swallow a later idle turn.
    # On a static busy-to-idle transition compare the same complete viewport
    # before returning to the idle tail hash, preserving immediate surfacing.
    if [ "$busy_now" -ne 0 ] && [ "$episode_busy" -eq 1 ]; then
      if [ "$(printf '%s' "$rendered" | hash_pane)" = "$prev" ]; then
        prev=$h
        printf '%s' "$h" > "$hf"
        echo 1 > "$cf"
      fi
      rm -f "$sf" "$ssf" "$ewf"
    fi
    if [ "$h" = "$prev" ]; then
      n=$(( $(cat "$cf" 2>/dev/null || echo 0) + 1 ))
      echo "$n" > "$cf"
      if [ "$n" -ge 2 ]; then
        if [ "$rendered_ok" -eq 0 ]; then
          rendered=$(fm_backend_capture_rendered "$backend" "$w" "$(window_label "$w")" 2>/dev/null) && rendered_ok=1
        fi
        if [ "$rendered_ok" -eq 1 ]; then
          pane_signature_check "$w" "$task" "$key" "$backend" "$busy_now" "$rendered"
        else
          pane_signature_cannot_evaluate "$w" "$key" "no complete rendered viewport from backend $backend"
        fi
      fi
      if [ "$n" -ge 2 ] && [ "$busy_now" -ne 0 ]; then
        # The pane is idle/stale at hash $h. Triage decides whether this wakes
        # Squad. Detection itself is unchanged from above.
        if [ "$kind" = xo ]; then
          case "$(pause_state_class "$w" "$task")" in
            paused) handle_paused_stale "$w" "$task" "$h" ;;
            *)      clear_pause_tracking "$w" ;;
          esac
        elif afk_present; then
          # Daemon owns triage: one-shot per distinct stale hash, as before.
          if pause_era_evidence_tracking "$key"; then
            pause_era_deferral_note "$w" "$key" plain
          elif [ "$(cat "$sf" 2>/dev/null || true)" != "$h" ]; then
            fm_wake_append stale "$w" "stale: $w" || exit 1
            printf '%s' "$h" > "$sf"
            date +%s > "$ssf"
            wake "stale: $w"
          fi
        elif stale_is_terminal "$w" "$STATE"; then
          # A terminal status line is actionable only while current state does
          # not already prove the task finished. The status log is append-only,
          # so a current done/failed result must outrank its idle pane and stale
          # terminal line just as an active run outranks an old terminal line.
          if [ "$(cat "$sf" 2>/dev/null || true)" != "$h" ] || [ -e "$ssf" ]; then
            if operator_is_finished "$task"; then
              printf '%s' "$h" > "$sf"
              rm -f "$ssf" "$ewf"
              triage_log "absorbed stale (task already finished): $w"
            elif [ "$(cat "$sf" 2>/dev/null || true)" != "$h" ]; then
              if operator_is_provably_working "$task"; then
                printf '%s' "$h" > "$sf"
                date +%s > "$ssf"
                triage_log "absorbed stale (provably working, overriding a stale commander-relevant status): $w"
              else
                fm_wake_append stale "$w" "stale: $w" || exit 1
                printf '%s' "$h" > "$sf"
                rm -f "$ssf"
                mark_surfaced "$STATE/$task.status"
                wake "stale: $w"
              fi
            else
              # This exact hash was already overridden as provably-working (a
              # wedge timer is running for it) - keep treating it that way
              # without re-reading the operator state, and without letting the
              # still-commander-relevant log line re-surface it.
              wedge_timer_check "$w" "$ssf" "stale (overridden terminal status)" "$ewf"
            fi
          fi
          # else: already surfaced as genuinely terminal on a prior poll of
          # this same hash - nothing left to do.
        else
          # Non-terminal stale: an operator gone quiet without a commander-relevant status.
          # Decided once per distinct stale hash (the costly state reads run only
          # on first sight, never every poll) via pause_state_class, which returns:
          #   - working: an actively-running pipeline legitimately sits on a static
          #     pane (e.g. waiting on CI), so absorb and start the wedge timer, which
          #     defers while that run-step holds and escalates a frozen pane with no
          #     active step once STALE_ESCALATE_SECS have elapsed;
          #   - paused: the operator declared an external wait, or a declared pause or
          #     commander hold is paired with a confidently dead agent, so absorb on
          #     the long PAUSE_RESURFACE_SECS cadence instead of wedge-escalating;
          #   - none: no running pipeline, no exact busy verdict, no declared pause.
          #     Surface immediately so Squad inspects the inconclusive state
          #     (it may be done via an interactive menu that wrote no done: status,
          #     waiting on a decision, or wedged) instead of leaving the finish to
          #     wait out the timer.
          if [ "$(cat "$sf" 2>/dev/null || true)" != "$h" ]; then
            task=$(window_to_task "$w" "$STATE")
            case "$(pause_state_class "$w" "$task")" in
              working)
                clear_pause_tracking "$w"
                printf '%s' "$h" > "$sf"
                date +%s > "$ssf"
                triage_log "absorbed non-terminal stale (provably working): $w"
                ;;
              paused)
                handle_paused_stale "$w" "$task" "$h"
                ;;
              *)
                surface_nonterminal_stale "$w" "$h"
                ;;
            esac
          else
            task=$(window_to_task "$w" "$STATE")
            if [ -e "$pf" ] || status_is_paused_or_commander_held "$(last_status_state_line "$STATE/$task.status")"; then
              case "$(pause_state_class "$w" "$task")" in
                paused)  handle_paused_stale "$w" "$task" "$h" ;;
                working) clear_pause_state "$w"
                         printf '%s' "$h" > "$sf"
                         wedge_timer_check "$w" "$ssf" "non-terminal stale (provably working after a declared pause)" "$ewf"
                         triage_log "absorbed non-terminal stale (provably working): $w" ;;
                *)       handle_paused_stale "$w" "$task" "$h" ;;
              esac
            else
              wedge_timer_check "$w" "$ssf" "non-terminal stale" "$ewf"
            fi
          fi
        fi
      else
        # A busy claim is not proof of life on a static pane. The same hash
        # includes the rendered cost/token gauge, so progress in either resets
        # expiry. Declared waits still outrank busy; active runs defer in the timer.
        if [ "$busy_now" -eq 0 ] && status_is_paused_or_commander_held "$last"; then
          handle_paused_stale "$w" "$task" "$h"
        elif [ "$busy_expirable" -eq 1 ] && [ "$n" -ge 2 ] \
             && busy_static_absorb_finished "$w" "$task" "$ssf" "$ewf" "$sf"; then
          :
        elif [ "$busy_expirable" -eq 1 ] && [ "$n" -ge 2 ] && afk_present; then
          # Normal busy tracking is not an actual daemon handoff. This early
          # internal event starts the daemon's one full static window.
          if pause_era_evidence_tracking "$key"; then
            pause_era_deferral_note "$w" "$key" busy
          elif [ "$(cat "$sf" 2>/dev/null || true)" != "busy-afk:$h" ]; then
            if window_run_step_active "$w"; then
              date +%s > "$ssf"
              triage_log "absorbed busy (active run-step, handoff deferred): $w"
            else
              fm_wake_append stale "$w" "stale: $w (busy expired without activity)" || exit 1
              printf 'busy-afk:%s' "$h" > "$sf"
              date +%s > "$ssf"
              wake "stale: $w (busy expired without activity)"
            fi
          fi
        elif [ "$busy_expirable" -eq 1 ] && [ "$n" -ge 2 ]; then
          printf 'busy:%s' "$h" > "$sf"
          wedge_timer_check "$w" "$ssf" "busy (static pane)" "$ewf" "busy expired without activity"
        else
          if [ "$busy_now" -eq 0 ] && [ "$busy_expirable" -eq 0 ] && [ "$n" -eq 2 ]; then
            triage_log "busy claim not evaluated for static expiry (backend $backend has no complete rendered viewport): $w"
          fi
          rm -f "$ssf" "$ewf"
        fi
        if [ -e "$pf" ] && ! status_is_paused_or_commander_held "$last"; then
          clear_pause_tracking "$w"
        fi
      fi
    else
      printf '%s' "$h" > "$hf"
      echo 0 > "$cf"
      rm -f "$ssf" "$ewf"
      # Progress breaks the handed-off episode. Drop its handoff tag and the
      # daemon's episode marker so a return to the same hash starts a fresh
      # full static window instead of resurrecting the first handoff's clock.
      case "$(cat "$sf" 2>/dev/null || true)" in
        busy:*|busy-afk:*) rm -f "$sf" ;;
      esac
      if afk_present; then
        rm -f "$sf" "$STATE/.subsuper-stale-$(printf '%s' "$task" | tr ':/.' '___')"
      fi
      task=$(window_to_task "$w" "$STATE")
      if ! afk_present && status_is_paused_or_commander_held "$(last_status_state_line "$STATE/$task.status")"; then
        if [ "$busy_now" -ne 0 ]; then
          case "$(pause_state_class "$w" "$task")" in
            paused) handle_paused_stale "$w" "$task" "$h" ;;
            none)
              # A live declared pause needs its first recheck even when a long
              # poll keeps changing the pane. Surface that first recheck once,
              # then let the existing pause cadence own later changing polls so
              # the recheck still recurs instead of being absorbed forever.
              if [ -e "$STATE/.paused-resurfaced-$key" ]; then
                handle_paused_stale "$w" "$task" "$h"
              else
                surface_nonterminal_stale "$w" "$h"
              fi
              ;;
            *)      clear_pause_tracking "$w" ;;
          esac
        else
          handle_paused_stale "$w" "$task" "$h"
        fi
      elif [ -e "$pf" ]; then
        clear_pause_tracking "$w"
      fi
    fi
  done < <(recorded_windows)

  # Heartbeat: the sentry runs a cheap unit-scan at a regular cadence no matter
  # what. Time-based via .last-heartbeat mtime; interval doubles per consecutive
  # no-change heartbeat (idle unit) up to HEARTBEAT_MAX, and resets on any
  # surfaced non-heartbeat wake.
  streak=$(cat "$STATE/.heartbeat-streak" 2>/dev/null || echo 0)
  [ "$streak" -gt 12 ] && streak=12
  hb=$(( HEARTBEAT * (1 << streak) ))
  [ "$hb" -gt "$HEARTBEAT_MAX" ] && hb=$HEARTBEAT_MAX
  if [ "$(age_of "$STATE/.last-heartbeat")" -ge "$hb" ]; then
    # Detect attempt-level stalls before the heartbeat refreshes activity.
    # The detector interrupts only conclusive stalls and preserves the
    # workspace; ambiguous evidence remains for technical recovery.
    stall_run_check >/dev/null 2>&1 || true
    # Reconcile abandoned execution attempts first: mark stale tasks for retry
    # before refreshing liveness, so tasks that crashed before this sentry
    # cycle are caught. Missing sidecars remain unclaimed for backwards
    # compatibility.
    "$SCRIPT_DIR/sq-exec-state.sh" recover-all >/dev/null 2>&1 || true
    # Claim retry-queued attempts whose scheduled moment has arrived, so
    # retries actually resume instead of sitting in retry_queued with no
    # supervisor watching them.
    retry_run_claim >/dev/null 2>&1 || true
    # Refresh exec_last_activity for surviving active tasks. This keeps
    # liveness signals current so recover_locked only marks genuinely stale
    # tasks for retry on the next heartbeat cycle.
    for _hb_exec in "$STATE"/*.exec; do
      [ -f "$_hb_exec" ] || continue
      _hb_id=${_hb_exec##*/}; _hb_id=${_hb_id%.exec}
      _hb_state=$("$SCRIPT_DIR/sq-exec-state.sh" get-recorded "$_hb_id" 2>/dev/null) || continue
      case "$_hb_state" in
        claimed|running) "$SCRIPT_DIR/sq-exec-state.sh" heartbeat "$_hb_id" >/dev/null 2>&1 || true ;;
      esac
    done
    # Triage: in always-on mode a heartbeat is benign unless the cheap unit-scan
    # turns up a commander-relevant status the per-wake path missed. Absorb the
    # no-change case (advance the schedule and back off exactly as wake() would,
    # without exiting); the away-mode daemon, when present, owns triage and wants
    # every heartbeat.
    if afk_present; then
      fm_wake_append heartbeat heartbeat heartbeat || exit 1
      touch "$STATE/.last-heartbeat"
      wake "heartbeat"
    elif heartbeat_scan_finds_actionable; then
      # Backstop: a commander-relevant status the per-wake path absorbed by mistake.
      # Enqueue first, then mark every commander-relevant status surfaced so the next
      # heartbeat does not re-fire them (enqueue-before-suppress preserved).
      fm_wake_append heartbeat heartbeat heartbeat || exit 1
      touch "$STATE/.last-heartbeat"
      mark_all_commander_relevant_surfaced
      wake "heartbeat"
    else
      touch "$STATE/.last-heartbeat"
      echo $(( $(cat "$STATE/.heartbeat-streak" 2>/dev/null || echo 0) + 1 )) > "$STATE/.heartbeat-streak"
      triage_log "absorbed heartbeat (no commander-relevant change)"
    fi
  fi

  # Terminal wait: a bounded native-event wait for push-capable bases (herdr,
  # or TUIOS with a verified subscribe verb), else the blind poll sleep. See
  # event_wait_or_sleep.
  event_wait_or_sleep
done
