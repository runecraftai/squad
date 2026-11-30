#!/usr/bin/env bash
# Drive one AXI run/respond call, recovering terminal failed runs without a steer.
# Usage: sq-drill-drive.sh <task-id> run --intent '<accepted task intent>'
#        sq-drill-drive.sh <task-id> respond --intent '<same intent>' <respond flags>
# Run from the task's feature branch. The original call and at most two consecutive
# automatic reruns are allowed per invocation; a gate or successful outcome returns
# immediately and ends that consecutive-failure sequence. No gate is answered here.
# Every retry uses the original intent and the clean head returned by Drill's own
# guarded custody recovery. Cancellation, errors, dirty trees and unreturned custody
# stop with the exact AXI evidence and one blocked event in this base's task status.
# Never retry this helper after it reports blocked without resolving the cause.
# Resume is limited to Drill's unpublished custody recovery (custody_returned,
# user_owned). A terminal run that stopped after the pipeline pushed
# (behind/synchronized) or that still holds pipeline custody reports blocked
# instead of running an automatic `axi sync`. The reported state is the value
# exposed by `axi status` when available; synchronized post-push state may be
# omitted there. Published-branch sync and divergence are a separate risk class
# requiring separate authorization.
# --specialized-review is accepted on the run form; --yes and --skip are forbidden;
# no gate, fix-round limit or approval is bypassed.
#
# Declared external wait: a successful call whose run is still in the drill CI
# monitor (active, no gate parked, waiting only for the pull request to be merged
# or closed) appends ONE `paused [key=drill-ci-wait-<run>]:` declaration to this task's status and then
# holds that wait inside this same invocation instead of returning to the worker.
# The hold re-reads this branch's run every SQUAD_DRILL_WAIT_POLL_SECS (default 60, min 1)
# and prints or appends nothing while the run stays active. It ends on one of three
# conditions:
#   - the run reaches a terminal outcome: a `resolved [key=...]:` line closes the
#     declaration, then exactly one closing line is appended and
#     the call returns. Only outcome passed or checks-passed writes `done:`; every
#     other outcome writes `failed:` carrying its status and outcome as the reason;
#     a passed outcome whose lifecycle is unverified still writes `done:`, marked so;
#   - the run parks at a gate: a `resolved [key=...]:` line closes the declaration,
#     naming the gate step, and the call returns so the worker answers the gate (a
#     appended and the call returns so the worker answers the gate (a parked gate is
#     never held);
#   - the hold window SQUAD_DRILL_WAIT_MAX_SECS (default 600) elapses: the call
#     returns with no new status line. The declaration stays, and the worker's next
#     call re-enters the hold silently. The default is below bin/sq-sentry.sh's
#     PAUSE_MAX_SECS (3600), but that age-out clock is the declaration's status mtime
#     and a silent return does not renew it.
# A wait therefore produces at most one turn edge per hold window instead of one per
# poll - the 2026-11-26 storm, where a delivery already reported done touched the
# turn-end marker every 30-50s for hours. The verb and its absorb semantics are
# owned by bin/sq-classify-lib.sh; the run-state predicates by
# bin/sq-drill-run-lib.sh. A loop that dies mid-hold is reported once by the
# existing declared-pause age-out.
# Orphaned-run releases are owned by `axi sync --recover`, not local state edits:
# Drill must prove the recorded object is missing, durably audit the lost fixes,
# and return custody without moving refs. Missing recovery refs alone never
# authorize dropping an existing divergent head. The CLI's audit is printed.
set -eu
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/sq-drill-run-lib.sh
. "$SCRIPT_DIR/sq-drill-run-lib.sh"
# shellcheck source=bin/sq-classify-lib.sh
. "$SCRIPT_DIR/sq-classify-lib.sh"
# shellcheck source=bin/sq-durable-custody.sh
. "$SCRIPT_DIR/sq-durable-custody.sh"

