#!/usr/bin/env bash
# Behavior tests for the synchronous AXI recovery adapter (protocol stubs, real Git).
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/sq-classify-lib.sh
. "$ROOT/bin/sq-classify-lib.sh"
TMP=$(fm_test_tmproot sq-drill-drive)
mkdir -p "$TMP/bin" "$TMP/base/state" "$TMP/repo"
export SQUAD_BASE="$TMP/base" RECOVERY_TEST="$TMP"
export PATH="$TMP/bin:$PATH"
export SQUAD_DRILL_WAIT_POLL_SECS=0 SQUAD_DRILL_WAIT_MAX_SECS=0
git -C "$TMP/repo" init -q -b main
git -C "$TMP/repo" -c user.name=Test -c user.email=test@example.org commit -qm seed --allow-empty
git -C "$TMP/repo" checkout -qb feature
export RECOVERY_HEAD
authoritative_head() { git -C "$TMP/repo" rev-parse HEAD; }
RECOVERY_HEAD=$(authoritative_head)
cat > "$TMP/bin/drill" <<'SH'
#!/usr/bin/env bash
set -eu
printf '%s %s\n' "${0##*/}" "$*" >> "$RECOVERY_TEST/calls"
if [ "$MODE" = missing ]; then
  printf 'drill: executable not found\n' >&2
  exit 127
fi
# `drill runs --limit N`: the branch listing fm_drill_current_run verifies a
# terminal snapshot against, so a finished run still resolves to a full capture.
if [ "${1:-}" = runs ]; then
  st=running
  [ -e "$RECOVERY_TEST/ended-ok" ] && st=completed
  [ -e "$RECOVERY_TEST/ended-bad" ] && st=failed
  [ -e "$RECOVERY_TEST/ended-completed-failed" ] && st=completed
  [ -e "$RECOVERY_TEST/ended-completed-empty" ] && st=completed
  [ -e "$RECOVERY_TEST/ended-completed-skipped" ] && st=completed
  sha=$RECOVERY_HEAD
  if [ -e "$RECOVERY_TEST/ended-unverified" ]; then st=completed sha=deadbeef; fi
  if [ -e "$RECOVERY_TEST/ended-unverified-passed" ]; then st=completed sha=deadbeef; fi
  printf '%s feature %s\n' "$st" "$sha"
  exit 0
