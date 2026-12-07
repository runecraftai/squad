#!/usr/bin/env bash
# tests/sq-progstatus.test.sh - behavior tests for the TUIOS Program Status
# Protocol helper (bin/sq-progstatus-lib.sh) and for the two Squad operations it
# reports on, teardown and PR merge.
#
# The protocol is a wire format, so every helper assertion compares the exact
# bytes a terminal received against the sequence the reference emitter produces
# (`tuios status --stdout`), and nothing here asserts source text.
# The helper is driven through a real pseudo-terminal, because /dev/tty is its
# only channel and a fake would not prove the channel exists.
#
# Matrix:
#   (a) working, done and error emit the exact protocol bytes
#   (b) --kind and --id are placed where the reference emitter places them
#   (c) nothing reaches stdout or stderr in any case, even on a bare PATH
#   (d) outside TUIOS (no TUIOS_SESSION) nothing is written at all
#   (e) a report over a protocol limit is dropped whole, never truncated
#   (f) a value the protocol refuses drops the whole report
#   (g) the caller's own output and exit code are untouched, under set -eu
#   (h) with no writable /dev/tty the helper is silent
#   (i) sq-teardown.sh reports working then one terminal state, exit preserved
#   (j) sq-pr-merge.sh reports working then one terminal state, exit preserved
#   (k) a run killed by SIGTERM reports error, never done, exit code preserved
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

LIB="$ROOT/bin/sq-progstatus-lib.sh"
TEARDOWN="$ROOT/bin/sq-teardown.sh"
PR_MERGE="$ROOT/bin/sq-pr-merge.sh"
TMP_ROOT=$(fm_test_tmproot sq-progstatus-tests)

OSC=$'\033]7501;'
ST=$'\033\\'

# run_pty <command...>: run one command with a real controlling terminal, so
# /dev/tty is a device instead of absent. Prints what the terminal received.
run_pty() {
  local quoted
  if script -qec true /dev/null >/dev/null 2>&1; then
    quoted=$(printf '%q ' "$@")
    script -qec "$quoted" /dev/null
  elif script -q /dev/null true >/dev/null 2>&1; then
    script -q /dev/null "$@"
  else
    return 127
  fi
}

# run_without_tty <command...>: run one command in a session of its own, so it
# has no controlling terminal and cannot open /dev/tty at all. Prints what the
# terminal received. Returns 127 where the platform has no way to start a new
# session (macOS ships no setsid); the no-terminal case is then not exercisable.
run_without_tty() {
  command -v setsid >/dev/null 2>&1 || return 127
  run_pty setsid -w "$@"
}

# write_driver <path>: start a caller script that exercises the helper.
write_driver() {
  local path=$1
  cat > "$path" <<DRIVER
#!/usr/bin/env bash
# shellcheck source=bin/sq-progstatus-lib.sh
. "$LIB"
DRIVER
  chmod +x "$path"
}

# --- (a) exact protocol bytes ------------------------------------------------

D="$TMP_ROOT/exact"
mkdir -p "$D"
DRIVER="$D/driver.sh"
write_driver "$DRIVER"
cat >> "$DRIVER" <<'DRIVER'
export TUIOS_SESSION=squad
fm_progstatus working build 'Compiling' --progress 40
fm_progstatus 'done' build 'Built'
fm_progstatus error build 'Linker failed'
DRIVER
GOT=$(run_pty bash "$DRIVER") || fail "the pseudo-terminal driver could not run"
EXPECTED="${OSC}state=working:progress=40:app=build:msg=Q29tcGlsaW5n${ST}"
EXPECTED+="${OSC}state=done:app=build:msg=QnVpbHQ=${ST}"
EXPECTED+="${OSC}state=error:app=build:msg=TGlua2VyIGZhaWxlZA==${ST}"
[ "$GOT" = "$EXPECTED" ] || fail "emitted bytes differ from the protocol sequence: got [$GOT] want [$EXPECTED]"
pass "working, done and error emit the exact OSC 7501 sequence, msg base64 only"

# --- (b) child record and blocked kind --------------------------------------