usage() { awk 'NR==1 {next} /^#/ {sub(/^# ?/, ""); print; next} {exit}' "$0"; }
case "${1:-}" in -h|--help) usage; exit 0 ;; esac
ID=${1:-}; ACTION=${2:-}
case "$ID" in ''|*[!a-zA-Z0-9_-]*) usage >&2; exit 2 ;; esac
durable_custody_check "$ID" status || exit 3
case "$ACTION" in run|respond) ;; *) usage >&2; exit 2 ;; esac
shift 2
INTENT=
RUN_ARGS=()
RESPOND_ARGS=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --*=*) set -- "${1%%=*}" "${1#*=}" "${@:2}"; continue ;; esac
  case "$1" in
    --intent)
      [ "$#" -ge 2 ] && [ -z "$INTENT" ] || { usage >&2; exit 2; }
      INTENT=$2; shift 2 ;;
    --action|--findings|--instructions|--step|--add-finding)
      [ "$ACTION" = respond ] && [ "$#" -ge 2 ] || { usage >&2; exit 2; }
      RESPOND_ARGS+=("$1" "$2"); shift 2 ;;
    --specialized-review)
      [ "$ACTION" = run ] || { usage >&2; exit 2; }
      shift
      case "${1:-}" in
        true)  RUN_ARGS+=("--specialized-review"); shift ;;
        false) shift ;;
        *)     RUN_ARGS+=("--specialized-review") ;;
      esac ;;
    *) usage >&2; exit 2 ;;
  esac
done
[ -n "${INTENT//[[:space:]]/}" ] || { usage >&2; exit 2; }
BASE=${SQUAD_BASE:-${SQUAD_HOME:-$(cd "$SCRIPT_DIR/.." && pwd)}}
STATUS=${SQUAD_STATE_OVERRIDE:-$BASE/state}/$ID.status
[ -d "$(dirname "$STATUS")" ] || { echo 'error: task state directory is missing' >&2; exit 1; }
ATTEMPTS=
EVIDENCE=
SYNC_STATE=unknown

# These scalars are identifiers/enums, not free text or commands to evaluate.
scalar() { fm_drill_strip_quotes "$(fm_drill_field "$1" "$2")"; }
sync_object() { printf '%s\n' "$1" | awk '/^branch_sync:/ {inside=1; next} inside && /^[^ ]/ {exit} inside {print}'; }
block() {
  printf '%s\n' "$EVIDENCE"
  local latest state note
  latest=$(sync_object "$EVIDENCE")
  state=$(scalar "$latest" state)
  [ -z "$state" ] || SYNC_STATE=$state
  note="blocked: $1; drill_state=$SYNC_STATE; runs=${ATTEMPTS:-none}"
  printf '%s\n' "$note"
  status_line_append "$STATUS" "$note" || printf 'error: could not append the blocked event to %s\n' "$STATUS" >&2
  exit 1
}
BRANCH=$(git symbolic-ref --quiet --short HEAD) || block 'not on a feature branch'
DRILL_BIN=$(fm_drill_bin) || block 'drill CLI is not installed'

# Declare a known external wait once, in the vocabulary bin/sq-classify-lib.sh
# owns (SQUAD_CLASSIFY_PAUSED_VERB), then hold it inside this invocation. The drill
# ci step keeps a run active for the whole CI-monitor phase and only reaches a
# terminal outcome when the pull request is merged, closed, or the monitor's own
# window ends. A run parked at a gate belongs to the worker and is never declared,
# held, or reported as a wait.
wait_window_secs() {  # <env-name> <default-secs>
  local v=${!1:-}
  case "$v" in ''|*[!0-9]*) printf '%s\n' "$2" ;; *) printf '%s\n' "$v" ;; esac
}

wait_key() {  # <run>
  printf 'drill-ci-wait-%s' "$1"
}

declare_external_wait() {  # <decl>
  [ "$(last_status_state_line "$STATUS")" = "$1" ] && return 0
  status_line_append "$STATUS" "$1" \
    || printf 'error: could not append the declared wait to %s\n' "$STATUS" >&2
  return 0
}