fi
case "$2" in
  run|respond)
    for arg in "$@"; do
      case "$arg" in
        --*) case "$2:$arg" in
               run:--intent|run:--yes|run:--skip|run:--specialized-review) ;;
               respond:--action|respond:--findings|respond:--instructions|respond:--step|respond:--add-finding) ;;
               *) printf 'drill: unknown flag for %s: %s\n' "$2" "$arg" >&2; exit 2 ;;
             esac ;;
      esac
    done
    count=$(wc -l < "$RECOVERY_TEST/count" | tr -d ' ')
    count=$((count + 1))
    echo x >> "$RECOVERY_TEST/count"
    if [ "$MODE" = gate ] || [ "$MODE" = wait ] || { { [ "$MODE" = retry-gate ] || [ "$MODE" = orphan ]; } && [ "$count" -eq 2 ]; }; then
      if [ "$MODE" = wait ]; then
        printf 'run:\n  id: run-1\n  status: running\n  branch: feature\n'
      else
        printf 'run:\n  id: run-%s\n  status: running\ngate:\n  step: review\n  action: ask-user\n' "$count"
      fi
      exit 0
    fi
    printf 'run:\n  id: run-%s\n  status: failed\n  branch: feature\noutcome: %s\n' "$count" "${OUTCOME:-failed}"
    exit 1 ;;
  status)
    if [ -z "${4:-}" ]; then
      # Bare `axi status`: this branch's current run, the drive's wait read. Each
      # read counts as one poll; ENDS_AT_POLL / GATE_AT_POLL trigger the end or a
      # parked gate from inside a held wait.
      polls=$(cat "$RECOVERY_TEST/polls" 2>/dev/null || echo 0)
      polls=$((polls + 1))
      printf '%s\n' "$polls" > "$RECOVERY_TEST/polls"
      if [ -n "${ENDS_AT_POLL:-}" ] && [ "$polls" -ge "$ENDS_AT_POLL" ]; then : > "$RECOVERY_TEST/ended-ok"; fi
      st=running
      oc=passed
      [ -e "$RECOVERY_TEST/ended-ok" ] && st=completed
      [ -e "$RECOVERY_TEST/ended-bad" ] && st=failed oc=failed
      [ -e "$RECOVERY_TEST/ended-completed-failed" ] && st=completed oc=failed
      [ -e "$RECOVERY_TEST/ended-completed-empty" ] && st=completed oc=
      [ -e "$RECOVERY_TEST/ended-completed-skipped" ] && st=completed oc=skipped
      [ -e "$RECOVERY_TEST/ended-unverified" ] && st=completed oc=failed
      [ -e "$RECOVERY_TEST/ended-unverified-passed" ] && st=completed oc=passed
      printf 'run:\n  id: run-1\n  status: %s\n  branch: feature\n  head: %s\n' "$st" "$RECOVERY_HEAD"
      [ "$st" = running ] || [ -z "$oc" ] || printf 'outcome: %s\n' "$oc"
      if [ -n "${GATE_AT_POLL:-}" ] && [ "$polls" -ge "$GATE_AT_POLL" ]; then
        printf 'gate:\n  step: review\n  action: ask-user\n'
      fi
      exit 0
    fi
    printf 'run:\n  id: %s\n  status: failed\n  branch: %s\n' "$4" "${RUN_BRANCH:-feature}"
    printf 'branch_sync:\n  state: %s\n  local:\n    head: %s\n' "${CUSTODY:-user_owned}" "$RECOVERY_HEAD"
    if [ "${CUSTODY:-}" = pipeline_owned ]; then
      printf '  next_action:\n    code: %s\n' "${NEXT:-recover_custody}"
    fi ;;
  sync)
    if [ "$MODE" = refuse ]; then
      printf 'branch_sync:\n  state: diverged\n  safety: blocked_diverged\n'
      exit 1
    fi
    printf 'branch_sync:\n  state: custody_returned\n  local:\n    head: %s\n' "$RECOVERY_HEAD"
    if [ "$MODE" = orphan ]; then
      printf '  pipeline:\n    custody_return_note: "orphaned run run-1: missing pipeline head %s; custody released to local head %s; pipeline unpublished fixes are lost with the missing object"\n' "$MISSING_HEAD" "$RECOVERY_HEAD"
    fi ;;
  *) exit 2 ;;
esac
SH
chmod +x "$TMP/bin/drill"
cd "$TMP/repo"
reset_case() {
  : > "$TMP/count"; : > "$TMP/calls"
  rm -f "$SQUAD_BASE/state/probe.status" "$TMP/polls" "$TMP"/ended-*
  unset OUTCOME CUSTODY NEXT RUN_BRANCH ENDS_AT_POLL GATE_AT_POLL
  export MODE=$1
}
drive() {
  RC=0
  "$ROOT/bin/sq-drill-drive.sh" probe "$@" > "$TMP/output" 2>&1 || RC=$?
}
effective_paused() {
  status_is_paused "$(last_status_state_line "$SQUAD_BASE/state/probe.status")"
}
open_pause_episode() {
  status_pause_episode "$SQUAD_BASE/state/probe.status"
}
without_drill() {
  local d out=''
  local IFS=:
  for d in $PATH; do
    [ -n "$d" ] || continue
    [ -x "$d/drill" ] && continue
    out="${out:+$out:}$d"
  done
  printf '%s' "$out"
}
reset_case persistent
drive run --intent 'preserve the entire accepted intent'
expect_code 1 "$RC" 'persistent failures must block'
expect_code 3 "$(wc -l < "$TMP/count" | tr -d ' ')" 'initial attempt plus two reruns'
assert_grep 'runs=run-1,run-2,run-3' "$SQUAD_BASE/state/probe.status" 'attempt ids survive exhaustion'
assert_grep 'axi run --intent preserve the entire accepted intent' "$TMP/calls" 'original intent is passed'
pass 'bounded reruns retain intent and report attempted ids'