D="$TMP_ROOT/record"
mkdir -p "$D"
DRIVER="$D/driver.sh"
write_driver "$DRIVER"
cat >> "$DRIVER" <<'DRIVER'
export TUIOS_SESSION=squad
fm_progstatus blocked build 'Which' --kind question
fm_progstatus working hc-lab 'Running 40' --id tests
fm_progstatus working hc-lab 'Deploying' --id eu/west --progress 5 --kind ''
DRIVER
GOT=$(run_pty bash "$DRIVER") || fail "the pseudo-terminal driver could not run"
EXPECTED="${OSC}state=blocked:kind=question:app=build:msg=V2hpY2g=${ST}"
EXPECTED+="${OSC}state=working:id=tests:app=hc-lab:msg=UnVubmluZyA0MA==${ST}"
EXPECTED+="${OSC}state=working:id=eu/west:progress=5:app=hc-lab:msg=RGVwbG95aW5n${ST}"
[ "$GOT" = "$EXPECTED" ] || fail "id/kind placement differs from the reference emitter: got [$GOT] want [$EXPECTED]"
pass "--kind and --id sit where the reference emitter puts them"

# --- (c) and (g) stdout, stderr and the caller's own exit code are untouched --

D="$TMP_ROOT/caller"
mkdir -p "$D"
DRIVER="$D/driver.sh"
OUT="$D/out.txt"
ERR="$D/err.txt"
write_driver "$DRIVER"
cat >> "$DRIVER" <<DRIVER
exec >"$OUT" 2>"$ERR"
set -euo pipefail
export TUIOS_SESSION=squad
fm_progstatus working build 'Compiling'
printf 'caller line\n'
exit 7
DRIVER
run_pty bash "$DRIVER" >/dev/null
RC=$?
[ "$RC" -eq 7 ] || fail "the caller's exit code changed: got $RC want 7"
[ "$(cat "$OUT")" = "caller line" ] || fail "the helper wrote to the caller's stdout: [$(cat "$OUT")]"
[ -s "$ERR" ] && fail "the helper wrote to the caller's stderr: [$(cat "$ERR")]"
pass "stdout, stderr and the caller's exit code are untouched under set -eu"

# A bare PATH is where the pipeline's own tools are missing, so their absence
# must not leak a shell diagnostic onto the caller's stderr.
D="$TMP_ROOT/bare-path"
mkdir -p "$D"
DRIVER="$D/driver.sh"
OUT="$D/out.txt"
ERR="$D/err.txt"
write_driver "$DRIVER"
cat >> "$DRIVER" <<DRIVER
exec >"$OUT" 2>"$ERR"
set -euo pipefail
export TUIOS_SESSION=squad
export PATH=/nonexistent
fm_progstatus working build 'Compiling'
printf 'caller line\n'
DRIVER
GOT=$(run_pty bash "$DRIVER") || fail "the helper failed a caller whose PATH lacks base64 and tr"
[ -z "$GOT" ] || fail "a report was emitted without base64 and tr: [$GOT]"
[ "$(cat "$OUT")" = "caller line" ] || fail "the helper wrote to stdout on a bare PATH: [$(cat "$OUT")]"
[ -s "$ERR" ] && fail "a missing base64 or tr leaked a diagnostic to stderr: [$(cat "$ERR")]"
pass "a PATH without base64 or tr drops the report silently"

# --- (d) outside TUIOS ------------------------------------------------------

D="$TMP_ROOT/outside"
mkdir -p "$D"
DRIVER="$D/driver.sh"
write_driver "$DRIVER"
cat >> "$DRIVER" <<'DRIVER'
unset TUIOS_SESSION
fm_progstatus working build 'Compiling'
fm_progstatus 'done' build 'Built'
DRIVER
GOT=$(run_pty bash "$DRIVER") || fail "the pseudo-terminal driver could not run"
[ -z "$GOT" ] || fail "a report was written outside a TUIOS pane: [$GOT]"
pass "outside TUIOS nothing is written at all"

# --- (e) an over-limit report is dropped whole ------------------------------

