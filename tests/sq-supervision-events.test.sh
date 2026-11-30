#!/usr/bin/env bash
# tests/sq-supervision-events.test.sh - unit tests for the sentry's native
# event-wait splice (event_wait_or_sleep in bin/sq-sentry.sh and
# handle_push_transition in bin/sq-push-transition-lib.sh). The sentry's source
# guard lets this file source it to load
# the functions WITHOUT acquiring the singleton lock or entering the blocking
# loop; wake/sleep and the backend dispatchers are overridden so the exemptions,
# capability memo, and the degraded-not-silenced failure contract are asserted
# deterministically with no real herdr, sentry process, or blocking sleeps.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP=$(fm_test_tmproot sq-supervision-events)
STATE_DIR="$TMP/state"
mkdir -p "$STATE_DIR"

# Source the sentry with an isolated state/home. The guard returns before the
# lock/loop, so only the functions load.
export SQUAD_STATE_OVERRIDE="$STATE_DIR"
export SQUAD_ROOT_OVERRIDE="$ROOT"
# Production modules are independently linted canonical roots. Keep this test's
# ShellCheck context local while preserving its unchanged runtime source path.
# shellcheck source=/dev/null
. "$ROOT/bin/sq-sentry.sh"

# Overrides: capture wake reasons and neutralize real sleeps (POLL is 15s).
WAKE_LOG="$TMP/wakes"
SLEEP_LOG="$TMP/sleeps"
wake() { printf '%s\n' "$1" >> "$WAKE_LOG"; return 0; }
sleep() { printf 'SLEEP\n' >> "$SLEEP_LOG"; }