park_external_wait() {  # <run>
  local step
  step=$(scalar "$SQ_DRILL_RUN_OUT" step)
  status_line_append "$STATUS" "resolved [key=$(wait_key "$1")]: drill CI monitor parked at gate ${step:-unknown} (run $1); answer the gate" \
    || printf 'error: could not append the parked gate to %s\n' "$STATUS" >&2
  return 0
}

# Report a declared wait whose run is no longer active, once, from the captured
# run in SQ_DRILL_RUN_*. Only a wait this helper declared is reported.
close_external_wait() {  # <run> <decl>
  local run=$1 decl=$2 status outcome line
  grep -qxF -- "$decl" "$STATUS" 2>/dev/null || return 0
  status=$(scalar "$SQ_DRILL_RUN_OUT" status)
  outcome=$(scalar "$SQ_DRILL_RUN_OUT" outcome)
  case "$outcome" in
    passed|checks-passed) line="done: drill CI monitor ended: run $run merged or closed" ;;
    *) line="failed: drill CI monitor ended: run $run ${status:-unknown}${outcome:+/$outcome}" ;;
  esac
  if [ "$SQ_DRILL_RUN_SOURCE" = unverified ]; then
    line="$line (run lifecycle unverified)"
  fi
  grep -qxF -- "$line" "$STATUS" 2>/dev/null && return 0
  status_line_append "$STATUS" "resolved [key=$(wait_key "$run")]: drill CI monitor wait ended (${status:-unknown}${outcome:+/$outcome})" \
    || printf 'error: could not close the declared wait in %s\n' "$STATUS" >&2
  status_line_append "$STATUS" "$line" \
    || printf 'error: could not append the ended wait to %s\n' "$STATUS" >&2
  return 0
}

# Hold a declared wait inside this invocation: re-read this branch's run every
# SQUAD_DRILL_WAIT_POLL_SECS, print and append nothing while it stays active, and
# stop on a terminal outcome (one closing line), a parked gate (one resolved line),
# or when SQUAD_DRILL_WAIT_MAX_SECS elapses (no new line).
hold_external_wait() {  # <run> <decl>
  local run=$1 decl=$2 poll deadline
  poll=$(wait_window_secs SQUAD_DRILL_WAIT_POLL_SECS 60)
  [ "$poll" -ge 1 ] || poll=1
  deadline=$((SECONDS + $(wait_window_secs SQUAD_DRILL_WAIT_MAX_SECS 600)))
  while [ "$SECONDS" -lt "$deadline" ]; do
    sleep "$poll"
    fm_drill_current_run "$PWD" 20 20
    case "$SQ_DRILL_RUN_SOURCE" in full|unverified) ;; *) continue ;; esac
    if fm_drill_current_run_parked; then
      park_external_wait "$run"
      return 0
    fi
    if [ "$(fm_drill_current_run_state)" != active ]; then
      close_external_wait "$run" "$decl"
      return 0
    fi
  done
}