D="$TMP_ROOT/oversize"
mkdir -p "$D"
DRIVER="$D/driver.sh"
write_driver "$DRIVER"
cat >> "$DRIVER" <<'DRIVER'
export TUIOS_SESSION=squad
big=$(head -c 2049 /dev/zero | tr '\0' 'a')
fm_progstatus working build "$big"
long_id=$(printf 'a%.0s' {1..33})
fm_progstatus working build 'short' --id "$long_id"
deep_id='a/b/c/d/e/f/g/h/i'
fm_progstatus working build 'short' --id "$deep_id"
fm_progstatus working "$(printf 'a%.0s' {1..33})" 'short'
fm_progstatus working build 'Compiling'
DRIVER
GOT=$(run_pty bash "$DRIVER") || fail "the pseudo-terminal driver could not run"
EXPECTED="${OSC}state=working:app=build:msg=Q29tcGlsaW5n${ST}"
[ "$GOT" = "$EXPECTED" ] || fail "an over-limit report was not dropped whole: got [$GOT]"
pass "over-limit msg, id and app reports are dropped whole, never truncated"

# --- (f) values the protocol refuses ---------------------------------------

D="$TMP_ROOT/refused"
mkdir -p "$D"
DRIVER="$D/driver.sh"
write_driver "$DRIVER"
cat >> "$DRIVER" <<'DRIVER'
export TUIOS_SESSION=squad
fm_progstatus bogus build 'x'
fm_progstatus 'done' build 'x' --kind question
fm_progstatus blocked build 'x' --kind approval
fm_progstatus working build 'x' --progress 101
fm_progstatus working build 'x' --progress forty
fm_progstatus working 'build/x' 'x'
fm_progstatus working build 'x' --id '/lead'
fm_progstatus working build 'x' --id 'trail/'
fm_progstatus working
fm_progstatus working build 'x' --progress
DRIVER
GOT=$(run_pty bash "$DRIVER") || fail "the pseudo-terminal driver could not run"
[ -z "$GOT" ] || fail "a refused value still emitted a report: [$GOT]"
pass "a refused state, kind, progress, app, id or arity emits nothing"

# --- (h) no writable /dev/tty --------------------------------------------

D="$TMP_ROOT/notty"
mkdir -p "$D"
DRIVER="$D/driver.sh"
OUT="$D/out.txt"
ERR="$D/err.txt"
write_driver "$DRIVER"
cat >> "$DRIVER" <<DRIVER
exec >"$OUT" 2>"$ERR"
set -euo pipefail
export TUIOS_SESSION=squad
fm_progstatus working build 'Compiling'
printf 'caller line\n'
DRIVER
GOT=$(run_without_tty bash "$DRIVER")
RC=$?
if [ "$RC" -eq 127 ]; then
  pass "no setsid on this platform, so the no-writable /dev/tty case is skipped"
else
  [ "$RC" -eq 0 ] || fail "the helper failed a caller that has no terminal (exit $RC)"
  [ -z "$GOT" ] || fail "the helper wrote to a terminal it cannot open: [$GOT]"
  [ "$(cat "$OUT")" = "caller line" ] || fail "the helper wrote to stdout without a terminal: [$(cat "$OUT")]"
  [ -s "$ERR" ] && fail "the helper wrote to stderr without a terminal: [$(cat "$ERR")]"
  pass "with no writable /dev/tty the helper is silent and the caller still succeeds"
fi

# --- (i) sq-teardown.sh terminal reports ------------------------------------

# write_teardown_driver <path> <base> <out> <err>: a caller that tears a task
# down inside a pty. Its own stdout and stderr go to files, so the terminal
# receives only what the helper writes to /dev/tty.
write_teardown_driver() {
  local path=$1 base=$2 out=$3 err=$4
  cat > "$path" <<DRIVER
#!/usr/bin/env bash
export TUIOS_SESSION=squad
export SQUAD_BASE="$base"
export SQUAD_STATE_OVERRIDE="$base/state"
export SQUAD_DATA_OVERRIDE="$base/data"
export SQUAD_CONFIG_OVERRIDE="$base/config"
exec >"$out" 2>"$err"
exec "$TEARDOWN" "\$1"
DRIVER
  chmod +x "$path"
}