reset_case retry-gate
export CUSTODY=pipeline_owned
drive respond --intent 'same accepted intent' --action fix --findings r1
expect_code 0 "$RC" 'rerun gate must return to the worker'
expect_code 2 "$(wc -l < "$TMP/count" | tr -d ' ')" 'legitimate recovery starts one new run'
assert_grep 'axi sync --recover' "$TMP/calls" 'guarded recovery is used'
assert_grep 'axi respond --action fix --findings r1' "$TMP/calls" 'only the explicit gate response is sent'
assert_grep 'axi run --intent same accepted intent' "$TMP/calls" 'the automatic rerun uses the run form without respond flags'
assert_grep 'action: ask-user' "$TMP/output" 'ask-user gate remains visible'
[ ! -e "$SQUAD_BASE/state/probe.status" ] || fail 'normal gate emitted a blocker'
pass 'failed respond recovers and reruns, then stops at the next gate'

reset_case gate
drive run --intent intent
expect_code 0 "$RC" 'ordinary gates remain normal returns'
expect_code 1 "$(wc -l < "$TMP/calls" | tr -d ' ')" 'no status, recovery or response at a gate'
pass 'no gate is automatically answered'

reset_case refuse
export CUSTODY=pipeline_owned
drive run --intent intent
expect_code 1 "$RC" 'refused recovery blocks'
expect_code 1 "$(wc -l < "$TMP/count" | tr -d ' ')" 'no submission after refused recovery'
assert_grep 'blocked_diverged' "$TMP/output" 'exact refusal evidence is retained'
assert_grep 'drill_state=diverged' "$SQUAD_BASE/state/probe.status" 'event names the actual refused state'
pass 'unreturned custody reports the actual refusal without a new run'

reset_case orphan
export CUSTODY=pipeline_owned MISSING_HEAD=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
if git cat-file -e "$MISSING_HEAD" 2>/dev/null; then fail 'orphan fixture object exists'; fi
BEFORE_HEAD=$(authoritative_head)
drive run --intent intent
expect_code 0 "$RC" 'orphan release proceeds to the next gate'
expect_code 2 "$(wc -l < "$TMP/count" | tr -d ' ')" 'orphan release starts exactly one rerun'
assert_grep 'axi sync --recover' "$TMP/calls" 'only the supported release path is used'
assert_grep "recovery audit: orphaned run run-1: missing pipeline head $MISSING_HEAD; custody released to local head $RECOVERY_HEAD; pipeline unpublished fixes are lost with the missing object" "$TMP/output" 'release audit stays visible'
[ "$(authoritative_head)" = "$BEFORE_HEAD" ] || fail 'orphan release moved the branch'
[ ! -e "$SQUAD_BASE/state/probe.status" ] || fail 'orphan release emitted a blocker'
pass 'orphan custody returned by Drill proceeds without hiding the loss audit'

reset_case active
export CUSTODY=pipeline_owned NEXT=continue_active_run
drive run --intent intent
expect_code 1 "$RC" 'active custody blocks'
expect_code 1 "$(wc -l < "$TMP/count" | tr -d ' ')" 'active run never restarts'
assert_grep 'drill_state=pipeline_owned' "$SQUAD_BASE/state/probe.status" 'exact custody state is actionable'
assert_grep 'post-push sync, divergence and held custody stay manual' "$SQUAD_BASE/state/probe.status" 'blocked reason names the accepted auto-resume limit'
pass 'active custody never triggers recovery'