reset_state() {
  rm -f "$STATE_DIR"/*.meta "$STATE_DIR"/*.status "$STATE_DIR"/.stand-to-queue \
    "$STATE_DIR"/.stand-to-queue.seq "$STATE_DIR"/.sentry-triage.log \
    "$STATE_DIR"/.herdr-escalated-* "$STATE_DIR"/.tuios-escalated-* "$STATE_DIR"/.tuios-prompt-* \
    "$STATE_DIR"/.event-path-* "$STATE_DIR"/.last-sentry-beat "$STATE_DIR"/.guard-sentry-stale-banner \
    "$TMP"/panes "$TMP"/wtcalls "$TMP"/wtcalled 2>/dev/null || true
  rm -rf "$STATE_DIR/.sentry.lock" 2>/dev/null || true
  : > "$WAKE_LOG"
  : > "$SLEEP_LOG"
  _event_cap_key=""
  _event_cap_ok=0
  _event_cap_confirmed=0
  _event_cap_fails=0
  _event_cap_degraded=0
  _event_cap_degraded_fails=0
  _event_cap_since=0
  _event_cap_retry_at=0
  _event_cap_backoff=0
  _event_cap_reason=""
  EVENT_CAP_FAIL_MAX=${SQUAD_EVENT_CAP_FAIL_MAX:-3}
  EVENT_CAP_RETRY_BASE_SECS=${SQUAD_EVENT_CAP_RETRY_BASE_SECS:-60}
  EVENT_CAP_RETRY_MAX_SECS=${SQUAD_EVENT_CAP_RETRY_MAX_SECS:-900}
}

mkrec() {  # <pane_id> <status>
  fm_transition_record "$1" "wG" "" "$2" claude
}

# --- handle_push_transition: enqueue + wake for a non-paused blocked crew -----

reset_state
fm_write_meta "$STATE_DIR/tk1.meta" "window=default:wG:pQ" "backend=herdr" "kind=strike"
handle_push_transition herdr default "$(mkrec wG:pQ blocked)"
[ -e "$STATE_DIR/.stand-to-queue" ] || fail "handle_push_transition should enqueue a wake for a blocked crew"
grep -q 'stale' "$STATE_DIR/.stand-to-queue" || fail "the enqueued wake must be a stale record: $(cat "$STATE_DIR/.stand-to-queue")"
grep -q 'default:wG:pQ' "$STATE_DIR/.stand-to-queue" || fail "the stale record must name the operator's window"
grep -q 'herdr: agent blocked' "$STATE_DIR/.stand-to-queue" || fail "the stale payload must name the herdr-blocked cause"
[ -s "$WAKE_LOG" ] || fail "handle_push_transition must wake the supervisor for a blocked crew"
[ -e "$STATE_DIR/.herdr-escalated-default_wG_pQ" ] || fail "handle_push_transition must commit dedupe only after enqueue"
pass "handle_push_transition: a blocked crew enqueues a stale wake naming its window and wakes the supervisor"

reset_state
fm_write_meta "$STATE_DIR/tk1.meta" "window=default:wG:pQ" "backend=herdr" "kind=strike"
(
  # shellcheck disable=SC2329 # Runtime override called by the isolated production owner.
  fm_wake_append() { return 1; }
  handle_push_transition herdr default "$(mkrec wG:pQ blocked)"
) >/dev/null 2>&1 || true
[ ! -e "$STATE_DIR/.herdr-escalated-default_wG_pQ" ] || fail "a failed durable enqueue must leave the blocked edge eligible for reconnect reconciliation"
pass "handle_push_transition: enqueue failure cannot commit the Herdr dedupe marker"

# --- handle_push_transition: absorb (no wake, no enqueue) for a declared pause -

reset_state
fm_write_meta "$STATE_DIR/tk2.meta" "window=default:wG:pQ" "backend=herdr" "kind=strike"
printf 'paused: waiting on the upstream release\n' > "$STATE_DIR/tk2.status"
handle_push_transition herdr default "$(mkrec wG:pQ blocked)"
if [ -e "$STATE_DIR/.stand-to-queue" ] && grep -q 'stale' "$STATE_DIR/.stand-to-queue"; then
  fail "a declared-pause crew must NOT be fast-escalated: $(cat "$STATE_DIR/.stand-to-queue")"
fi
[ ! -s "$WAKE_LOG" ] || fail "a declared-pause crew must not wake the supervisor from the event fast-path"
grep -q 'absorbed push' "$STATE_DIR/.sentry-triage.log" 2>/dev/null || fail "the paused absorb should be logged to the triage log"
pass "handle_push_transition: a declared-pause crew is absorbed (no fast wake), left to the poll loop's long cadence"

# --- handle_push_transition: backend name is generic, not a hardcoded herdr --
# TUIOS produces the same normalized record through its own level-reconcile
# path (bin/backends/tuios.sh's fm_backend_tuios_poll_transition) rather than
# herdr's event stream, but lands in this SAME consumer - proving the backend
# name and the dedupe marker it commits are generic, never a literal "herdr".

reset_state
fm_write_meta "$STATE_DIR/tk6.meta" "window=owned:w1" "backend=tuios" "kind=strike"
handle_push_transition tuios owned "$(mkrec w1 blocked)"
[ -e "$STATE_DIR/.stand-to-queue" ] || fail "handle_push_transition should enqueue a wake for a blocked TUIOS crew"
grep -q 'tuios: agent blocked' "$STATE_DIR/.stand-to-queue" \
  || fail "the stale payload must name the backend generically (tuios), not a hardcoded herdr literal: $(cat "$STATE_DIR/.stand-to-queue")"
grep -q 'owned:w1' "$STATE_DIR/.stand-to-queue" || fail "the stale record must name the operator's window"
[ -s "$WAKE_LOG" ] || fail "handle_push_transition must wake the supervisor for a blocked TUIOS crew"
[ -e "$STATE_DIR/.tuios-escalated-owned_w1" ] || fail "handle_push_transition must commit TUIOS's own dedupe marker, not herdr's"
pass "handle_push_transition: the backend name is interpolated generically (tuios), and it commits that backend's own dedupe marker"

# --- handle_push_transition: the wake carries the prompt when the backend ----
#     can read one (the record itself stays backend-neutral and prompt-free)

reset_state
fm_write_meta "$STATE_DIR/tk7.meta" "window=owned:w1" "backend=tuios" "kind=strike"
# shellcheck disable=SC2329 # Runtime override called by the isolated production owner.
fm_backend_prompt_summary() { printf 'approval: trust this directory? [1) Yes 2) No]'; }
handle_push_transition tuios owned "$(mkrec w1 blocked)"
grep -qF 'approval: trust this directory? [1) Yes 2) No]' "$STATE_DIR/.stand-to-queue" \
  || fail "the stale payload must carry the prompt summary and numbered options when the backend can read them: $(cat "$STATE_DIR/.stand-to-queue")"
unset -f fm_backend_prompt_summary
pass "handle_push_transition: the actionable wake carries the prompt summary and numbered options when the backend can read them"

# --- event_wait_or_sleep: XO windows are excluded from the pane list --

reset_state
fm_write_meta "$STATE_DIR/tk3.meta" "window=default:wG:pQ" "backend=herdr" "kind=strike"
fm_write_meta "$STATE_DIR/sm1.meta" "window=default:wA:pS" "backend=herdr" "kind=xo"
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_events_capable() { return 0; }
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_wait_transition() { shift 4; printf '%s\n' "$*" > "$TMP/panes"; return 1; }
event_wait_or_sleep
PANES=$(cat "$TMP/panes" 2>/dev/null || true)
case "$PANES" in *"default:wG:pQ"*) : ;; *) fail "the ship window must be in the event pane list, got '$PANES'" ;; esac
case "$PANES" in *"default:wA:pS"*) fail "a kind=xo window must be EXCLUDED from the event pane list, got '$PANES'" ;; *) : ;; esac
pass "event_wait_or_sleep: herdr windows go on the event pane list, but kind=xo endpoints are excluded"

reset_state
fm_write_meta "$STATE_DIR/tk3.meta" "window=default:wG:pQ" "backend=herdr" "kind=strike"
CAP_CALLS=0
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_events_capable() { CAP_CALLS=$((CAP_CALLS + 1)); return 0; }
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_wait_transition() {
  [ "${SQUAD_BACKEND_EVENTS_CAPABILITY_CONFIRMED:-0}" = 1 ] || fail "cached capability verdict was not passed to the wait"
  return 1
}
event_wait_or_sleep
event_wait_or_sleep
[ "$CAP_CALLS" = 1 ] || fail "capability probe must be memoized across waits, got $CAP_CALLS calls"
pass "event_wait_or_sleep: one cached capability probe owns validation across bounded waits"

# --- event_wait_or_sleep: a tmux-only home never runs the event path ----------

reset_state
fm_write_meta "$STATE_DIR/tk4.meta" "window=fmses:sq-tk4" "kind=strike"   # no backend= -> tmux
# shellcheck disable=SC2329 # Runtime override called by the isolated sentry.
fm_backend_wait_transition() { printf 'CALLED\n' > "$TMP/wtcalled"; return 1; }
event_wait_or_sleep
[ ! -e "$TMP/wtcalled" ] || fail "a tmux-only home must never invoke the event wait path"
grep -q 'SLEEP' "$SLEEP_LOG" || fail "a tmux-only home must sleep POLL exactly as before"
pass "event_wait_or_sleep: a home with no push-capable window is inert (sleeps POLL, never touches the event path)"

# --- event_wait_or_sleep: runtime failures report DEGRADED, never silence -----
#
# A capability that keeps failing must degrade visibly and keep retrying. The
# three cases below are the contract: the threshold publishes a durable record
# and a commander-visible line naming the count and the reason; a path that
# recovers re-enables itself and says so; a path that stays dead keeps the unit
# out of all-clear on every later cycle. The guard surface is driven for real
# (bin/sq-guard.sh) rather than asserted from source, so the commander-visible
# line is proven by executed output.

ROOT_FIXTURE="$TMP/root"
mkdir -p "$ROOT_FIXTURE"
EVENT_RECORD="$STATE_DIR/.event-path-degraded"

# Record a live identity-matched sentry for this base so the guard's healthy path
# is real (bin/sq-guard.sh reads state/.sentry.lock + a fresh beacon).
record_live_sentry() {
  local identity
  identity=$(SQUAD_STATE_OVERRIDE="$STATE_DIR" bash -c '. "$1"; fm_pid_identity "$2"' _ "$ROOT/bin/sq-stand-to-lib.sh" "$$") || return 1
  mkdir -p "$STATE_DIR/.sentry.lock"
  printf '%s\n' "$$" > "$STATE_DIR/.sentry.lock/pid"
  printf '%s\n' "$TMP" > "$STATE_DIR/.sentry.lock/sq-home"
  printf '%s\n' "$ROOT/bin/sq-sentry.sh" > "$STATE_DIR/.sentry.lock/sentry-path"
  printf '%s\n' "$identity" > "$STATE_DIR/.sentry.lock/pid-identity"
  touch "$STATE_DIR/.last-sentry-beat"
}

# The guard as Squad actually invokes it, against this case's base.
run_guard() {
  SQUAD_ROOT_OVERRIDE="$ROOT_FIXTURE" \
    SQUAD_BASE="$TMP" \
    SQUAD_GUARD_GRACE=999 \
    SQUAD_SUPERVISION_MODEL=persistent \
    "$ROOT/bin/sq-guard.sh" 2>&1
}

# Drive the splice with event reader stderr captured, so the recorded reason is
# the backend's own words rather than a guess.
run_events() {  # <stderr-file> <cycles>
  local err=$1 cycles=$2 i=0
  while [ "$i" -lt "$cycles" ]; do
    event_wait_or_sleep 2>> "$err"
    i=$((i + 1))
  done
}

# --- case 1: failing path -> visible degraded report -------------------------

reset_state
record_live_sentry || fail "could not record a live sentry for the guard case"
[ -z "$(run_guard)" ] || fail "baseline: a healthy supervised unit with no degradation must stay silent on the guard surface"
fm_write_meta "$STATE_DIR/tk5.meta" "window=default:wG:pQ" "backend=herdr" "kind=strike"
EVENT_CAP_FAIL_MAX=3
EVENT_CAP_RETRY_BASE_SECS=60
EVENT_CAP_RETRY_MAX_SECS=60
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_events_capable() { return 0; }
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_wait_transition() { printf 'cannot connect to the tuios daemon socket\n' >&2; return 2; }
: > "$TMP/ev.err"
run_events "$TMP/ev.err" 3
[ -e "$EVENT_RECORD" ] || fail "three consecutive event-path failures must publish the durable degradation record"
grep -q '^status=degraded$' "$EVENT_RECORD" || fail "the record must mark the path degraded: $(cat "$EVENT_RECORD")"
grep -q '^backend=herdr$' "$EVENT_RECORD" || fail "the record must name the disabled backend: $(cat "$EVENT_RECORD")"
grep -q '^failures=3$' "$EVENT_RECORD" || fail "the record must carry the failure count: $(cat "$EVENT_RECORD")"
grep -qF 'cannot connect to the tuios daemon socket' "$EVENT_RECORD" || fail "the record must carry the reader's own reason: $(cat "$EVENT_RECORD")"
grep -q 'DEGRADED' "$TMP/ev.err" || fail "the sentry must say out loud that the event path degraded: $(cat "$TMP/ev.err")"
guard_out=$(run_guard)
case "$guard_out" in
  *'DEGRADED'*) : ;;
  *) fail "the guard surface must report the degraded event path: '$guard_out'" ;;
esac
case "$guard_out" in
  *'3 consecutive event-path failures'*) : ;;
  *) fail "the guard line must name the failure count: '$guard_out'" ;;
esac
case "$guard_out" in
  *'cannot connect to the tuios daemon socket'*) : ;;
  *) fail "the guard line must name the reason: '$guard_out'" ;;
esac
case "$guard_out" in
  *'WATCHER DOWN'*) fail "a live sentry reporting a degraded path is not a sentry-down banner: '$guard_out'" ;;
  *) : ;;
esac
pass "event_wait_or_sleep: three reader failures publish a durable degraded record and a guard line naming the count and the reason"

# --- case 2: failure then recovery -> re-enabled and reported --------------

reset_state
record_live_sentry || fail "could not record a live sentry for the recovery case"
fm_write_meta "$STATE_DIR/tk6.meta" "window=default:wG:pQ" "backend=herdr" "kind=strike"
EVENT_CAP_FAIL_MAX=2
EVENT_CAP_RETRY_BASE_SECS=1
EVENT_CAP_RETRY_MAX_SECS=1
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_events_capable() { return 0; }
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_wait_transition() { printf 'WT\n' >> "$TMP/wtcalls"; return 2; }
: > "$TMP/wtcalls"
: > "$TMP/ev.err"
run_events "$TMP/ev.err" 2
[ -e "$EVENT_RECORD" ] || fail "the recovery case must first reach the degraded state"
# The reader works again; the bounded retry window has to elapse before the next
# attempt because that is the whole point of the backoff.
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_wait_transition() { return 1; }
command sleep 1.2
event_wait_or_sleep 2>> "$TMP/ev.err"
[ ! -e "$EVENT_RECORD" ] || fail "a recovered event path must clear the degradation record: $(cat "$EVENT_RECORD")"
grep -q 'RECOVERED' "$TMP/ev.err" || fail "a recovered event path must say it recovered: $(cat "$TMP/ev.err")"
[ -z "$(run_guard)" ] || fail "a recovered event path must leave the guard surface silent again"
# Re-enabled for real, not just a cleared flag: the next cycle waits again.
WTN=$(wc -l < "$TMP/wtcalls" | tr -d '[:space:]')
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_wait_transition() { printf 'WT\n' >> "$TMP/wtcalls"; return 1; }
event_wait_or_sleep 2>> "$TMP/ev.err"
WTN2=$(wc -l < "$TMP/wtcalls" | tr -d '[:space:]')
[ "$WTN2" -gt "$WTN" ] || fail "a recovered event path must keep taking the fast path (wait calls $WTN -> $WTN2)"
pass "event_wait_or_sleep: a recovered reader clears the record, reports RECOVERED, and keeps taking the fast path"

# --- case 3: a path that stays dead never reports all-clear -----------------

reset_state
record_live_sentry || fail "could not record a live sentry for the sticky case"
fm_write_meta "$STATE_DIR/tk7.meta" "window=default:wG:pQ" "backend=herdr" "kind=strike"
# shellcheck disable=SC2034 # Read by the sourced sentry's event-wait splice.
EVENT_CAP_FAIL_MAX=2
# shellcheck disable=SC2034 # Read by the sourced sentry's event-wait splice.
EVENT_CAP_RETRY_BASE_SECS=1
EVENT_CAP_RETRY_MAX_SECS=2
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_events_capable() { return 0; }
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_wait_transition() { printf 'WT\n' >> "$TMP/wtcalls"; printf 'daemon socket refused\n' >&2; return 2; }
: > "$TMP/wtcalls"
: > "$TMP/ev.err"
run_events "$TMP/ev.err" 2
before_checked=$(sed -n 's/^checked=//p' "$EVENT_RECORD")
# Two cycles inside the backoff window: the record must stay current (a live
# sentry owns it) and the guard must keep reporting degraded, never all-clear.
i=0
while [ "$i" -lt 2 ]; do
  event_wait_or_sleep 2>> "$TMP/ev.err"
  guard_out=$(run_guard)
  case "$guard_out" in
    *'DEGRADED'*) : ;;
    *) fail "a dead event path must keep the unit out of all-clear on every cycle: '$guard_out'" ;;
  esac
  i=$((i + 1))
done
[ -e "$EVENT_RECORD" ] || fail "the record must survive while the path stays down"
after_checked=$(sed -n 's/^checked=//p' "$EVENT_RECORD")
[ -n "$after_checked" ] && [ "$after_checked" -ge "$before_checked" ] \
  || fail "a live sentry must keep the record current (checked $before_checked -> $after_checked)"
# Bounded retry, not a latch: once the backoff window elapses the splice tries
# the reader again, and the retry cost doubles up to the configured cap.
before_calls=$(wc -l < "$TMP/wtcalls" | tr -d '[:space:]')
_event_cap_retry_at=0
event_wait_or_sleep 2>> "$TMP/ev.err"
after_calls=$(wc -l < "$TMP/wtcalls" | tr -d '[:space:]')
[ "$after_calls" -gt "$before_calls" ] || fail "a dead event path must keep retrying after the backoff, got $before_calls -> $after_calls reader attempts"
event_wait_or_sleep 2>> "$TMP/ev.err"
[ "$_event_cap_backoff" -le "$EVENT_CAP_RETRY_MAX_SECS" ] || fail "retry backoff must stay bounded, got $_event_cap_backoff"
[ "$_event_cap_backoff" -gt 1 ] || fail "a repeated failure must widen the retry backoff, got $_event_cap_backoff"
pass "event_wait_or_sleep: a path that stays dead keeps reporting degraded and keeps retrying on a bounded backoff"

# --- case 4: a probe that never passed is silent; a confirmed path's probe reports --

reset_state
record_live_sentry || fail "could not record a live sentry for the never-confirmed probe case"
fm_write_meta "$STATE_DIR/tk8.meta" "window=default:wG:pQ" "backend=herdr" "kind=strike"
EVENT_CAP_FAIL_MAX=2
EVENT_CAP_RETRY_BASE_SECS=2
EVENT_CAP_RETRY_MAX_SECS=2
PROBE_OK=0
PROBE_CALLS=0
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_events_capable() { PROBE_CALLS=$((PROBE_CALLS + 1)); [ "$PROBE_OK" = 1 ]; }
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_wait_transition() { printf 'WT\n' >> "$TMP/wtcalls"; return 1; }
: > "$TMP/wtcalls"
: > "$TMP/ev.err"
event_wait_or_sleep 2>> "$TMP/ev.err"
[ "$PROBE_CALLS" = 1 ] || fail "the first never-passed probe must run once, got $PROBE_CALLS"
[ ! -e "$EVENT_RECORD" ] || fail "a backend that never had the capability must not publish a degradation record: $(cat "$EVENT_RECORD")"
[ -z "$(run_guard)" ] || fail "a backend that never had the capability must not raise a guard alarm"
event_wait_or_sleep 2>> "$TMP/ev.err"
[ "$PROBE_CALLS" = 1 ] || fail "no probe may run inside the backoff window, got $PROBE_CALLS"
command sleep 2.2
event_wait_or_sleep 2>> "$TMP/ev.err"
[ "$PROBE_CALLS" = 2 ] || fail "a never-passed probe must be retried after the backoff window, got $PROBE_CALLS"
[ ! -e "$EVENT_RECORD" ] || fail "a retry that still fails must stay silent: $(cat "$EVENT_RECORD")"
[ -z "$(run_guard)" ] || fail "a retry that still fails must not raise a guard alarm"
[ ! -s "$TMP/wtcalls" ] || fail "a probe that never passed must not reach the reader"
PROBE_OK=1
command sleep 2.2
event_wait_or_sleep 2>> "$TMP/ev.err"
[ "$PROBE_CALLS" = 3 ] || fail "the backoff must keep retrying until the probe passes, got $PROBE_CALLS"
[ -s "$TMP/wtcalls" ] || fail "a probe that finally passes must hand the path to the reader"
[ ! -e "$EVENT_RECORD" ] || fail "a probe that heals must not leave a degradation record"
pass "event_wait_or_sleep: a never-passed probe stays silent, is retried on the bounded backoff (no probe inside the window), and heals into the reader"

reset_state
record_live_sentry || fail "could not record a live sentry for the confirmed probe case"
fm_write_meta "$STATE_DIR/tk8.meta" "window=default:wG:pQ" "backend=herdr" "kind=strike"
EVENT_CAP_FAIL_MAX=1
EVENT_CAP_RETRY_BASE_SECS=1
EVENT_CAP_RETRY_MAX_SECS=1
PROBE_OK=1
PROBE_CALLS=0
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_events_capable() { PROBE_CALLS=$((PROBE_CALLS + 1)); [ "$PROBE_OK" = 1 ]; }
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_wait_transition() { printf 'WT\n' >> "$TMP/wtcalls"; return 2; }
: > "$TMP/wtcalls"
: > "$TMP/ev.err"
run_events "$TMP/ev.err" 1
[ -e "$EVENT_RECORD" ] || fail "a confirmed path whose reader fails at the threshold must publish the degradation record"
command sleep 1.2
PROBE_OK=0
run_events "$TMP/ev.err" 1
grep -q '^failures=2$' "$EVENT_RECORD" || fail "a failed retry probe on a confirmed path must count toward the threshold: $(cat "$EVENT_RECORD")"
grep -qF 'capability probe failed' "$EVENT_RECORD" || fail "the failed retry probe must record its reason: $(cat "$EVENT_RECORD")"
guard_out=$(run_guard)
case "$guard_out" in
  *'DEGRADED'*) : ;;
  *) fail "a failed retry probe on a confirmed path must stay DEGRADED on the guard surface" ;;
esac
case "$guard_out" in
  *'consecutive event-path failures (capability probe failed)'*) : ;;
  *) fail "a probe-driven degradation must be worded as event-path failures with its reason: '$guard_out'" ;;
esac
case "$guard_out" in
  *'reader failures'*) fail "a probe-driven degradation must not claim reader failures: '$guard_out'" ;;
  *) : ;;
esac
calls_before=$PROBE_CALLS
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_wait_transition() { printf 'WT\n' >> "$TMP/wtcalls"; return 1; }
command sleep 1.2
PROBE_OK=1
event_wait_or_sleep 2>> "$TMP/ev.err"
[ "$PROBE_CALLS" -gt "$calls_before" ] || fail "a degraded confirmed path must re-probe after the bounded backoff"
[ ! -e "$EVENT_RECORD" ] || fail "a retry probe that passes again must clear the degradation record"
grep -q 'RECOVERED' "$TMP/ev.err" || fail "a retry probe that passes again must report the recovery: $(cat "$TMP/ev.err")"
grep -qF 'RECOVERED - herdr usable again after 1 consecutive failures' "$TMP/ev.err" || fail "the recovery must name the failure count that crossed the threshold, not a reset value: $(cat "$TMP/ev.err")"
[ -s "$TMP/wtcalls" ] || fail "a recovered probe must let the reader wait again"
pass "event_wait_or_sleep: a confirmed path's failing retry probe counts toward DEGRADED and its passing probe reports RECOVERED"

# --- case 5: an empty window set never leaves a degraded path latched off ----

reset_state
record_live_sentry || fail "could not record a live sentry for the window-latch case"
fm_write_meta "$STATE_DIR/tk9.meta" "window=default:wG:pQ" "backend=herdr" "kind=strike"
# shellcheck disable=SC2034 # Read by the sourced sentry's event-wait splice.
EVENT_CAP_FAIL_MAX=1
# shellcheck disable=SC2034 # Read by the sourced sentry's event-wait splice.
EVENT_CAP_RETRY_BASE_SECS=60
# shellcheck disable=SC2034 # Read by the sourced sentry's event-wait splice.
EVENT_CAP_RETRY_MAX_SECS=60
PROBE_CALLS=0
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_events_capable() { PROBE_CALLS=$((PROBE_CALLS + 1)); return 0; }
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_wait_transition() { printf 'WT\n' >> "$TMP/wtcalls"; return 2; }
: > "$TMP/wtcalls"
: > "$TMP/ev.err"
run_events "$TMP/ev.err" 1
[ -e "$EVENT_RECORD" ] || fail "the first reader failure at threshold 1 must publish the record"
rm -f "$STATE_DIR/tk9.meta"
event_wait_or_sleep 2>> "$TMP/ev.err"
[ ! -e "$EVENT_RECORD" ] || fail "a cycle with no push-capable window must clear the record"
grep -q 'CLOSED' "$TMP/ev.err" || fail "a degradation that ends because no push window remains must say CLOSED: $(cat "$TMP/ev.err")"
fm_write_meta "$STATE_DIR/tk9.meta" "window=default:wG:pQ" "backend=herdr" "kind=strike"
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_wait_transition() { printf 'WT\n' >> "$TMP/wtcalls"; return 1; }
calls_before=$PROBE_CALLS
wt_before=$(wc -l < "$TMP/wtcalls" | tr -d '[:space:]')
event_wait_or_sleep 2>> "$TMP/ev.err"
[ "$PROBE_CALLS" -gt "$calls_before" ] || fail "a returning window must re-probe the capability, not reuse a stale off verdict"
wt_after=$(wc -l < "$TMP/wtcalls" | tr -d '[:space:]')
[ "$wt_after" -gt "$wt_before" ] || fail "a returning window must reach the reader again (wait calls $wt_before -> $wt_after)"
pass "event_wait_or_sleep: an empty window cycle invalidates the verdict, so a returning window re-probes and re-enables"

# --- case 7: a backend:session change closes an open degradation loudly ------

reset_state
record_live_sentry || fail "could not record a live sentry for the key-change case"
fm_write_meta "$STATE_DIR/tk12.meta" "window=default:wG:pQ" "backend=herdr" "kind=strike"
# shellcheck disable=SC2034 # Read by the sourced sentry's event-wait splice.
EVENT_CAP_FAIL_MAX=1
# shellcheck disable=SC2034 # Read by the sourced sentry's event-wait splice.
EVENT_CAP_RETRY_BASE_SECS=60
# shellcheck disable=SC2034 # Read by the sourced sentry's event-wait splice.
EVENT_CAP_RETRY_MAX_SECS=60
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_events_capable() { return 0; }
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_wait_transition() { printf 'cannot connect to the default socket\n' >&2; return 2; }
: > "$TMP/ev.err"
run_events "$TMP/ev.err" 1
[ -e "$EVENT_RECORD" ] || fail "the key-change case must first reach the degraded state"
fm_write_meta "$STATE_DIR/tk12.meta" "window=other:wG:pQ" "backend=herdr" "kind=strike"
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_wait_transition() { return 1; }
event_wait_or_sleep 2>> "$TMP/ev.err"
[ ! -e "$EVENT_RECORD" ] || fail "a backend:session change must clear the record it closes: $(cat "$EVENT_RECORD")"
grep -q 'CLOSED' "$TMP/ev.err" || fail "a backend:session change must say CLOSED, not stay silent: $(cat "$TMP/ev.err")"
grep -q 'RECOVERED' "$TMP/ev.err" && fail "closing a degradation on a key change must not claim a recovery: $(cat "$TMP/ev.err")"
[ -z "$(run_guard)" ] || fail "a closed degradation must leave the guard surface silent"
pass "event_wait_or_sleep: a backend:session change closes an open degradation with CLOSED and a concrete reason, never RECOVERED"

# --- case 6: the record and guard line carry no terminal control bytes --------

reset_state
record_live_sentry || fail "could not record a live sentry for the sanitizer case"
fm_write_meta "$STATE_DIR/tk10.meta" "window=default:wG:pQ" "backend=herdr" "kind=strike"
ESC=$(printf '\033')
BEL=$(printf '\007')
fm_event_path_record_write "$STATE_DIR" herdr 3 "$(printf 'bad\033[2J\tline\007\rend')" "$(date +%s)"
guard_out=$(run_guard)
case "$guard_out" in *'bad'*) : ;; *) fail "the guard line must still name the reason: '$guard_out'" ;; esac
case "$guard_out" in *"$ESC"*) fail "a backend escape sequence must never reach the guard line: '$guard_out'" ;; *) : ;; esac
case "$guard_out" in *"$BEL"*) fail "a control byte must never reach the guard line: '$guard_out'" ;; *) : ;; esac
[ "$(fm_event_path_clean "$(printf 'a\033b\007c')")" = "abc" ] || fail "the record sanitizer must delete control bytes"
pass "record sanitizer: escape and control bytes never reach the record or the guard line"

# --- case 8: a window flap never discards a confirmed path's confirmation ------

reset_state
record_live_sentry || fail "could not record a live sentry for the flap-after-confirmation case"
fm_write_meta "$STATE_DIR/tk13.meta" "window=default:wG:pQ" "backend=herdr" "kind=strike"
# shellcheck disable=SC2034 # Read by the sourced sentry's event-wait splice.
EVENT_CAP_FAIL_MAX=1
# shellcheck disable=SC2034 # Read by the sourced sentry's event-wait splice.
EVENT_CAP_RETRY_BASE_SECS=1
# shellcheck disable=SC2034 # Read by the sourced sentry's event-wait splice.
EVENT_CAP_RETRY_MAX_SECS=1
PROBE_OK=1
PROBE_CALLS=0
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_events_capable() { PROBE_CALLS=$((PROBE_CALLS + 1)); [ "$PROBE_OK" = 1 ]; }
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_wait_transition() { printf 'WT\n' >> "$TMP/wtcalls"; return 1; }
: > "$TMP/wtcalls"
: > "$TMP/ev.err"
event_wait_or_sleep 2>> "$TMP/ev.err"
[ "$PROBE_CALLS" = 1 ] || fail "the confirming probe must run once, got $PROBE_CALLS"
rm -f "$STATE_DIR/tk13.meta"
event_wait_or_sleep 2>> "$TMP/ev.err"
fm_write_meta "$STATE_DIR/tk13.meta" "window=default:wG:pQ" "backend=herdr" "kind=strike"
PROBE_OK=0
event_wait_or_sleep 2>> "$TMP/ev.err"
[ "$PROBE_CALLS" = 2 ] || fail "a returning window must re-probe once, got $PROBE_CALLS"
[ -e "$EVENT_RECORD" ] || fail "a confirmed path whose returning probe fails at the threshold must publish the degradation record"
grep -q '^failures=1$' "$EVENT_RECORD" || fail "the record must carry the probe failure count: $(cat "$EVENT_RECORD")"
grep -qF 'capability probe failed' "$EVENT_RECORD" || fail "the record must name the probe failure as its reason: $(cat "$EVENT_RECORD")"
case "$(run_guard)" in
  *'DEGRADED'*) : ;;
  *) fail "a confirmed path degraded after a window flap must show DEGRADED on the guard surface" ;;
esac
pass "event_wait_or_sleep: a confirmed path keeps its confirmation across a window flap, so its failing returning probe degrades visibly"

reset_state
record_live_sentry || fail "could not record a live sentry for the flap retry case"
fm_write_meta "$STATE_DIR/tk14.meta" "window=default:wG:pQ" "backend=herdr" "kind=strike"
# shellcheck disable=SC2034 # Read by the sourced sentry's event-wait splice.
EVENT_CAP_FAIL_MAX=2
# shellcheck disable=SC2034 # Read by the sourced sentry's event-wait splice.
EVENT_CAP_RETRY_BASE_SECS=1
# shellcheck disable=SC2034 # Read by the sourced sentry's event-wait splice.
EVENT_CAP_RETRY_MAX_SECS=1
PROBE_OK=1
PROBE_CALLS=0
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_events_capable() { PROBE_CALLS=$((PROBE_CALLS + 1)); [ "$PROBE_OK" = 1 ]; }
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_wait_transition() { printf 'WT\n' >> "$TMP/wtcalls"; return 1; }
: > "$TMP/wtcalls"
: > "$TMP/ev.err"
event_wait_or_sleep 2>> "$TMP/ev.err"
rm -f "$STATE_DIR/tk14.meta"
event_wait_or_sleep 2>> "$TMP/ev.err"
fm_write_meta "$STATE_DIR/tk14.meta" "window=default:wG:pQ" "backend=herdr" "kind=strike"
PROBE_OK=0
event_wait_or_sleep 2>> "$TMP/ev.err"
[ ! -e "$EVENT_RECORD" ] || fail "one failed returning probe below the threshold must stay silent: $(cat "$EVENT_RECORD")"
calls_before=$PROBE_CALLS
event_wait_or_sleep 2>> "$TMP/ev.err"
[ "$PROBE_CALLS" = "$calls_before" ] || fail "no probe may run inside the retry window after a failed returning probe"
command sleep 1.2
event_wait_or_sleep 2>> "$TMP/ev.err"
[ "$PROBE_CALLS" -gt "$calls_before" ] || fail "a failed returning probe must be retried after the backoff window"
grep -q '^failures=2$' "$EVENT_RECORD" || fail "the retried probe failure must cross the threshold on the confirmed path: $(cat "$EVENT_RECORD" 2>/dev/null || echo 'no record')"
pass "event_wait_or_sleep: a failed returning probe on a confirmed path retries on the backoff and degrades once the threshold is crossed"

reset_state
record_live_sentry || fail "could not record a live sentry for the never-confirmed flap case"
fm_write_meta "$STATE_DIR/tk15.meta" "window=default:wG:pQ" "backend=herdr" "kind=strike"
# shellcheck disable=SC2034 # Read by the sourced sentry's event-wait splice.
EVENT_CAP_FAIL_MAX=1
# shellcheck disable=SC2034 # Read by the sourced sentry's event-wait splice.
EVENT_CAP_RETRY_BASE_SECS=60
# shellcheck disable=SC2034 # Read by the sourced sentry's event-wait splice.
EVENT_CAP_RETRY_MAX_SECS=60
PROBE_CALLS=0
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_events_capable() { PROBE_CALLS=$((PROBE_CALLS + 1)); return 1; }
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_wait_transition() { printf 'WT\n' >> "$TMP/wtcalls"; return 1; }
: > "$TMP/wtcalls"
: > "$TMP/ev.err"
event_wait_or_sleep 2>> "$TMP/ev.err"
rm -f "$STATE_DIR/tk15.meta"
event_wait_or_sleep 2>> "$TMP/ev.err"
fm_write_meta "$STATE_DIR/tk15.meta" "window=default:wG:pQ" "backend=herdr" "kind=strike"
event_wait_or_sleep 2>> "$TMP/ev.err"
[ "$PROBE_CALLS" = 2 ] || fail "a returning window must re-probe a never-confirmed backend, got $PROBE_CALLS"
[ ! -e "$EVENT_RECORD" ] || fail "a never-confirmed backend must stay silent across a window flap: $(cat "$EVENT_RECORD")"
[ -z "$(run_guard)" ] || fail "a never-confirmed backend must raise no guard alarm across a window flap"
[ ! -s "$TMP/wtcalls" ] || fail "a probe that never passed must not reach the reader"
pass "event_wait_or_sleep: a never-confirmed backend stays silent across a window flap"

reset_state
record_live_sentry || fail "could not record a live sentry for the probe-reset case"
fm_write_meta "$STATE_DIR/tk16.meta" "window=default:wG:pQ" "backend=herdr" "kind=strike"
EVENT_CAP_FAIL_MAX=2
EVENT_CAP_RETRY_BASE_SECS=1
EVENT_CAP_RETRY_MAX_SECS=1
PROBE_OK=1
PROBE_CALLS=0
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_events_capable() { PROBE_CALLS=$((PROBE_CALLS + 1)); [ "$PROBE_OK" = 1 ]; }
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_wait_transition() { printf 'WT\n' >> "$TMP/wtcalls"; return 2; }
: > "$TMP/wtcalls"
: > "$TMP/ev.err"
run_events "$TMP/ev.err" 2
[ -e "$EVENT_RECORD" ] || fail "the probe-reset case must first reach the degraded state"
PROBE_OK=0
_event_cap_retry_at=0
event_wait_or_sleep 2>> "$TMP/ev.err"
degraded_before=$(grep -c 'event path DEGRADED' "$TMP/ev.err")
PROBE_OK=1
_event_cap_retry_at=0
event_wait_or_sleep 2>> "$TMP/ev.err"
degraded_after=$(grep -c 'event path DEGRADED' "$TMP/ev.err")
[ "$degraded_after" = "$degraded_before" ] \
  || fail "a passed probe must reset the consecutive count: one reader failure after a pass must not re-degrade the path"
pass "event_wait_or_sleep: a passed capability probe resets the consecutive reader-failure count"

# --- case 9: a confirmed path reports exactly at the production threshold -----

reset_state
record_live_sentry || fail "could not record a live sentry for the default-threshold case"
fm_write_meta "$STATE_DIR/tk17.meta" "window=default:wG:pQ" "backend=herdr" "kind=strike"
PROBE_OK=1
PROBE_CALLS=0
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_events_capable() { PROBE_CALLS=$((PROBE_CALLS + 1)); [ "$PROBE_OK" = 1 ]; }
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_wait_transition() { printf 'WT\n' >> "$TMP/wtcalls"; printf 'daemon socket refused\n' >&2; return 2; }
: > "$TMP/wtcalls"
: > "$TMP/ev.err"
event_wait_or_sleep 2>> "$TMP/ev.err"
event_wait_or_sleep 2>> "$TMP/ev.err"
[ ! -e "$EVENT_RECORD" ] || fail "two reader failures must stay below the production threshold: $(cat "$EVENT_RECORD")"
case "$(run_guard)" in
  *'DEGRADED'*) fail "two reader failures below the production threshold must not raise the guard alarm" ;;
  *) : ;;
esac
event_wait_or_sleep 2>> "$TMP/ev.err"
grep -q '^failures=3$' "$EVENT_RECORD" || fail "the third reader failure must publish the record at the production threshold: $(cat "$EVENT_RECORD" 2>/dev/null || echo 'no record')"
case "$(run_guard)" in
  *'DEGRADED'*) : ;;
  *) fail "the third reader failure must raise the guard DEGRADED line" ;;
esac
pass "event_wait_or_sleep: at the production threshold a confirmed path publishes its record and guard line on the third failure, not before"

# --- case 10: a restarted sentry carries an inherited degradation forward -----

restart_sentry_memory() {
  _event_cap_key=""
  _event_cap_ok=0
  _event_cap_confirmed=0
  _event_cap_fails=0
  _event_cap_degraded=0
  _event_cap_degraded_fails=0
  _event_cap_since=0
  _event_cap_retry_at=0
  _event_cap_backoff=0
  _event_cap_reason=""
}

reset_state
record_live_sentry || fail "could not record a live sentry for the restart-during-degraded case"
fm_write_meta "$STATE_DIR/tk18.meta" "window=default:wG:pQ" "backend=herdr" "kind=strike"
# shellcheck disable=SC2034 # Read by the sourced sentry's event-wait splice.
EVENT_CAP_FAIL_MAX=1
# shellcheck disable=SC2034 # Read by the sourced sentry's event-wait splice.
EVENT_CAP_RETRY_BASE_SECS=1
# shellcheck disable=SC2034 # Read by the sourced sentry's event-wait splice.
EVENT_CAP_RETRY_MAX_SECS=1
PROBE_OK=1
PROBE_CALLS=0
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_events_capable() { PROBE_CALLS=$((PROBE_CALLS + 1)); [ "$PROBE_OK" = 1 ]; }
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_wait_transition() { printf 'WT\n' >> "$TMP/wtcalls"; return 2; }
: > "$TMP/wtcalls"
: > "$TMP/ev.err"
run_events "$TMP/ev.err" 1
[ -e "$EVENT_RECORD" ] || fail "the restart case must first reach the degraded state"
restart_sentry_memory
PROBE_OK=0
PROBE_CALLS=0
: > "$TMP/ev.err"
event_path_restore
[ -e "$EVENT_RECORD" ] || fail "a restarted sentry must carry the inherited degradation record forward, not clear it"
if grep -q 'CLOSED' "$TMP/ev.err"; then
  fail "restarting over a degradation must not close it: $(cat "$TMP/ev.err")"
fi
event_wait_or_sleep 2>> "$TMP/ev.err"
[ "$PROBE_CALLS" = 1 ] || fail "a restarted degraded path must re-probe at once, got $PROBE_CALLS"
[ -e "$EVENT_RECORD" ] || fail "a restarted degraded path whose probe keeps failing must keep its record"
grep -q '^failures=2$' "$EVENT_RECORD" || fail "the restarted failing probe must count toward the threshold: $(cat "$EVENT_RECORD")"
grep -qF 'capability probe failed' "$EVENT_RECORD" || fail "the restarted failing probe must name its reason: $(cat "$EVENT_RECORD")"
case "$(run_guard)" in
  *'DEGRADED'*) : ;;
  *) fail "a restarted degraded path whose probe keeps failing must show DEGRADED on the guard surface" ;;
esac
pass "event_wait_or_sleep: a restarted sentry carries an inherited degradation forward, re-probes at once, and keeps it visible while the probe fails"

# --- case 11: a persisted confirmation survives a restart; a failing probe degrades visibly

reset_state
record_live_sentry || fail "could not record a live sentry for the restart-confirmation case"
fm_write_meta "$STATE_DIR/tk19.meta" "window=default:wG:pQ" "backend=herdr" "kind=strike"
PROBE_OK=1
PROBE_CALLS=0
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_events_capable() { PROBE_CALLS=$((PROBE_CALLS + 1)); [ "$PROBE_OK" = 1 ]; }
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_wait_transition() { printf 'WT\n' >> "$TMP/wtcalls"; return 1; }
: > "$TMP/wtcalls"
: > "$TMP/ev.err"
event_wait_or_sleep 2>> "$TMP/ev.err"
restart_sentry_memory
event_path_restore
[ ! -e "$EVENT_RECORD" ] || fail "a restart without an inherited degradation must not invent a record: $(cat "$EVENT_RECORD")"
PROBE_OK=0
PROBE_CALLS=0
i=0
while [ "$i" -lt 2 ]; do
  _event_cap_retry_at=0
  event_wait_or_sleep 2>> "$TMP/ev.err"
  [ ! -e "$EVENT_RECORD" ] || fail "a restarted confirmed path must count failures toward the threshold, not degrade early"
  i=$((i + 1))
done
_event_cap_retry_at=0
event_wait_or_sleep 2>> "$TMP/ev.err"
[ "$PROBE_CALLS" = 3 ] || fail "a restarted confirmed path must re-probe each retry, got $PROBE_CALLS"
grep -q '^failures=3$' "$EVENT_RECORD" || fail "a restarted confirmed path must publish the record at the threshold: $(cat "$EVENT_RECORD" 2>/dev/null || echo 'no record')"
case "$(run_guard)" in
  *'DEGRADED'*) : ;;
  *) fail "a restarted confirmed path whose probe keeps failing must show DEGRADED on the guard surface" ;;
esac
pass "event_wait_or_sleep: a persisted confirmation survives a sentry restart, so a failing probe degrades visibly instead of staying silent"

# --- case 12: a dead sentry never reports a degraded path as live ------------

reset_state
fm_write_meta "$STATE_DIR/tk20.meta" "window=default:wG:pQ" "backend=herdr" "kind=strike"
fm_event_path_record_write "$STATE_DIR" herdr 3 "daemon socket refused" "$(date +%s)"
guard_out=$(run_guard)
case "$guard_out" in
  *'WATCHER DOWN'*) : ;;
  *) fail "a dead sentry must print the sentry-down report: '$guard_out'" ;;
esac
case "$guard_out" in
  *'supervision DEGRADED'*) fail "a dead sentry must not print a polling-and-retrying degraded line: '$guard_out'" ;;
  *) : ;;
esac
pass "guard: a dead sentry with a fresh record prints the sentry-down report and no degraded line"

# --- case 13: the event reader's own stderr reaches the record and the guard -

reset_state
record_live_sentry || fail "could not record a live sentry for the herdr reader-reason case"
fm_write_meta "$STATE_DIR/tk22.meta" "window=default:wG:pQ" "backend=herdr" "kind=strike"
HERDR_READER_STUB="$TMP/herdr-reader-stub"
cat > "$HERDR_READER_STUB" <<'EOF'
#!/usr/bin/env bash
printf 'herdr event socket refused reader-probe-7f3\n' >&2
exit 2
EOF
chmod +x "$HERDR_READER_STUB"
export SQUAD_BACKEND_HERDR_EVENT_READER="$HERDR_READER_STUB"
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_events_capable() { return 0; }
# The herdr CLI is not needed to exercise the reader's own failure reason; stub
# the herdr capability probe so this case does not depend on herdr being installed.
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_herdr_events_capable() { return 0; }
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_herdr_socket_path() { printf '%s\n' "$TMP/herdr.sock"; }
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_wait_transition() { shift; fm_backend_herdr_wait_transition "$@"; }
EVENT_CAP_FAIL_MAX=3
EVENT_CAP_RETRY_BASE_SECS=60
EVENT_CAP_RETRY_MAX_SECS=60
: > "$TMP/reader.err"
fm_backend_herdr_wait_transition herdr 1 "$STATE_DIR" default:pQ 2> "$TMP/reader.err" || true
case "$(cat "$TMP/reader.err")" in
  *'reader-probe-7f3'*) : ;;
  *) fail "an unusable herdr reader must emit its own reason on the caller's stderr: '$(cat "$TMP/reader.err")'" ;;
esac
: > "$TMP/ev.err"
run_events "$TMP/ev.err" 3
guard_out=$(run_guard)
case "$guard_out" in
  *'reader-probe-7f3'*) : ;;
  *) fail "the guard line must carry the herdr reader's own reason: '$guard_out'" ;;
esac
unset SQUAD_BACKEND_HERDR_EVENT_READER
unset -f fm_backend_herdr_socket_path fm_backend_herdr_events_capable
pass "herdr reader: the reader's own stderr reaches the caller and the recorded degradation reason"

# --- case 14: the TUIOS reader's own stderr reaches the record and the guard -

reset_state
record_live_sentry || fail "could not record a live sentry for the tuios reader-reason case"
fm_write_meta "$STATE_DIR/tk23.meta" "window=owned:w1" "backend=tuios" "kind=strike"
TUIOS_ROOT_FIXTURE="$TMP/tuios-root"
mkdir -p "$TUIOS_ROOT_FIXTURE/bin/backends" "$TMP/tuios-shim"
cat > "$TMP/tuios-shim/python3" <<'EOF'
#!/usr/bin/env bash
printf 'tuios daemon refused reader-probe-9c1\n' >&2
exit 2
EOF
chmod +x "$TMP/tuios-shim/python3"
PATH_BEFORE_TUIOS_SHIM=$PATH
export PATH="$TMP/tuios-shim:$PATH"
export SQUAD_BACKEND_TUIOS_ROOT="$TUIOS_ROOT_FIXTURE"
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_events_capable() { return 0; }
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_wait_transition() { shift; fm_backend_tuios_wait_transition "$@"; }
# shellcheck disable=SC2034 # Read by the sourced sentry's event-wait splice.
EVENT_CAP_FAIL_MAX=3
# shellcheck disable=SC2034 # Read by the sourced sentry's event-wait splice.
EVENT_CAP_RETRY_BASE_SECS=60
# shellcheck disable=SC2034 # Read by the sourced sentry's event-wait splice.
EVENT_CAP_RETRY_MAX_SECS=60
: > "$TMP/ev.err"
run_events "$TMP/ev.err" 3
case "$(cat "$TMP/ev.err")" in
  *'reader-probe-9c1'*) : ;;
  *) fail "the sentry must surface the TUIOS reader's own reason: '$(cat "$TMP/ev.err")'" ;;
esac
guard_out=$(run_guard)
case "$guard_out" in
  *'reader-probe-9c1'*) : ;;
  *) fail "the guard line must carry the TUIOS reader's own reason: '$guard_out'" ;;
esac
unset SQUAD_BACKEND_TUIOS_ROOT
PATH=$PATH_BEFORE_TUIOS_SHIM
export PATH
pass "tuios reader: the reader's own stderr reaches the sentry and the guard line"

# --- case 15: the degraded line is gated on a live sentry, not on work -------

reset_state
record_live_sentry || fail "could not record a live sentry for the idle degraded case"
fm_event_path_record_write "$STATE_DIR" herdr 3 "daemon socket refused" "$(date +%s)"
case "$(run_guard)" in
  *'supervision DEGRADED'*'3 consecutive event-path failures'*) : ;;
  *) fail "an idle unit with a live sentry owning a current degradation must still print the degraded line" ;;
esac
rm -rf "$STATE_DIR/.sentry.lock"
guard_out=$(run_guard)
[ -z "$guard_out" ] || fail "an idle unit with no live sentry must print nothing for a degraded record: '$guard_out'"
pass "guard: an idle unit prints the degraded line only while a live sentry owns the current record"

# --- case 16: every pre-reader refusal names its own cause on stderr ---------

# shellcheck disable=SC2329 # Runtime overrides called by the isolated herdr wait.
fm_backend_herdr_events_capable() { return 0; }
# shellcheck disable=SC2329 # Runtime overrides called by the isolated herdr wait.
fm_backend_herdr_socket_path() { printf '%s\n' "$TMP/herdr.sock"; }
export SQUAD_BACKEND_EVENTS_CAPABILITY_CONFIRMED=1
herdr_refusal() {  # <window> <reader-override>
  { SQUAD_BACKEND_HERDR_EVENT_READER=$2 fm_backend_herdr_wait_transition herdr 1 "$STATE_DIR" "$1" >/dev/null; } 2>&1 || true
}
# shellcheck disable=SC2329 # Runtime overrides called by the isolated herdr wait.
fm_backend_herdr_socket_path() { :; }
r_socket=$(herdr_refusal default:pQ true)
# shellcheck disable=SC2329 # Runtime overrides called by the isolated herdr wait.
fm_backend_herdr_socket_path() { printf '%s\n' "$TMP/herdr.sock"; }
r_pane=$(herdr_refusal default: true)
r_reader=$(herdr_refusal default:pQ " ")
unset SQUAD_BACKEND_EVENTS_CAPABILITY_CONFIRMED
# shellcheck disable=SC2329 # Runtime overrides called by the isolated herdr wait.
fm_backend_herdr_events_capable() { return 1; }
r_capable=$(herdr_refusal default:pQ true)
# shellcheck disable=SC2329 # Runtime overrides called by the isolated tuios wait.
fm_backend_tuios_events_capable() { return 1; }
r_tuios=$(fm_backend_tuios_wait_transition tuios 1 "$STATE_DIR" owned:w1 2>&1 >/dev/null || true)
unset SQUAD_BACKEND_HERDR_EVENT_READER
unset -f fm_backend_herdr_socket_path fm_backend_herdr_events_capable fm_backend_tuios_events_capable
for r in "$r_socket" "$r_pane" "$r_reader" "$r_capable" "$r_tuios"; do
  [ -n "$r" ] || fail "every pre-reader refusal must name its cause on stderr: socket='$r_socket' pane='$r_pane' reader='$r_reader' capable='$r_capable' tuios='$r_tuios'"
done
distinct=$(printf '%s\n' "$r_socket" "$r_pane" "$r_reader" "$r_capable" "$r_tuios" | sort -u | wc -l | tr -d '[:space:]')
[ "$distinct" = 5 ] || fail "each pre-reader refusal must record a distinct reason: socket='$r_socket' pane='$r_pane' reader='$r_reader' capable='$r_capable' tuios='$r_tuios'"
pass "wait_transition: each pre-reader refusal names its own cause on stderr, so the record cannot collapse to a generic failure"

# --- case 17: a confirmed key stays confirmed across a switch to another backend --

reset_state
record_live_sentry || fail "could not record a live sentry for the multi-key confirmation case"
HERDR_OK=1
PROBE_CALLS=0
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_events_capable() { PROBE_CALLS=$((PROBE_CALLS + 1)); [ "$1" = tuios ] || [ "$HERDR_OK" = 1 ]; }
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_wait_transition() { printf 'WT\n' >> "$TMP/wtcalls"; return 1; }
EVENT_CAP_FAIL_MAX=1
EVENT_CAP_RETRY_BASE_SECS=1
EVENT_CAP_RETRY_MAX_SECS=1
: > "$TMP/wtcalls"
: > "$TMP/ev.err"
fm_write_meta "$STATE_DIR/tk30.meta" "window=default:wG:pQ" "backend=herdr" "kind=strike"
event_wait_or_sleep 2>> "$TMP/ev.err"
rm -f "$STATE_DIR/tk30.meta"
fm_write_meta "$STATE_DIR/tk31.meta" "window=owned:w1" "backend=tuios" "kind=strike"
event_wait_or_sleep 2>> "$TMP/ev.err"
rm -f "$STATE_DIR/tk31.meta"
fm_write_meta "$STATE_DIR/tk30.meta" "window=default:wG:pQ" "backend=herdr" "kind=strike"
HERDR_OK=0
event_wait_or_sleep 2>> "$TMP/ev.err"
[ -e "$EVENT_RECORD" ] || fail "a herdr key that passed earlier must still degrade visibly after a switch to tuios and back: probes=$PROBE_CALLS"
fm_event_path_record_read "$STATE_DIR" || fail "the degradation record must be well-formed"
[ "$EVENT_PATH_BACKEND" = herdr ] || fail "the degradation must name the herdr path, got '$EVENT_PATH_BACKEND'"
case "$(run_guard)" in
  *'DEGRADED'*) : ;;
  *) fail "a confirmed herdr path degraded after a backend switch must show DEGRADED on the guard surface" ;;
esac
pass "event_wait_or_sleep: confirmation is a bounded set, so switching to another push backend and back keeps a confirmed key degrading visibly"

# --- case 18: a failing capability probe records its own cause ---------------

reset_state
record_live_sentry || fail "could not record a live sentry for the probe-reason case"
PROBE_SHIM="$TMP/probe-shim"
mkdir -p "$PROBE_SHIM"
printf '#!/usr/bin/env bash\nprintf "herdr daemon socket refused probe-diag-5a8\\n" >&2\nexit 1\n' > "$PROBE_SHIM/herdr"
printf '#!/usr/bin/env bash\nprintf "tuios daemon socket refused probe-diag-7c2\\n" >&2\nexit 1\n' > "$PROBE_SHIM/tuios"
printf '#!/usr/bin/env bash\nexit 0\n' > "$PROBE_SHIM/python3"
chmod +x "$PROBE_SHIM/herdr" "$PROBE_SHIM/tuios" "$PROBE_SHIM/python3"
fm_write_meta "$STATE_DIR/tk32.meta" "window=default:wG:pQ" "backend=herdr" "kind=strike"
probe_reason_run() {  # <backend-key> <expected-token>
  rm -f "$EVENT_RECORD"
  PATH="$PROBE_SHIM:$PATH" SQUAD_TUIOS_BIN="$PROBE_SHIM/tuios" \
    SQUAD_BACKEND_HERDR_EVENT_READER="$HERDR_READER_STUB" \
    bash -c '
      . "$1"
      sleep() { :; }
      _event_cap_key=$2
      _event_cap_confirmed=1
      _event_cap_ok=0
      _event_cap_retry_at=0
      EVENT_CAP_FAIL_MAX=1
      EVENT_CAP_RETRY_BASE_SECS=1
      EVENT_CAP_RETRY_MAX_SECS=1
      event_wait_or_sleep
    ' _ "$ROOT/bin/sq-sentry.sh" "$1" 2>>"$TMP/ev.err" || true
  fm_event_path_record_read "$STATE_DIR" || fail "a failing $1 probe on a confirmed path must publish the record"
  case "$EVENT_PATH_REASON" in
    *"$2"*) : ;;
    *) fail "the $1 probe's own cause must be the recorded reason: '$EVENT_PATH_REASON'" ;;
  esac
  case "$(run_guard)" in
    *"$2"*) : ;;
    *) fail "the $1 probe's own cause must reach the guard line: '$(run_guard)'" ;;
  esac
}
: > "$TMP/ev.err"
probe_reason_run herdr:default probe-diag-5a8
rm -f "$STATE_DIR/tk32.meta"
fm_write_meta "$STATE_DIR/tk33.meta" "window=owned:w1" "backend=tuios" "kind=strike"
probe_reason_run tuios:owned probe-diag-7c2
pass "capability probe: a failing herdr or tuios probe records its own first stderr line as the reason and on the guard line"

# --- case 11: a degraded key keeps the unit out of all-clear while its windows live

reset_state
record_live_sentry || fail "could not record a live sentry for the parked-key case"
fm_write_meta "$STATE_DIR/tk51.meta" "window=default:wG:pQ" "backend=herdr" "kind=strike"
EVENT_CAP_FAIL_MAX=1
EVENT_CAP_RETRY_BASE_SECS=60
EVENT_CAP_RETRY_MAX_SECS=60
PARKED_FILE="$STATE_DIR/.event-path-parked"
: > "$TMP/wtcalls"
: > "$TMP/ev.err"
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_events_capable() { return 0; }
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_wait_transition() {
  printf 'WT %s\n' "$1" >> "$TMP/wtcalls"
  if [ "$1" = herdr ]; then printf 'herdr socket refused\n' >&2; return 2; fi
  return 1
}
run_events "$TMP/ev.err" 1
[ -e "$EVENT_RECORD" ] || fail "the parked-key case must first reach the herdr degraded state"

fm_write_meta "$STATE_DIR/tk50.meta" "window=owned:w1" "backend=tuios" "kind=strike"
event_wait_or_sleep 2>> "$TMP/ev.err"
{ [ -e "$PARKED_FILE" ] && grep -q '^herdr:default|' "$PARKED_FILE"; } \
  || fail "a push-target move must park the herdr degradation while its windows remain: $(cat "$PARKED_FILE" 2>/dev/null || echo 'no parked record')"
[ ! -e "$EVENT_RECORD" ] || fail "the active tuios key must not inherit the herdr record: $(cat "$EVENT_RECORD")"
case "$(run_guard)" in
  *'herdr:default event path is disabled'*) : ;;
  *) fail "a parked herdr degradation with live windows must keep the guard DEGRADED: '$(run_guard)'" ;;
esac
grep -q 'CLOSED' "$TMP/ev.err" && fail "a key still holding windows must not be closed: $(cat "$TMP/ev.err")"

rm -f "$STATE_DIR/tk50.meta"
event_wait_or_sleep 2>> "$TMP/ev.err"
[ -e "$EVENT_RECORD" ] || fail "switching back to the still-degraded herdr key must resume its degradation"
[ ! -e "$PARKED_FILE" ] || fail "a resumed key must leave the parked set: $(cat "$PARKED_FILE")"
case "$(run_guard)" in
  *DEGRADED*) : ;;
  *) fail "a resumed herdr degradation must keep the guard DEGRADED" ;;
esac

fm_write_meta "$STATE_DIR/tk50.meta" "window=owned:w1" "backend=tuios" "kind=strike"
event_wait_or_sleep 2>> "$TMP/ev.err"
[ -e "$PARKED_FILE" ] || fail "the herdr degradation must park again when the push target moves"
rm -f "$STATE_DIR/tk50.meta" "$STATE_DIR/tk51.meta"
: > "$TMP/ev.err"
event_wait_or_sleep 2>> "$TMP/ev.err"
grep -q 'CLOSED' "$TMP/ev.err" || fail "a parked key whose windows are gone must close loudly: $(cat "$TMP/ev.err")"
grep -q 'herdr:default' "$TMP/ev.err" || fail "the closing line must name the key: $(cat "$TMP/ev.err")"
[ ! -e "$PARKED_FILE" ] || fail "a closed parked key must be dropped from the set"
[ -z "$(run_guard)" ] || fail "a closed parked key must leave the guard surface silent: '$(run_guard)'"
pass "event_wait_or_sleep: a degraded key stays DEGRADED on the guard while its windows remain after a push-target move, and closes loudly once they are gone"

# --- case 11b: a parked degradation keeps the count that crossed the threshold

reset_state
record_live_sentry || fail "could not record a live sentry for the parked-count case"
EVENT_CAP_FAIL_MAX=3
EVENT_CAP_RETRY_BASE_SECS=60
EVENT_CAP_RETRY_MAX_SECS=60
PARKED_FILE="$STATE_DIR/.event-path-parked"
fm_write_meta "$STATE_DIR/tk52.meta" "window=default:wG:pQ" "backend=herdr" "kind=strike"
fm_event_path_record_write "$STATE_DIR" herdr 3 "daemon socket refused" "$(date +%s)"
fm_event_path_confirmed_write "$STATE_DIR" herdr:default
restart_sentry_memory
: > "$TMP/ev.err"
event_path_restore 2>> "$TMP/ev.err"
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_events_capable() { return 0; }
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_wait_transition() {
  if [ "$1" = herdr ]; then printf 'herdr socket refused\n' >&2; return 2; fi
  return 1
}
run_events "$TMP/ev.err" 1
fm_write_meta "$STATE_DIR/tk50.meta" "window=owned:w1" "backend=tuios" "kind=strike"
event_wait_or_sleep 2>> "$TMP/ev.err"
{ [ -e "$PARKED_FILE" ] && grep -q '^herdr:default|3|' "$PARKED_FILE"; } \
  || fail "a parked degradation must keep the threshold count, not the running count: $(cat "$PARKED_FILE" 2>/dev/null || echo 'no parked record')"
pass "event_wait_or_sleep: a parked degradation keeps the count that crossed the threshold after a passed re-probe"

# --- case 14: a restart keys the inherited degradation by the record's backend

reset_state
record_live_sentry || fail "could not record a live sentry for the restart-backend case"
fm_event_path_record_write "$STATE_DIR" herdr 3 "daemon socket refused" "$(date +%s)"
fm_event_path_confirmed_write "$STATE_DIR" herdr:s1
fm_event_path_confirmed_write "$STATE_DIR" tuios:s2
restart_sentry_memory
: > "$TMP/ev.err"
event_path_restore 2>> "$TMP/ev.err"
[ "$_event_cap_key" = herdr:s1 ] || fail "a restart must key the inherited herdr degradation by its own confirmed key, got '$_event_cap_key'"
[ -e "$EVENT_RECORD" ] || fail "a restart with a confirmed herdr key must keep the herdr record"
grep -q '^backend=herdr$' "$EVENT_RECORD" || fail "the carried record must still name herdr: $(cat "$EVENT_RECORD")"
grep -q 'CLOSED' "$TMP/ev.err" && fail "a restart with a confirmed herdr key must not close the degradation: $(cat "$TMP/ev.err")"

reset_state
record_live_sentry || fail "could not record a live sentry for the restart-no-key case"
fm_event_path_record_write "$STATE_DIR" herdr 3 "daemon socket refused" "$(date +%s)"
fm_event_path_confirmed_write "$STATE_DIR" tuios:s2
restart_sentry_memory
: > "$TMP/ev.err"
event_path_restore 2>> "$TMP/ev.err"
[ ! -e "$EVENT_RECORD" ] || fail "a restart with no confirmed herdr key must clear the inherited herdr record: $(cat "$EVENT_RECORD")"
grep -q 'CLOSED' "$TMP/ev.err" || fail "a restart with no confirmed herdr key must close loudly: $(cat "$TMP/ev.err")"
grep -q 'herdr' "$TMP/ev.err" || fail "the closing line must name the herdr backend: $(cat "$TMP/ev.err")"
[ "$_event_cap_key" = "" ] || fail "a restart with no confirmed herdr key must not adopt tuios:s2, got '$_event_cap_key'"
pass "event_path_restore: a restarted sentry keys the inherited degradation by the record's own backend, and closes it when that backend has no confirmed key"

# --- case 15: a restart restores the degradation to the key that degraded ----

reset_state
record_live_sentry || fail "could not record a live sentry for the restart-degraded-key case"
fm_write_meta "$STATE_DIR/tk60.meta" "window=s2:wG:pQ" "backend=herdr" "kind=strike"
# shellcheck disable=SC2034 # Read by the sentry sourced into this shell.
EVENT_CAP_FAIL_MAX=1
# shellcheck disable=SC2034 # Read by the sentry sourced into this shell.
EVENT_CAP_RETRY_BASE_SECS=1
EVENT_CAP_RETRY_MAX_SECS=1
PROBE_OK=1
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_events_capable() { PROBE_CALLS=$((PROBE_CALLS + 1)); [ "$PROBE_OK" = 1 ]; }
# shellcheck disable=SC2329 # Runtime overrides called by the isolated sentry.
fm_backend_wait_transition() { printf 'herdr socket refused\n' >&2; return 2; }
: > "$TMP/ev.err"
run_events "$TMP/ev.err" 1
fm_event_path_record_read "$STATE_DIR" || fail "the herdr:s2 reader failure must publish the record"
[ "$EVENT_PATH_KEY" = herdr:s2 ] || fail "the record must name the degraded backend:session, got '$EVENT_PATH_KEY'"
fm_event_path_confirmed_write "$STATE_DIR" herdr:s1
restart_sentry_memory
: > "$TMP/ev.err"
event_path_restore 2>> "$TMP/ev.err"
[ "$_event_cap_key" = herdr:s2 ] || fail "a restart must restore the degradation to the key that degraded (herdr:s2), got '$_event_cap_key'"
PROBE_OK=0
event_wait_or_sleep 2>> "$TMP/ev.err"
grep -q 'CLOSED' "$TMP/ev.err" && fail "a restart over a still-dead herdr:s2 path must not close it: $(cat "$TMP/ev.err")"
[ -e "$EVENT_RECORD" ] || fail "a restart over a still-dead herdr:s2 path must keep its record"
case "$(run_guard)" in
  *'the herdr event path is disabled'*) : ;;
  *) fail "a restart over a still-dead herdr:s2 path must keep the guard DEGRADED: '$(run_guard)'" ;;
esac
pass "event_path_restore: a restart restores the degradation to the backend:session that degraded, not the most recently confirmed one"

echo "# sq-supervision-events.test.sh: all assertions passed"