D="$TMP_ROOT/teardown-fail"
BASE="$D/base"
mkdir -p "$BASE/state" "$BASE/data" "$BASE/config"
: > "$BASE/data/backlog.md"
DRIVER="$D/driver.sh"
OUT="$D/out.txt"
ERR="$D/err.txt"
write_teardown_driver "$DRIVER" "$BASE" "$OUT" "$ERR"
GOT=$(run_pty bash "$DRIVER" task-gone) && fail "teardown of a task with no metadata must fail"
RC=$?
[ "$RC" -eq 1 ] || fail "teardown exit code changed: got $RC want 1"
EXPECTED="${OSC}state=working:id=task-gone:app=sq-teardown:msg=dGVhcmluZyBkb3duIHRhc2stZ29uZQ==${ST}"
EXPECTED+="${OSC}state=error:id=task-gone:app=sq-teardown:msg=dGVhcmRvd24gdGFzay1nb25lIGZhaWxlZCAoZXhpdCAxKQ==${ST}"
[ "$GOT" = "$EXPECTED" ] || fail "teardown did not report working then exactly one error: [$GOT]"
grep -q 'no meta for task task-gone' "$ERR" \
  || fail "teardown's own diagnostic did not reach its stderr: [$(cat "$ERR")]"
pass "teardown reports working then one error state and keeps its exit code"

# --- (j) sq-pr-merge.sh terminal reports ------------------------------------

# write_merge_driver <path> <case-dir> <out> <err>: a caller that merges a task
# PR inside a pty. Its own stdout and stderr go to files, so the terminal
# receives only what the helper writes to /dev/tty.
write_merge_driver() {
  local path=$1 case_dir=$2 out=$3 err=$4
  cat > "$path" <<DRIVER
#!/usr/bin/env bash
export TUIOS_SESSION=squad
export PATH="$case_dir/fakebin:\$PATH"
export SQUAD_ROOT_OVERRIDE="$ROOT"
export SQUAD_STATE_OVERRIDE="$case_dir/state"
export SQUAD_DATA_OVERRIDE="$case_dir/data"
export SQUAD_TEARDOWN_BIN="$case_dir/fakebin/sq-teardown"
export SQUAD_PR_MERGE_CONFIRM_ATTEMPTS=1
export SQUAD_PR_MERGE_CONFIRM_DELAY=0
exec >"$out" 2>"$err"
exec "$PR_MERGE" "\$1" "\$2"
DRIVER
  chmod +x "$path"
}

# make_merge_case <name> <head-sha>: a state dir with one task meta and the
# sq-gh and gh mocks a merge plus its confirmation read need.
make_merge_case() {
  local name=$1 head=$2 case_dir
  case_dir="$TMP_ROOT/$name"
  mkdir -p "$case_dir/state" "$case_dir/data" "$case_dir/fakebin"
  : > "$case_dir/data/backlog.md"
  printf 'window=sq-task-x1\nworktree=%s/wt\nproject=%s/project\nkind=strike\nmode=drill\npr_head=%s\n' \
    "$case_dir" "$case_dir" "$head" > "$case_dir/state/task-x1.meta"
  cat > "$case_dir/fakebin/sq-gh" <<'SH'
#!/usr/bin/env bash
printf 'merged:\n  status: landed\n'
exit 0
SH
  cat > "$case_dir/fakebin/gh" <<SH
#!/usr/bin/env bash
case "\${1:-} \${2:-}" in
  "pr view")
    case " \$* " in
      *headRefOid*) printf '%s\n' '$head' ; exit 0 ;;
    esac
    ;;
esac
exit 0
SH
  cat > "$case_dir/fakebin/sq-teardown" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$case_dir/fakebin/sq-gh" "$case_dir/fakebin/gh" "$case_dir/fakebin/sq-teardown"
}