reset_case postpush
export CUSTODY=behind
drive run --intent intent
expect_code 1 "$RC" 'post-push terminal failure blocks instead of syncing'
expect_code 1 "$(wc -l < "$TMP/count" | tr -d ' ')" 'published head is never resubmitted'
assert_grep 'drill_state=behind' "$SQUAD_BASE/state/probe.status" 'published state is reported exactly'
pass 'post-push failures report the accepted scope limit with their real state'

reset_case dirty
printf 'uncommitted\n' > dirty.txt
drive run --intent intent
expect_code 1 "$RC" 'dirty branch blocks'
expect_code 1 "$(wc -l < "$TMP/count" | tr -d ' ')" 'dirty branch never restarts'
rm dirty.txt
pass 'dirty recovered branch is not resubmitted'

reset_case wrong
export RUN_BRANCH=another-task
drive run --intent intent
expect_code 1 "$RC" 'wrong run identity blocks'
expect_code 1 "$(wc -l < "$TMP/count" | tr -d ' ')" 'other branches never restart'
pass 'run attribution is checked before recovery'

reset_case cancel
export OUTCOME=cancelled
drive run --intent intent
expect_code 1 "$RC" 'cancellation is not automatically undone'
expect_code 1 "$(wc -l < "$TMP/calls" | tr -d ' ')" 'no recovery for cancelled outcome'
pass 'cancellation and AXI errors stop instead of retrying'

reset_case forbidden
drive run --intent intent --yes
expect_code 2 "$RC" 'auto approval is rejected'
drive run --intent intent --skip review
expect_code 2 "$RC" 'skipping validation steps is rejected'
[ ! -s "$TMP/calls" ] || fail 'forbidden flags reached Drill'
pass 'no automatic approval or skipped steps'

reset_case persistent
printf 'working: prior' > "$SQUAD_BASE/state/probe.status"
drive run --intent intent
expect_code 1 "$RC" 'persistent failure blocks'
[ "$(sed -n '1p' "$SQUAD_BASE/state/probe.status")" = 'working: prior' ] || fail 'unterminated prior record was not separated'
printf '%s' "$(status_open_decisions "$SQUAD_BASE/state/probe.status")" | grep -q $'\tblocked\t' || fail 'blocked transition did not open a durable decision'
pass 'blocked event is its own record after an unterminated status stream'

reset_case retry-gate
export CUSTODY=pipeline_owned
drive respond --intent 'same accepted intent' --action=fix --findings=r1
expect_code 0 "$RC" 'equals-form respond flags are accepted'
expect_code 2 "$(wc -l < "$TMP/count" | tr -d ' ')" 'equals-form recovery still reruns once'
assert_grep 'axi respond --action fix --findings r1' "$TMP/calls" 'equals-form flags reach Drill'
pass 'equals-form respond flags are normalized, not rejected'

reset_case missing
RC=0
"$ROOT/bin/sq-drill-drive.sh" probe run --intent intent > "$TMP/missing.out" 2> "$TMP/missing.err" || RC=$?
expect_code 1 "$RC" 'missing CLI blocks without a run identity'
assert_grep 'drill: executable not found' "$TMP/missing.out" 'stderr failure evidence is captured into the helper output'
pass 'CLI failure keeps its stderr evidence on the helper output stream'

reset_case gate
mkdir -p "$TMP/legacy"
cp "$TMP/bin/drill" "$TMP/legacy/no-mistakes"
OLD_PATH=$PATH
PATH="$TMP/legacy:$(without_drill)"
drive run --intent intent
PATH=$OLD_PATH
expect_code 0 "$RC" 'legacy binary name is resolved'
assert_grep 'no-mistakes axi run --intent intent' "$TMP/calls" 'fallback binary receives the call'
pass 'drill binary is resolved through the shared legacy fallback'

reset_case gate
drive run --intent intent --specialized-review
expect_code 0 "$RC" 'specialized-review run flag is accepted'
assert_grep 'axi run --intent intent --specialized-review' "$TMP/calls" 'observe-only flag reaches Drill'
pass 'run-only specialized-review opt-in is forwarded'