record_external_wait() {  # <axi-output>
  local out=$1 run branch decl
  run=$(scalar "$out" id)
  case "$run" in ''|*[!a-zA-Z0-9_-]*) return 0 ;; esac
  branch=$(scalar "$out" branch)
  [ -z "$branch" ] || [ "$branch" = "$BRANCH" ] || return 0
  # A gate belongs to the worker, and its return must probe nothing further: the
  # call's own output is enough to see one, so an ordinary gate costs no extra read.
  SQ_DRILL_RUN_OUT=$out
  SQ_DRILL_RUN_SOURCE=full
  fm_drill_current_run_parked && return 0
  SQ_DRILL_RUN_OUT=
  SQ_DRILL_RUN_SOURCE=none
  # The CI monitor's own phase is not visible in the call's return (it reports the
  # wait, not whether the wait is over), so read this branch's current run through
  # the shared reader, which owns the branch/head binding.
  fm_drill_current_run "$PWD" 20 20
  case "$SQ_DRILL_RUN_SOURCE" in full|unverified) ;; *) return 0 ;; esac
  if fm_drill_current_run_parked; then
    return 0
  fi
  decl="${SQUAD_CLASSIFY_PAUSED_VERB:-$SQUAD_CLASSIFY_PAUSED_VERB_DEFAULT} [key=$(wait_key "$run")]: awaiting external merge or close of the drill CI monitor (run $run)"
  if [ "$(fm_drill_current_run_state)" = active ]; then
    declare_external_wait "$decl"
    hold_external_wait "$run" "$decl"
    return 0
  fi
  close_external_wait "$run" "$decl"
  return 0
}
RERUNS=0
while :; do
  RC=0
  if [ "$ACTION" = run ]; then
    OUTPUT=$("$DRILL_BIN" axi run --intent "$INTENT" ${RUN_ARGS[@]+"${RUN_ARGS[@]}"} 2>&1) || RC=$?
  else
    OUTPUT=$("$DRILL_BIN" axi respond ${RESPOND_ARGS[@]+"${RESPOND_ARGS[@]}"} 2>&1) || RC=$?
  fi
  printf '%s\n' "$OUTPUT"
  EVIDENCE=$OUTPUT
  # A normal gate/CI-ready return belongs to the worker, never to this loop.
  if [ "$RC" -eq 0 ]; then
    record_external_wait "$OUTPUT"
    exit 0
  fi
  RUN=$(scalar "$OUTPUT" id)
  case "$RUN" in ''|*[!a-zA-Z0-9_-]*) block 'AXI call failed without a run identity' ;; esac
  ATTEMPTS="${ATTEMPTS:+$ATTEMPTS,}$RUN"
  [ "$(scalar "$OUTPUT" outcome)" = failed ] || block 'AXI call did not return a terminal failed outcome'

  EVIDENCE=$("$DRILL_BIN" axi status --run "$RUN" 2>&1) || block 'cannot inspect the failed run'
  SYNC=$(sync_object "$EVIDENCE")
  SYNC_STATE=$(scalar "$SYNC" state)
  [ "$(scalar "$EVIDENCE" status)" = failed ] || block 'run is no longer failed'
  [ "$(scalar "$EVIDENCE" branch)" = "$BRANCH" ] || block 'run branch does not match this task'
  [ "$RERUNS" -lt 2 ] || block 'automatic rerun budget exhausted (2)'
  if [ "$(scalar "$SYNC" code)" = recover_custody ]; then
    EVIDENCE=$("$DRILL_BIN" axi sync --recover 2>&1) || block 'guarded custody recovery refused'
    SYNC=$(sync_object "$EVIDENCE")
    SYNC_STATE=$(scalar "$SYNC" state)
    LOSS_NOTE=$(scalar "$SYNC" custody_return_note)
    [ -z "$LOSS_NOTE" ] || printf 'recovery audit: %s\n' "$LOSS_NOTE"
  fi
  # Accepted scope limit, not a missing recovery step: only unpublished custody
  # is resumed. Post-push terminal failures (behind/synchronized) and held
  # pipeline custody block here because syncing or re-running an already
  # published branch is a separate risk class requiring separate authorization.
  # The state exposed by `axi status` may be absent for synchronized branches.
  case "$SYNC_STATE" in
    custody_returned|user_owned) ;;
    *) block 'automatic resume covers unpublished custody recovery only; post-push sync, divergence and held custody stay manual' ;;
  esac
  CURRENT_BRANCH=$(git symbolic-ref --quiet --short HEAD) || block 'branch detached during recovery'
  [ "$CURRENT_BRANCH" = "$BRANCH" ] || block 'branch changed during recovery'
  HEAD=$(git rev-parse HEAD) || block 'cannot inspect the recovered head'
  [ "$(scalar "$SYNC" head)" = "$HEAD" ] || block 'recovery does not match the local head'
  DIRTY=$(git status --porcelain) || block 'cannot inspect branch cleanliness'
  [ -z "$DIRTY" ] || block 'recovered branch is dirty'
  RERUNS=$((RERUNS + 1))
  printf 'recovery: starting automatic rerun %s/2 on %s after %s\n' "$RERUNS" "$HEAD" "$RUN"
  ACTION=run
done