CASE="$TMP_ROOT/merge-fail"
mkdir -p "$CASE/state" "$CASE/data" "$CASE/fakebin"
: > "$CASE/data/backlog.md"
DRIVER="$CASE/driver.sh"
OUT="$CASE/out.txt"
ERR="$CASE/err.txt"
write_merge_driver "$DRIVER" "$CASE" "$OUT" "$ERR"
GOT=$(run_pty bash "$DRIVER" task-gone https://github.com/o/r/pull/7) && fail "a merge with no task metadata must fail"
RC=$?
[ "$RC" -eq 1 ] || fail "merge exit code changed: got $RC want 1"
EXPECTED="${OSC}state=working:id=task-gone:app=sq-pr-merge:msg=bWVyZ2luZyBQUiAjNw==${ST}"
EXPECTED+="${OSC}state=error:id=task-gone:app=sq-pr-merge:msg=UFIgIzcgbWVyZ2UgZmFpbGVkIChleGl0IDEp${ST}"
[ "$GOT" = "$EXPECTED" ] || fail "merge did not report working then exactly one error: [$GOT]"
pass "a refused merge reports working then one error state and keeps its exit code"

make_merge_case merge-ok 1313131313131313131313131313131313131313
CASE="$TMP_ROOT/merge-ok"
DRIVER="$CASE/driver.sh"
OUT="$CASE/out.txt"
ERR="$CASE/err.txt"
write_merge_driver "$DRIVER" "$CASE" "$OUT" "$ERR"
GOT=$(run_pty bash "$DRIVER" task-x1 https://github.com/o/r/pull/7) \
  || fail "a confirmed merge must succeed: [$(cat "$ERR")]"
EXPECTED="${OSC}state=working:id=task-x1:app=sq-pr-merge:msg=bWVyZ2luZyBQUiAjNw==${ST}"
EXPECTED+="${OSC}state=done:id=task-x1:app=sq-pr-merge:msg=UFIgIzcgbWVyZ2Vk${ST}"
[ "$GOT" = "$EXPECTED" ] || fail "a confirmed merge did not report working then exactly one done: [$GOT]"
pass "a confirmed merge reports working then one done state"

# --- (k) an interrupted run never reports done ------------------------------

# SIGTERM mid-operation leaves the EXIT trap with a zero status even though the
# work never finished, so the terminal report must still be an error. The merge
# mock signals the merge process itself, which is exactly the shape of a Ctrl-C
# or a supervisor's SIGTERM arriving while a foreground command runs.
CASE="$TMP_ROOT/merge-interrupted"
mkdir -p "$CASE/state" "$CASE/data" "$CASE/fakebin"
: > "$CASE/data/backlog.md"
printf 'window=sq-task-x1\nworktree=%s/wt\nproject=%s/project\nkind=strike\nmode=drill\npr_head=1313131313131313131313131313131313131313\n' \
  "$CASE" "$CASE" > "$CASE/state/task-x1.meta"
cat > "$CASE/fakebin/sq-gh" <<'SH'
#!/usr/bin/env bash
printf 'merged:\n  status: landed\n'
pid=$PPID
for _ in 1 2 3 4 5; do
  case "$(ps -o args= -p "$pid" 2>/dev/null || true)" in
    *sq-pr-merge.sh*) kill -TERM "$pid"; break ;;
  esac
  pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
  [ -n "$pid" ] || break
done
sleep 1
exit 0
SH
cat > "$CASE/fakebin/gh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
cat > "$CASE/fakebin/sq-teardown" <<'SH'
#!/usr/bin/env bash
exit 0
SH
chmod +x "$CASE/fakebin/sq-gh" "$CASE/fakebin/gh" "$CASE/fakebin/sq-teardown"
DRIVER="$CASE/driver.sh"
OUT="$CASE/out.txt"
ERR="$CASE/err.txt"
write_merge_driver "$DRIVER" "$CASE" "$OUT" "$ERR"
GOT=$(run_pty bash "$DRIVER" task-x1 https://github.com/o/r/pull/7)
RC=$?
[ "$RC" -eq 143 ] || fail "an interrupted merge changed the exit code: got $RC want 143"
EXPECTED="${OSC}state=working:id=task-x1:app=sq-pr-merge:msg=bWVyZ2luZyBQUiAjNw==${ST}"
EXPECTED+="${OSC}state=error:id=task-x1:app=sq-pr-merge:msg=UFIgIzcgbWVyZ2UgaW50ZXJydXB0ZWQ=${ST}"
[ "$GOT" = "$EXPECTED" ] || fail "an interrupted merge did not report working then exactly one error: [$GOT]"
pass "an interrupted merge reports error, never done, and keeps its exit code"

echo "# sq-progstatus.test.sh: all assertions passed"