reset_case gate
drive run --intent intent --specialized-review=true
expect_code 0 "$RC" 'explicit true form is accepted'
assert_grep 'axi run --intent intent --specialized-review' "$TMP/calls" 'explicit true opt-in reaches Drill'
pass 'explicit true specialized-review is forwarded'

reset_case gate
drive run --intent intent --specialized-review=false
expect_code 0 "$RC" 'explicit false form is accepted'
if grep -q 'specialized-review' "$TMP/calls"; then fail 'false opt-in forwarded the flag'; fi
pass 'explicit false specialized-review is not forwarded'

reset_case retry-gate
export CUSTODY=pipeline_owned
drive run --intent intent --specialized-review
expect_code 0 "$RC" 'specialized-review survives a recovery rerun'
expect_code 2 "$(wc -l < "$TMP/count" | tr -d ' ')" 'one automatic rerun was submitted'
assert_grep 'axi run --intent intent --specialized-review' "$TMP/calls" 'rerun keeps the observe-only opt-in'
pass 'specialized-review opt-in is retained across recovery reruns'

reset_case gate
drive respond --intent intent --specialized-review
expect_code 2 "$RC" 'specialized-review is refused on respond'
[ ! -s "$TMP/calls" ] || fail 'run-only flag reached Drill on respond'
pass 'specialized-review is run-only'

# --- a long external wait is declared once, not re-reported per poll -----------
# The measured storm (2026-11-26): a delivery already reported done sat in the drill
# CI monitor, this helper returned at the CI-ready point on every poll, and each
# return's turn edge woke Squad - one wake every 30-50s for hours. The wait is a
# KNOWN external dependency, so the helper declares it once in Squad's existing
# external-wait vocabulary and appends nothing on later polls of the same wait.
reset_case wait
rm -f "$TMP/ended-ok" "$TMP/ended-bad"
drive run --intent intent
expect_code 0 "$RC" 'a CI-monitor wait is still a normal return'
expect_code 1 "$(grep -c '^paused \[key=drill-ci-wait-run-1\]: awaiting external merge or close of the drill CI monitor (run run-1)$' "$SQUAD_BASE/state/probe.status")" \
  'the external wait is declared exactly once'
[ -n "$(open_pause_episode)" ] || fail 'the declared wait is an open pause in the status fold'
effective_paused || fail 'the declared wait is the effective worker state'
drive run --intent intent
drive run --intent intent
expect_code 1 "$(grep -c '^paused \[key=' "$SQUAD_BASE/state/probe.status")" \
  'repeated polls of one wait declare it no further'
expect_code 1 "$(wc -l < "$SQUAD_BASE/state/probe.status" | tr -d ' ')" \
  'no per-poll status line is appended'
pass 'a long external wait is declared once and never re-declared per poll'

# --- the declared wait is reported once when it ends ---------------------------
: > "$TMP/ended-ok"
drive run --intent intent
assert_grep 'done: drill CI monitor ended: run run-1 merged or closed' "$SQUAD_BASE/state/probe.status" \
  'the merge that ended the wait is reported'
drive run --intent intent
expect_code 1 "$(grep -c 'drill CI monitor ended' "$SQUAD_BASE/state/probe.status")" \
  'the end of the wait is reported exactly once'
pass 'a declared wait reports its end exactly once'

# --- a wait that ends badly is reported once, with its reason -------------------
reset_case wait
rm -f "$TMP/ended-ok" "$TMP/ended-bad"
drive run --intent intent
: > "$TMP/ended-bad"
drive run --intent intent
assert_grep 'failed: drill CI monitor ended: run run-1 failed/failed' "$SQUAD_BASE/state/probe.status" \
  'a failed wait is reported with its reason'
drive run --intent intent
expect_code 1 "$(grep -c 'drill CI monitor ended' "$SQUAD_BASE/state/probe.status")" \
  'a failed wait is reported exactly once'
pass 'a failed wait is reported once with its reason'

# --- a completed run whose outcome failed is not reported as a delivery ----------
reset_case wait
rm -f "$TMP/ended-ok" "$TMP/ended-bad" "$TMP/ended-completed-failed"
drive run --intent intent
: > "$TMP/ended-completed-failed"
drive run --intent intent
assert_grep 'failed: drill CI monitor ended: run run-1 completed/failed' "$SQUAD_BASE/state/probe.status" \
  'a completed run with a failed outcome is reported as a failure'
expect_code 0 "$(grep -c '^done: drill CI monitor ended' "$SQUAD_BASE/state/probe.status")" \
  'a failed completed run is never reported as done'
pass 'a completed run with a failed outcome is reported with its reason'

# --- a completed run with no reported outcome is never reported as delivered ----
reset_case wait
rm -f "$TMP/ended-ok" "$TMP/ended-bad" "$TMP/ended-completed-failed" "$TMP/ended-completed-empty"
drive run --intent intent
: > "$TMP/ended-completed-empty"
drive run --intent intent
assert_grep 'failed: drill CI monitor ended: run run-1 completed' "$SQUAD_BASE/state/probe.status" \
  'a completed run with no outcome is reported as a failure with its status'
expect_code 0 "$(grep -c '^done: drill CI monitor ended' "$SQUAD_BASE/state/probe.status")" \
  'a completed run with no outcome is never reported as done'
pass 'a completed run without a passed outcome is reported as a failure'

# --- an unrecognised terminal outcome is reported as a failure, never silence ----
reset_case wait
rm -f "$TMP/ended-ok" "$TMP/ended-bad" "$TMP/ended-completed-failed" "$TMP/ended-completed-empty" "$TMP/ended-completed-skipped"
drive run --intent intent
: > "$TMP/ended-completed-skipped"
drive run --intent intent
assert_grep 'failed: drill CI monitor ended: run run-1 completed/skipped' "$SQUAD_BASE/state/probe.status" \
  'an unrecognised terminal outcome is reported with its reason'
expect_code 0 "$(grep -c '^done: drill CI monitor ended' "$SQUAD_BASE/state/probe.status")" \
  'an unrecognised terminal outcome is never reported as done'
pass 'an unrecognised terminal outcome is reported as a failure with its reason'

# --- a terminal run whose lifecycle cannot be verified is reported, not silent ---
reset_case wait
rm -f "$TMP/ended-ok" "$TMP/ended-bad"
drive run --intent intent
: > "$TMP/ended-unverified"
drive run --intent intent
assert_grep 'failed: drill CI monitor ended: run run-1 completed/failed (run lifecycle unverified)' \
  "$SQUAD_BASE/state/probe.status" 'an unverified terminal lifecycle is reported with its reason'
expect_code 1 "$(grep -c 'drill CI monitor ended' "$SQUAD_BASE/state/probe.status")" \
  'an unverified terminal lifecycle is reported exactly once'
pass 'an unverified terminal lifecycle is reported as a failure once'

# --- a passed outcome whose lifecycle is unverified is a delivery, with its note ---
reset_case wait
rm -f "$TMP/ended-ok" "$TMP/ended-bad"
drive run --intent intent
: > "$TMP/ended-unverified-passed"
drive run --intent intent
assert_grep 'done: drill CI monitor ended: run run-1 merged or closed (run lifecycle unverified)' \
  "$SQUAD_BASE/state/probe.status" 'a passed outcome with an unverified lifecycle is reported as done with its note'
expect_code 1 "$(grep -c '^done: ' "$SQUAD_BASE/state/probe.status")" \
  'the unverified passed outcome writes exactly one done line'
expect_code 0 "$(grep -c '^failed: ' "$SQUAD_BASE/state/probe.status")" \
  'the unverified passed outcome is never reported as a failure'
effective_paused && fail 'the unverified passed wait is still an open pause'
pass 'a passed outcome with an unverified lifecycle writes done once with its note'

# --- the hold keeps one declared wait inside one invocation ---------------------
# Hold window elapses over several internal polls: one declaration, one return,
# and no line appended by the polls themselves.
reset_case wait
rm -f "$TMP/ended-ok" "$TMP/ended-bad"
export SQUAD_DRILL_WAIT_MAX_SECS=1
drive run --intent intent
export SQUAD_DRILL_WAIT_MAX_SECS=0
expect_code 0 "$RC" 'an elapsed hold window is a normal return'
expect_code 1 "$(grep -c 'axi run' "$TMP/calls")" 'the held wait makes one drill run call'
expect_code 1 "$(wc -l < "$SQUAD_BASE/state/probe.status" | tr -d ' ')" 'the held wait appends only its declaration'
assert_grep 'paused [key=drill-ci-wait-run-1]: awaiting external merge or close of the drill CI monitor (run run-1)' \
  "$SQUAD_BASE/state/probe.status" 'the held wait is declared'
[ "$(cat "$TMP/polls")" -gt 1 ] || fail 'the hold polls the run several times inside one invocation'
[ "$(cat "$TMP/polls")" -le 3 ] || fail 'a zero poll interval spins the status reads instead of pausing'
pass 'a held wait polls several times, declares once, and returns once when its window elapses'

# A merge that lands during the hold ends it: exactly one closing line.
reset_case wait
rm -f "$TMP/ended-ok" "$TMP/ended-bad"
export ENDS_AT_POLL=3 SQUAD_DRILL_WAIT_MAX_SECS=30
drive run --intent intent
expect_code 0 "$RC" 'a merged wait returns normally'
expect_code 1 "$(grep -c 'axi run' "$TMP/calls")" 'the merge ends the hold without a second run call'
expect_code 3 "$(wc -l < "$SQUAD_BASE/state/probe.status" | tr -d ' ')" 'one declaration, one resolved line and one closing line only'
assert_grep 'done: drill CI monitor ended: run run-1 merged or closed' "$SQUAD_BASE/state/probe.status" \
  'the merge that lands during the hold is reported'
expect_code 1 "$(grep -c '^done: ' "$SQUAD_BASE/state/probe.status")" 'the merge is reported as exactly one done line'
effective_paused && fail 'the merged wait is still an open pause in the status fold'
[ -z "$(open_pause_episode)" ] || fail 'the merged wait left a pause episode open'
export SQUAD_DRILL_WAIT_MAX_SECS=0
pass 'a merge during the hold closes the declared wait and appends exactly one done line'

# A gate parked during the hold ends it: exactly one resolved line, the gate is not held.
reset_case wait
rm -f "$TMP/ended-ok" "$TMP/ended-bad"
export GATE_AT_POLL=3 SQUAD_DRILL_WAIT_MAX_SECS=30
drive run --intent intent
expect_code 0 "$RC" 'a gate that parks during the hold returns to the worker'
expect_code 2 "$(wc -l < "$SQUAD_BASE/state/probe.status" | tr -d ' ')" 'one declaration and one resolved line only'
assert_grep 'resolved [key=drill-ci-wait-run-1]: drill CI monitor parked at gate review (run run-1); answer the gate' \
  "$SQUAD_BASE/state/probe.status" 'the parked gate is named once'
expect_code 0 "$(grep -c '^done: ' "$SQUAD_BASE/state/probe.status")" 'a parked gate is never reported as done'
effective_paused && fail 'a parked gate left the declared wait as the effective pause'
[ -z "$(open_pause_episode)" ] || fail 'a parked gate left a pause episode open'
unset GATE_AT_POLL
drive run --intent intent
expect_code 0 "$RC" 'the worker re-entering after the gate is answered returns normally'
expect_code 2 "$(grep -c '^paused \[key=' "$SQUAD_BASE/state/probe.status")" \
  'a wait that resumes after its gate is declared again'
[ -n "$(open_pause_episode)" ] || fail 'the resumed wait is not an open pause in the status fold'
export SQUAD_DRILL_WAIT_MAX_SECS=0
pass 'a gate during the hold closes the declared wait, and a resumed wait is declared again'
