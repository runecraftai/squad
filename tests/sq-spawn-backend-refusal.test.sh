#!/usr/bin/env bash
# Regression coverage for the silent backend substitution behind
# squad-backend-divergence-silent, and for the starved workspace that made the
# configured backend refuse in the first place.
#
# The reported failure: config/backend named TUIOS, TUIOS refused because
# delivered-but-unmerged tasks still held every workspace, and eight consecutive
# dispatches quietly ran on --backend tmux. The commander opened TUIOS and found
# no missions at all.
#
# Two contracts are proven end to end here, through the real bin/sq-spawn.sh:
#   1. A refused configured backend STOPS the dispatch, records the refusal
#      (backend, refusal text, next action) under state/.backend-refusal, and
#      every later dispatch of the base refuses any other backend while that
#      record stands - so neither an automatic retry nor a hand-passed
#      --backend can take the refused backend's place.
#   2. A workspace held by a delivered, unmerged task does not starve the
#      configured backend: the dispatch waits in that backend's own queue, and
#      only refuses once that queue's wait budget is spent - never by moving the
#      mission to another backend.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SPAWN="$ROOT/bin/sq-spawn.sh"
TMP_ROOT=$(fm_test_tmproot sq-spawn-backend-refusal)
command -v jq >/dev/null 2>&1 || { echo 'skip: jq not found'; exit 0; }
WINDOW_ID=w-opaque-task

# build_fakebin <case-dir>: a fake TUIOS that models held workspaces and a fake
# tmux that models the substituting backend, so "the mission went elsewhere" is
# observable as an actual tmux invocation.
build_fakebin() {
  local case_dir=$1 fakebin
  fakebin=$(fm_fakebin "$case_dir/fake")
  cat > "$fakebin/fob" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${SQUAD_FAKE_FOB_LOG:?}"
case "${1:-}" in
  get)
    case " $* " in
      *" --lease "*) printf '%s\n' "${SQUAD_FAKE_FOB_LEASE:?}" ;;
      *) printf 'Entered worktree at %s\n' "${SQUAD_FAKE_FOB_LEASE:?}" ;;
    esac
    ;;
esac
exit 0
SH
  cat > "$fakebin/tuios" <<'SH'
#!/usr/bin/env bash
set -u
printf '%s\n' "$*" >> "${SQUAD_FAKE_TUIOS_LOG:?}"
held=$(cat "${SQUAD_FAKE_TUIOS_HELDFILE:?}" 2>/dev/null || printf '')
created=$(cat "${SQUAD_FAKE_TUIOS_WORKSPACEFILE:?}" 2>/dev/null || printf '')
held_list() {
  local ws
  for ws in $held; do printf '%s\n' "$ws"; done
}
case "${1:-}" in
  --version) printf 'tuios version 0.8.0\n' ;;
  session-info) printf '{"name":"owned","success":true}\n' ;;
  list-verbs)
    printf '%s\n' '{"version":1,"daemon_version":"0.8.0","success":true,"verbs":[
      {"verb":"capture-pane","params":[{"name":"session"},{"name":"window"}]},
      {"verb":"close-window","params":[{"name":"session"},{"name":"window"}]},
      {"verb":"get-agent-state","params":[{"name":"session"},{"name":"window"}]},
      {"verb":"get-window","params":[{"name":"session"},{"name":"window"}]},
      {"verb":"list-agents","params":[{"name":"session"},{"name":"all"}]},
      {"verb":"list-queued","params":[{"name":"session"},{"name":"window"}]},
      {"verb":"list-windows","params":[{"name":"session"}]},
      {"verb":"list-workspaces","params":[{"name":"session"}]},
      {"verb":"set-workspace-name","params":[{"name":"session"},{"name":"workspace"},{"name":"name"}]},
      {"verb":"new-window","params":[{"name":"session"},{"name":"name"},{"name":"cwd"},{"name":"focus"},{"name":"workspace"}]},
      {"verb":"peek-prompt","params":[{"name":"session"},{"name":"window"}]},
      {"verb":"queue-prompt","params":[{"name":"session"},{"name":"window"},{"name":"text"}]},
      {"verb":"resume-agent","params":[{"name":"session"},{"name":"window"}]},
      {"verb":"send-keys","params":[{"name":"session"},{"name":"window"}]},
      {"verb":"send-text","params":[{"name":"session"},{"name":"window"}]}]}'
    ;;
  list-attention) printf '{"boot_id":"boot-test","success":true,"items":[]}\n' ;;
  list-workspaces)
    # Deliver one held workspace after SQUAD_FAKE_TUIOS_FREE_AFTER inventory
    # reads, standing in for the merge-plus-cleanup that actually releases a
    # delivered task's workspace.
    reads=$(($(cat "${SQUAD_FAKE_TUIOS_READSFILE:?}" 2>/dev/null || printf 0) + 1))
    printf '%s' "$reads" > "${SQUAD_FAKE_TUIOS_READSFILE:?}"
    free_after=${SQUAD_FAKE_TUIOS_FREE_AFTER:-0}
    if [ "$free_after" -gt 0 ] && [ "$reads" -ge "$free_after" ] && [ -n "$held" ]; then
      held=$(printf '%s\n' $held | tail -n +2 | tr '\n' ' ')
      printf '%s' "$held" > "${SQUAD_FAKE_TUIOS_HELDFILE:?}"
    fi
    rows=()
    # Only SQUAD_FAKE_TUIOS_WORKSPACE_COUNT workspaces exist in this session, so
    # a session whose every workspace is held really has none to offer.
    for workspace in $(seq 1 "${SQUAD_FAKE_TUIOS_WORKSPACE_COUNT:-3}"); do
      name= count=0
      case " $held " in
        *" $workspace "*) name="sq-delivered-$workspace" count=1 ;;
      esac
      if [ "$created" = "$workspace" ]; then
        name=$(cat "${SQUAD_FAKE_TUIOS_WORKSPACENAMEFILE:?}" 2>/dev/null || printf '')
        count=1
      fi
      rows+=("$(jq -cn --argjson ws "$workspace" --arg name "$name" --argjson count "$count" '{workspace:$ws,name:$name,window_count:$count}')")
    done
    printf '{"workspaces":[%s],"success":true}\n' "$(IFS=,; echo "${rows[*]}")"
    ;;
  set-workspace-name)
    shift
    [ "${1:-}" = --session ] && shift 2
    printf '%s\n' "${1:-}" > "${SQUAD_FAKE_TUIOS_WORKSPACEFILE:?}"
    printf '%s\n' "${2:-}" > "${SQUAD_FAKE_TUIOS_WORKSPACENAMEFILE:?}"
    ;;
  list-windows)
    if [ "${SQUAD_FAKE_TUIOS_FAIL_AFTER_AGENT:-0}" = 1 ] \
       && [ "$(tail -n 2 "${SQUAD_FAKE_TUIOS_LOG:?}" | head -n 1 | cut -d' ' -f1)" = list-agents ]; then
      exit 1
    fi
    rows=()
    for ws in $(held_list); do
      rows+=("$(jq -cn --arg id "w-held-$ws" --arg name "sq-delivered-$ws" --argjson ws "$ws" '{window_id:$id,custom_name:$name,workspace:$ws}')")
    done
    if [ -f "${SQUAD_FAKE_TUIOS_WINDOWFILE:?}" ]; then
      cwd=$(cat "${SQUAD_FAKE_TUIOS_CWDFILE:?}" 2>/dev/null || printf '%s' "${SQUAD_FAKE_TUIOS_PROJECT:?}")
      rows+=("$(jq -cn --arg id "${SQUAD_FAKE_TUIOS_ID:?}" --arg name "${SQUAD_FAKE_TUIOS_LABEL:-}" --argjson ws "$created" --arg cwd "$cwd" '{window_id:$id,custom_name:$name,workspace:$ws,cwd:$cwd}')")
    fi
    printf '{"windows":[%s],"success":true}\n' "$(IFS=,; echo "${rows[*]}")"
    ;;
  new-window)
    shift
    label=$1
    shift
    workspace=
    while [ "$#" -gt 0 ]; do
      if [ "$1" = --workspace ]; then workspace=$2; shift 2; else shift; fi
    done
    if [ "${SQUAD_FAKE_TUIOS_HANG_CREATE:-0}" = 1 ]; then
      printf '%s\n' "$$" > "${SQUAD_FAKE_TUIOS_PIDFILE:?}"
      exec sleep 60
    fi
    if [ -n "${SQUAD_FAKE_TUIOS_NEW_WINDOW_ERR:-}" ]; then
      printf '%s\n' "$SQUAD_FAKE_TUIOS_NEW_WINDOW_ERR" >&2
    fi
    if [ -n "${SQUAD_FAKE_TUIOS_NEW_WINDOW_RC:-}" ]; then
      exit "$SQUAD_FAKE_TUIOS_NEW_WINDOW_RC"
    fi
    printf '%s\n' "$workspace" > "${SQUAD_FAKE_TUIOS_WORKSPACEFILE:?}"
    printf '%s\n' "${SQUAD_FAKE_TUIOS_LABEL:-$label}" > "${SQUAD_FAKE_TUIOS_WORKSPACENAMEFILE:?}"
    printf '%s\n' "${SQUAD_FAKE_TUIOS_ID:?}"
    : > "${SQUAD_FAKE_TUIOS_WINDOWFILE:?}"
    printf '%s\n' "${SQUAD_FAKE_TUIOS_PROJECT:?}" > "${SQUAD_FAKE_TUIOS_CWDFILE:?}"
    ;;
  get-window)
    printf '{"window":{"id":"%s","custom_name":"%s","cwd":"%s"},"success":true}\n' \
      "${SQUAD_FAKE_TUIOS_ID:?}" "${SQUAD_FAKE_TUIOS_LABEL:-}" \
      "$(cat "${SQUAD_FAKE_TUIOS_CWDFILE:?}" 2>/dev/null || printf '%s' "${SQUAD_FAKE_TUIOS_PROJECT:?}")"
    ;;
  list-agents)
    if [ "${SQUAD_FAKE_TUIOS_AGENT_DONE:-0}" = 1 ]; then
      printf '{"agents":[{"window_id":"%s","state":"done","foreground":"","harness_id":"codex","confidence":"certain"}],"success":true}\n' \
        "${SQUAD_FAKE_TUIOS_ID:?}"
    else
      printf '{"agents":[{"window_id":"%s","state":"working","foreground":"codex","harness_id":"codex","confidence":"certain"}],"success":true}\n' \
        "${SQUAD_FAKE_TUIOS_ID:?}"
    fi
    ;;
  send-text)
    payload=${*: -1}
    case "$payload" in
      "cd -- "*) printf '%s\n' "${payload#cd -- }" | tr -d "'" > "${SQUAD_FAKE_TUIOS_CWDFILE:?}" ;;
    esac
    ;;
  run-command)
    [ "${4:-}" != CloseWindow ] || rm -f "${SQUAD_FAKE_TUIOS_WINDOWFILE:?}"
    printf '{"message":"command executed","success":true}\n'
    ;;
  *) : ;;
esac
exit 0
SH
  # The substituting backend: every invocation is recorded, so "the mission went
  # to another backend" is a countable fact rather than an inference.
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${SQUAD_FAKE_TMUX_LOG:?}"
[ "${SQUAD_FAKE_TMUX_FAIL:-0}" = 1 ] && exit 1
case "$*" in
  list-windows*) [ -f "${SQUAD_FAKE_TMUX_WINDOWS:-/nonexistent}" ] && cat "$SQUAD_FAKE_TMUX_WINDOWS" ;;
  *"#{pane_current_path}"*) printf '%s\n' "${SQUAD_FAKE_PANE_PATH:?}" ;;
  *"#{session_name}:#{window_name}"*) printf 'Squad:sq-%s\n' "${SQUAD_FAKE_TASK:?}" ;;
  *"#{window_id}"*) printf '%s\n' '@1' ;;
  *"#{pane_id}"*) printf '%s\n' '%1' ;;
  display-message*) printf 'Squad\n' ;;
esac
exit 0
SH
  chmod +x "$fakebin/fob" "$fakebin/tuios" "$fakebin/tmux"
  fm_fake_exit0 "$fakebin" drill notify-send
  printf '%s\n' "$fakebin"
}

# make_case <name> <id> <held-workspaces>: a base whose config/backend is tuios,
# whose preferred TUIOS workspace is 2, and whose only workspaces are held by
# delivered-but-unmerged tasks.
make_case() {
  local name=$1 id=$2 held=$3 case_dir home proj wt fakebin
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/wt"
  mkdir -p "$home/data/$id" "$home/projects" "$home/state" "$home/config" "$case_dir/runtime" "$case_dir/tmp"
  printf 'tuios\n' > "$home/config/backend"
  printf '2\n' > "$home/config/tuios-workspace"
  printf 'codex\n' > "$home/config/crew-harness"
  printf 'brief for %s\necho done >> %s.status\n' "$id" "$id" > "$home/data/$id/brief.md"
  touch "$home/state/.last-sentry-beat"
  printf '%s\n' "$held" > "$case_dir/held"
  printf '0' > "$case_dir/reads"
  printf '%s\n' "$proj" > "$case_dir/cwd"
  fm_git_worktree "$proj" "$wt" "wt-$name"
  fakebin=$(build_fakebin "$case_dir")
  printf '%s\n' "$case_dir|$home|$proj|$wt|$fakebin"
}

read_case() {
  IFS='|' read -r CASE_DIR HOME_DIR PROJ_DIR WT_DIR FAKEBIN_DIR <<EOF
$1
EOF
}

spawn_exec() {
  local id=$1 wait_secs=$2 free_after=$3
  shift 3
  exec env SQUAD_ROOT_OVERRIDE='' SQUAD_BASE="$HOME_DIR" \
    SQUAD_BACKEND="${RUN_SQUAD_BACKEND:-}" \
    SQUAD_FAKE_TMUX_WINDOWS="$CASE_DIR/tmux-windows" \
    SQUAD_STATE_OVERRIDE="$HOME_DIR/state" SQUAD_DATA_OVERRIDE="$HOME_DIR/data" \
    SQUAD_PROJECTS_OVERRIDE="$HOME_DIR/projects" SQUAD_CONFIG_OVERRIDE="$HOME_DIR/config" \
    XDG_RUNTIME_DIR="$CASE_DIR/runtime" TMPDIR="$CASE_DIR/tmp" SQUAD_SPAWN_NO_GUARD=1 SQUAD_TUIOS_SESSION=owned \
    SQUAD_TUIOS_WORKSPACE_WAIT_SECS="$wait_secs" \
    SQUAD_FAKE_TUIOS_LOG="$CASE_DIR/tuios.log" \
    SQUAD_FAKE_TUIOS_HELDFILE="$CASE_DIR/held" \
    SQUAD_FAKE_TUIOS_READSFILE="$CASE_DIR/reads" \
    SQUAD_FAKE_TUIOS_FREE_AFTER="$free_after" \
    SQUAD_FAKE_TUIOS_PROJECT="$PROJ_DIR" \
    SQUAD_FAKE_TUIOS_CWDFILE="$CASE_DIR/cwd" \
    SQUAD_FAKE_TUIOS_WINDOWFILE="$CASE_DIR/window" \
    SQUAD_FAKE_TUIOS_WORKSPACEFILE="$CASE_DIR/workspace" \
    SQUAD_FAKE_TUIOS_WORKSPACENAMEFILE="$CASE_DIR/workspace-name" \
    SQUAD_FAKE_TUIOS_ID="$WINDOW_ID" SQUAD_FAKE_TUIOS_LABEL="sq-$id" \
    SQUAD_FAKE_FOB_LOG="$CASE_DIR/fob.log" SQUAD_FAKE_FOB_LEASE="$WT_DIR" \
    SQUAD_FAKE_TMUX_LOG="$CASE_DIR/tmux.log" SQUAD_FAKE_PANE_PATH="$WT_DIR" \
    SQUAD_FAKE_TASK="$id" TMUX='' \
    PATH="$FAKEBIN_DIR:$PATH" \
    "$SPAWN" "$id" "$PROJ_DIR" --harness codex --mode drill --yolo off "$@"
}

run_spawn() {
  ( spawn_exec "$@" ) 2>&1
}

tmux_invocations() {
  [ -f "$CASE_DIR/tmux.log" ] || { printf '0'; return 0; }
  wc -l < "$CASE_DIR/tmux.log" | tr -d ' '
}

# Clause (b), first half: the configured backend's refusal stops the dispatch
# and leaves a durable record naming the backend, the refusal and the next
# action. Nothing is published for the task, so no backend received the mission.
test_refused_configured_backend_is_recorded() {
  local rec id out status
  id=backend-refusal-record
  rec=$(make_case refused-record "$id" '1 2 3')
  read_case "$rec"

  out=$(run_spawn "$id" 1 0)
  status=$?
  [ "$status" -ne 0 ] || fail 'a refused configured backend must stop the dispatch'
  assert_contains "$out" 'waiting up to 1s in the TUIOS queue rather than using another backend' \
    'the dispatch must wait in the configured backend before refusing'
  assert_contains "$out" 'no empty, unnamed TUIOS workspace is available for this task' \
    'the refusal must keep the backend own refusal text'
  assert_present "$HOME_DIR/state/.backend-refusal" 'a refused configured backend must leave a durable record'
  assert_grep 'backend=tuios' "$HOME_DIR/state/.backend-refusal" 'the record must name the refusing backend'
  assert_grep 'reason=error: no empty, unnamed TUIOS workspace is available for this task' \
    "$HOME_DIR/state/.backend-refusal" 'the record must carry the refusal text'
  assert_grep 'next_action=free a TUIOS workspace and re-run the dispatch' \
    "$HOME_DIR/state/.backend-refusal" 'the record must name the next action'
  assert_absent "$HOME_DIR/state/$id.meta" 'a refused dispatch must publish no task record'
  [ "$(tmux_invocations)" = 0 ] || fail 'a refused configured backend must not touch another backend'
  pass 'a refused configured backend stops the dispatch and records backend, refusal and next action'
}

# Clause (b), second half: with that record standing, the exact detour that
# actually happened - the same mission dispatched with --backend tmux - is
# refused, and tmux is never invoked.
test_divergent_backend_is_refused_while_the_refusal_stands() {
  local rec id out status
  id=backend-refusal-detour
  rec=$(make_case refusal-detour "$id" '1 2 3')
  read_case "$rec"

  out=$(run_spawn "$id" 1 0)
  status=$?
  [ "$status" -ne 0 ] || fail 'the first dispatch on the refused configured backend must fail'
  assert_present "$HOME_DIR/state/.backend-refusal" 'the first dispatch must record the refusal'

  out=$(run_spawn "$id" 1 0 --backend tmux)
  status=$?
  [ "$status" -ne 0 ] || fail 'a divergent backend must be refused while the configured refusal stands'
  assert_contains "$out" 'refusing to spawn on backend=tmux' 'the refusal must name the refused divergence'
  assert_contains "$out" 'still the backend of record' 'the refusal must keep the configured backend as the backend of record'
  assert_contains "$out" 'the refusal record is' 'the refusal must point at the durable record'
  [ "$(tmux_invocations)" = 0 ] || fail 'the substituting backend must never be invoked'
  assert_absent "$HOME_DIR/state/$id.meta" 'no backend may publish a task record while the refusal stands'
  pass 'a divergent backend is refused while the configured backend refusal stands'
}

# Clause (b), scope check: the latch is about the configured backend's refusal,
# never about the per-task override itself. Without a refusal, an authorized
# divergence still spawns - and it is impossible to do it silently.
test_divergence_without_a_refusal_is_recorded_not_silent() {
  local rec id out status
  id=backend-divergence-recorded
  rec=$(make_case divergence-recorded "$id" '')
  read_case "$rec"

  out=$(run_spawn "$id" 1 0 --backend tmux)
  status=$?
  expect_code 0 "$status" "an authorized per-task backend must still spawn: $out"
  assert_contains "$out" 'NOTICE: backend=tmux diverges from the configured backend=tuios' \
    'a divergent backend must announce both backends'
  assert_grep 'backend_diverged_from=tuios' "$HOME_DIR/state/$id.meta" \
    'the task record must carry the divergence'
  assert_absent "$HOME_DIR/state/.backend-refusal" 'a successful divergent spawn records no refusal'
  pass 'a per-task backend divergence is recorded with the task and announces itself'
}

# Clause (a): the workspace held by a delivered, unmerged task is released while
# the dispatch waits in the configured backend own queue, and the mission lands
# on TUIOS with the substituting backend never invoked.
test_held_workspace_waits_in_the_configured_backend() {
  local rec id out status workspace
  id=backend-workspace-wait
  # The fake releases the FIRST held workspace, so listing the preferred
  # workspace 2 first models exactly the reported case: the delivered task that
  # comes free is the one holding the configured preference.
  rec=$(make_case workspace-wait "$id" '2 1 3')
  read_case "$rec"

  out=$(run_spawn "$id" 30 4)
  status=$?
  expect_code 0 "$status" "a dispatch that waits for a released workspace must succeed: $out"
  assert_contains "$out" 'waiting up to 30s in the TUIOS queue rather than using another backend' \
    'the dispatch must wait in the configured backend own queue'
  assert_grep 'backend=tuios' "$HOME_DIR/state/$id.meta" 'the mission must land on the configured backend'
  workspace=$(sed -n 's/^tuios_workspace_id=//p' "$HOME_DIR/state/$id.meta")
  [ "$workspace" = 2 ] || fail "the released preferred workspace should be reused, got '$workspace'"
  assert_absent "$HOME_DIR/state/.backend-refusal" 'a dispatch that only waited records no refusal'
  [ "$(tmux_invocations)" = 0 ] || fail 'a waiting dispatch must never move to another backend'
  pass 'a workspace held by a delivered task waits in the configured backend and never substitutes'
}

# The record clears on the event that genuinely ends the refusal: a spawn that
# succeeds on the configured backend.
test_refusal_record_clears_when_the_configured_backend_serves_again() {
  local rec id out status leftovers
  id=backend-refusal-clears
  rec=$(make_case refusal-clears "$id" '1 2 3')
  read_case "$rec"

  out=$(run_spawn "$id" 1 0)
  status=$?
  [ "$status" -ne 0 ] || fail 'the starved dispatch must fail'
  assert_present "$HOME_DIR/state/.backend-refusal" 'the starved dispatch must record the refusal'

  out=$(run_spawn "$id" 30 2)
  status=$?
  expect_code 0 "$status" "the retry must succeed once a workspace frees: $out"
  assert_absent "$HOME_DIR/state/.backend-refusal" \
    'a successful spawn on the recorded backend must clear the refusal record'
  leftovers=("$CASE_DIR"/tmp/sq-spawn-backend.*)
  [ ! -e "${leftovers[0]}" ] || fail 'a successful dispatch must not leave a refusal capture file behind'
  pass 'a refusal record clears when the configured backend serves the next dispatch'
}

# Clause (b), preflight: an unservable configured value (here config/backend names
# a backend this build does not know) is operator misconfiguration, not a backend
# refusal. It stops the dispatch loudly, writes no refusal record, leaves no
# capture file in TMPDIR, and never invokes another backend. Nothing is stamped
# with it, so no later dispatch is locked out by a misconfigured name.
test_unservable_configured_backend_is_misconfiguration_not_a_refusal() {
  local rec id out status leftovers
  id=backend-preflight-misconfig
  rec=$(make_case preflight-misconfig "$id" '1 2 3')
  read_case "$rec"
  printf 'nosuchbackend\n' > "$HOME_DIR/config/backend"

  out=$(run_spawn "$id" 1 0)
  status=$?
  [ "$status" -ne 0 ] || fail "an unsupported configured backend must stop the dispatch: $out"
  assert_contains "$out" "unknown backend 'nosuchbackend'" 'an unservable config/backend must report operator misconfiguration'
  assert_absent "$HOME_DIR/state/.backend-refusal" 'an unservable config/backend must not be recorded as a backend refusal'
  leftovers=("$CASE_DIR"/tmp/sq-spawn-backend.*)
  [ ! -e "${leftovers[0]}" ] || fail 'a preflight misconfiguration must not leave its capture file behind'
  [ "$(tmux_invocations)" = 0 ] || fail 'an unservable config/backend must never invoke another backend'
  pass 'an unservable config/backend stops the dispatch without a refusal record or capture file'
}

# Clause (b), capture failure: when no capture file can be created (TMPDIR is
# unusable), a refusal inside the endpoint window is still durable. The refusal
# text is then unavailable, so the record says so, and the substitute stays blocked.
test_refusal_is_recorded_even_when_no_capture_file_can_be_created() {
  local rec id out status
  id=backend-refusal-no-capture
  rec=$(make_case refusal-no-capture "$id" '1 2 3')
  read_case "$rec"
  rm -rf "$CASE_DIR/tmp"

  out=$(run_spawn "$id" 1 0)
  status=$?
  [ "$status" -ne 0 ] || fail 'a refused configured backend must stop the dispatch without a capture file'
  assert_present "$HOME_DIR/state/.backend-refusal" 'a refusal must be recorded even when its capture file cannot be created'
  assert_grep 'backend=tuios' "$HOME_DIR/state/.backend-refusal" 'the record must name the refusing backend'
  assert_grep 'reason=backend=tuios refused the dispatch without a captured message' \
    "$HOME_DIR/state/.backend-refusal" 'the record must say the refusal text was not captured'

  out=$(run_spawn "$id" 1 0 --backend tmux)
  status=$?
  [ "$status" -ne 0 ] || fail 'a divergent backend must be refused after an uncaptured refusal'
  [ "$(tmux_invocations)" = 0 ] || fail 'the substituting backend must never be invoked after an uncaptured refusal'
  pass 'a refusal is recorded and blocks a substitute even when no capture file can be created'
}

# Clause (b), task-owned: a failure in the task's own endpoint setup - here the
# TUIOS label of this very task already names a window - stops the dispatch but
# records nothing. The backend did not refuse, so no backend is locked out and no
# backend-specific next action is written.
test_task_owned_endpoint_failure_is_not_recorded_as_a_refusal() {
  local rec id out status
  id=backend-task-owned-label
  rec=$(make_case task-owned-label "$id" '')
  read_case "$rec"
  printf '3\n' > "$CASE_DIR/workspace"
  printf 'sq-%s\n' "$id" > "$CASE_DIR/workspace-name"
  : > "$CASE_DIR/window"

  out=$(run_spawn "$id" 1 0)
  status=$?
  [ "$status" -ne 0 ] || fail 'a task-owned endpoint failure must stop the dispatch'
  assert_contains "$out" "TUIOS task label 'sq-$id' already exists" \
    'the dispatch must report the task-owned label collision'
  assert_absent "$HOME_DIR/state/.backend-refusal" 'a task-owned endpoint failure must not record a backend refusal'
  assert_not_contains "$out" 'next action:' 'a task-owned endpoint failure must not print a backend next action'
  assert_absent "$HOME_DIR/state/$id.meta" 'a stopped dispatch must publish no task record'
  pass 'a task-owned endpoint failure stops the dispatch without recording a backend refusal'
}

# Clause (b), override: SQUAD_BACKEND is an override, never a way to clear the
# latch. With the configured tuios refusal standing, the one-flag env bypass is
# refused, tmux is never invoked, and the record survives.
test_env_override_is_refused_while_the_configured_refusal_stands() {
  local rec id out status
  id=backend-env-override-refused
  rec=$(make_case env-override-refused "$id" '1 2 3')
  read_case "$rec"

  out=$(run_spawn "$id" 1 0)
  status=$?
  [ "$status" -ne 0 ] || fail 'the first dispatch on the refused configured backend must fail'
  assert_present "$HOME_DIR/state/.backend-refusal" 'the first dispatch must record the refusal'

  out=$(RUN_SQUAD_BACKEND=tmux run_spawn "$id" 1 0)
  status=$?
  [ "$status" -ne 0 ] || fail "SQUAD_BACKEND=tmux must not clear the standing refusal: $out"
  assert_contains "$out" 'refusing to spawn on backend=tmux' 'the env override must be refused while the record stands'
  assert_present "$HOME_DIR/state/.backend-refusal" 'an env override must leave the refusal record in place'
  [ "$(tmux_invocations)" = 0 ] || fail 'an env override must never invoke the substituting backend'
  assert_absent "$HOME_DIR/state/$id.meta" 'no task record may be published through an env override'
  pass 'SQUAD_BACKEND cannot clear a standing configured refusal'
}

# Clause (b), override without a refusal: with nothing recorded, the same env
# override spawns, announces both backends and records the divergence on the task.
test_env_override_without_a_refusal_is_announced_and_recorded() {
  local rec id out status
  id=backend-env-override-recorded
  rec=$(make_case env-override-recorded "$id" '')
  read_case "$rec"

  out=$(RUN_SQUAD_BACKEND=tmux run_spawn "$id" 1 0)
  status=$?
  expect_code 0 "$status" "an env override without a refusal must still spawn: $out"
  assert_contains "$out" 'NOTICE: backend=tmux diverges from the configured backend=tuios' \
    'an env override must announce both backends'
  assert_grep 'backend_diverged_from=tuios' "$HOME_DIR/state/$id.meta" \
    'an env override must record the divergence on the task'
  assert_absent "$HOME_DIR/state/.backend-refusal" 'a successful env override records no refusal'
  pass 'an SQUAD_BACKEND divergence without a refusal is announced and recorded with the task'
}

# Clause (b), task-owned: a duplicate task label on the substituting backend is the
# task's own collision, not tmux refusing. It stops the dispatch, writes no record
# and prints no backend next action.
test_task_owned_duplicate_label_on_tmux_is_not_recorded() {
  local rec id out status
  id=backend-task-owned-tmux-label
  rec=$(make_case task-owned-tmux-label "$id" '')
  read_case "$rec"
  printf 'tmux\n' > "$HOME_DIR/config/backend"
  printf 'sq-%s\n' "$id" > "$CASE_DIR/tmux-windows"

  out=$(run_spawn "$id" 1 0)
  status=$?
  [ "$status" -ne 0 ] || fail 'a duplicate task label must stop the dispatch'
  assert_contains "$out" 'already exists' 'the dispatch must report the task-owned label collision'
  assert_absent "$HOME_DIR/state/.backend-refusal" 'a duplicate task label must not record a backend refusal'
  assert_not_contains "$out" 'next action:' 'a duplicate task label must not print a backend next action'
  assert_absent "$HOME_DIR/state/$id.meta" 'a stopped dispatch must publish no task record'
  pass 'a duplicate task label on tmux stops the dispatch without recording a backend refusal'
}

# Clause (b), interrupt: an operator Ctrl-C while a dispatch is parked in the
# configured backend's queue is not that backend refusing. It must leave no
# record, no capture file, and no task record.
test_interrupted_queue_wait_records_no_refusal() {
  local rec id pid status leftovers
  id=backend-interrupted-queue
  rec=$(make_case interrupted-queue "$id" '1 2 3')
  read_case "$rec"

  set -m
  spawn_exec "$id" 60 0 > "$CASE_DIR/queued.out" 2>&1 &
  pid=$!
  set +m
  for _ in $(seq 1 100); do
    grep -q 'waiting up to 60s in the TUIOS queue' "$CASE_DIR/queued.out" 2>/dev/null && break
    sleep 0.1
  done
  grep -q 'waiting up to 60s in the TUIOS queue' "$CASE_DIR/queued.out" 2>/dev/null \
    || fail 'the dispatch must reach the TUIOS queue before it is interrupted'
  kill -INT -- "-$pid"
  status=0
  wait "$pid" || status=$?
  [ "$status" -ne 0 ] || fail 'an interrupted dispatch must not succeed'
  assert_absent "$HOME_DIR/state/.backend-refusal" 'an operator interrupt must not record a backend refusal'
  assert_absent "$HOME_DIR/state/$id.meta" 'an interrupted dispatch must publish no task record'
  leftovers=("$CASE_DIR"/tmp/sq-spawn-backend.*)
  [ ! -e "${leftovers[0]}" ] || fail 'an interrupted dispatch must not leave a capture file behind'
  pass 'an interrupted queue wait records no backend refusal and leaves no capture file'
}

# Clause (b), daemon-level: a TUIOS relaunch whose daemon cannot tell which
# workspace its own window holds is a read of the backend's state, so it is the
# backend's refusal and is recorded. The daemon itself reports the window finished
# and agentless, so the reuse succeeds and only the provenance read fails.
test_relaunch_provenance_read_failure_is_recorded_as_a_backend_refusal() {
  local rec id out status
  id=backend-provenance-refusal
  rec=$(make_case provenance-refusal "$id" '')
  read_case "$rec"
  printf '3\n' > "$CASE_DIR/workspace"
  printf 'sq-%s\n' "$id" > "$CASE_DIR/workspace-name"
  : > "$CASE_DIR/window"
  cat > "$HOME_DIR/state/$id.meta" <<EOF
backend=tuios
harness=codex
worktree=$WT_DIR
window=owned:$WINDOW_ID
tuios_session=owned
tuios_window_id=$WINDOW_ID
tuios_workspace_id=3
EOF

  out=$(SQUAD_FAKE_TUIOS_AGENT_DONE=1 SQUAD_FAKE_TUIOS_FAIL_AFTER_AGENT=1 run_spawn "$id" 1 0)
  status=$?
  [ "$status" -ne 0 ] || fail "an unreadable TUIOS workspace provenance must stop the relaunch: $out"
  assert_contains "$out" 'TUIOS task workspace provenance could not be read' \
    'the relaunch must reach the provenance read that fails'
  assert_grep 'backend=tuios' "$HOME_DIR/state/.backend-refusal" \
    'a daemon-level provenance read failure must record a backend refusal naming tuios'
  [ "$(tmux_invocations)" = 0 ] || fail 'a backend refusal on relaunch must never touch another backend'
  pass 'a TUIOS provenance read failure on relaunch is recorded as a backend refusal'
}

# Clause (b), one owner: which backend a base genuinely selects is config/backend
# alone. An environment override that names another backend must not decide
# whether the configured backend's refusal is recorded. Here the refused dispatch
# is an explicit --backend tuios while SQUAD_BACKEND=tmux, so only the base's own
# config can say the refusal is the configured backend's.
test_configured_refusal_is_recorded_under_an_env_override() {
  local rec id out status
  id=backend-env-under-refusal
  rec=$(make_case env-under-refusal "$id" '1 2 3')
  read_case "$rec"

  out=$(RUN_SQUAD_BACKEND=tmux run_spawn "$id" 1 0 --backend tuios)
  status=$?
  [ "$status" -ne 0 ] || fail "a starved configured backend must stop the dispatch: $out"
  assert_present "$HOME_DIR/state/.backend-refusal" \
    'a refusal of the configured backend must be recorded even when SQUAD_BACKEND names another backend'
  assert_grep 'backend=tuios' "$HOME_DIR/state/.backend-refusal" 'the record must name the configured backend that refused'

  out=$(RUN_SQUAD_BACKEND=tmux run_spawn "$id" 1 0)
  status=$?
  [ "$status" -ne 0 ] || fail "the env override must be refused while the configured refusal stands: $out"
  [ "$(tmux_invocations)" = 0 ] || fail 'the substituting backend must never be invoked through the env override'
  pass 'a configured refusal is recorded under an env override and still blocks the substitute'
}

# Clause (b), one owner, staleness: a record clears when config/backend stops
# selecting the recorded backend, including the unset and blank cases. A stale
# refusal must not refuse a plain dispatch whose next action no longer applies.
test_refusal_clears_when_config_no_longer_selects_the_backend() {
  local rec id out status variant
  for variant in removed blank; do
    id=backend-unconfigured-$variant
    rec=$(make_case unconfigured-$variant "$id" '1 2 3')
    read_case "$rec"

    out=$(run_spawn "$id" 1 0)
    status=$?
    [ "$status" -ne 0 ] || fail "the starved dispatch must fail ($variant): $out"
    assert_present "$HOME_DIR/state/.backend-refusal" "the starved dispatch must record the refusal ($variant)"

    if [ "$variant" = removed ]; then
      rm -f "$HOME_DIR/config/backend"
    else
      printf '\n' > "$HOME_DIR/config/backend"
    fi
    out=$(run_spawn "$id" 1 0)
    status=$?
    expect_code 0 "$status" "a dispatch on a base that no longer selects tuios must not be refused ($variant): $out"
    assert_not_contains "$out" 'refused the last dispatch' "a stale refusal must not refuse the plain dispatch ($variant)"
    assert_absent "$HOME_DIR/state/.backend-refusal" "a configuration that stops selecting the refused backend must clear the record ($variant)"
  done
  pass 'a refusal record clears when config/backend is removed or blank'
}

# Clause (b), interrupt in flight: the operator's interrupt reaches the daemon's
# create call alone - the dispatch around it is not interrupted, so no trap runs
# in the parent. The create call's own signal death must still be classified as
# the operator stopping the dispatch, not the backend refusing it: no record, no
# capture file, and no task record.
test_interrupt_during_create_call_records_no_refusal() {
  local rec id pid status leftovers
  id=backend-interrupted-create
  rec=$(make_case interrupted-create "$id" '')
  read_case "$rec"

  set -m
  SQUAD_FAKE_TUIOS_HANG_CREATE=1 SQUAD_FAKE_TUIOS_PIDFILE="$CASE_DIR/create.pid" \
    spawn_exec "$id" 1 0 > "$CASE_DIR/create.out" 2>&1 &
  pid=$!
  set +m
  for _ in $(seq 1 100); do
    [ -s "$CASE_DIR/create.pid" ] && break
    sleep 0.1
  done
  [ -s "$CASE_DIR/create.pid" ] || fail 'the dispatch must reach the daemon create call before it is interrupted'
  kill -INT "$(cat "$CASE_DIR/create.pid")"
  status=0
  wait "$pid" || status=$?
  [ "$status" -ne 0 ] || fail 'an interrupted create call must not succeed'
  assert_absent "$HOME_DIR/state/.backend-refusal" 'an interrupt during the create call must not record a backend refusal'
  assert_absent "$HOME_DIR/state/$id.meta" 'an interrupted create call must publish no task record'
  leftovers=("$CASE_DIR"/tmp/sq-spawn-backend.*)
  [ ! -e "${leftovers[0]}" ] || fail 'an interrupted create call must not leave a capture file behind'
  pass 'an interrupt delivered to the daemon create call records no backend refusal'
}

# Clause (b), one owner, environment-only selection: with no config/backend, a
# SQUAD_BACKEND that selects tuios is the base's selection, so its refused
# dispatch is recorded with source=env. Withdrawing SQUAD_BACKEND never clears
# that record - the environment is an override, not configuration - so the
# substitute stays refused, and only a successful spawn on tuios clears it.
test_env_selected_refusal_survives_env_change_and_clears_on_a_served_spawn() {
  local rec id out status
  id=backend-env-selected-refusal
  rec=$(make_case env-selected-refusal "$id" '1 2 3')
  read_case "$rec"
  rm -f "$HOME_DIR/config/backend"

  out=$(RUN_SQUAD_BACKEND=tuios run_spawn "$id" 1 0)
  status=$?
  [ "$status" -ne 0 ] || fail "an environment-selected backend must stop the dispatch when it refuses: $out"
  assert_present "$HOME_DIR/state/.backend-refusal" 'an environment-selected refusal must leave a durable record'
  assert_grep 'backend=tuios' "$HOME_DIR/state/.backend-refusal" 'the record must name the environment-selected backend'
  assert_grep 'source=env' "$HOME_DIR/state/.backend-refusal" 'the record must say the environment selected the refused backend'

  out=$(run_spawn "$id" 1 0)
  status=$?
  [ "$status" -ne 0 ] || fail "withdrawing SQUAD_BACKEND must not clear an environment-selected refusal: $out"
  assert_contains "$out" 'refusing to spawn' 'the withdrawn environment must not let the default backend take the mission'
  assert_present "$HOME_DIR/state/.backend-refusal" 'an environment change must leave the record standing'
  [ "$(tmux_invocations)" = 0 ] || fail 'the substituting default backend must never be invoked'

  : > "$CASE_DIR/held"
  out=$(RUN_SQUAD_BACKEND=tuios run_spawn "$id" 1 0)
  status=$?
  expect_code 0 "$status" "a spawn on the recorded backend must succeed once its workspace is free: $out"
  assert_absent "$HOME_DIR/state/.backend-refusal" 'a successful spawn on the recorded backend must clear the record'
  pass 'an environment-selected refusal survives an environment change and clears only on a served spawn'
}

# Clause (b), one owner, split selection: config/backend names tmux while
# SQUAD_BACKEND names tuios. The override's refused tuios dispatch is still the
# base's selection, so it is recorded with source=env. While config/backend stays
# tmux - the value in force at the refusal - the env-stamped record must stand, so
# a dispatch that keeps the environment in place is still the refused backend's
# own retry and not a clear. A configuration that genuinely moves to a backend the
# refusal did not name clears it, with a notice that states that real transition.
test_env_refusal_clears_only_on_a_genuine_config_change() {
  local rec id out status
  id=backend-config-env-split
  rec=$(make_case config-env-split "$id" '1 2 3')
  read_case "$rec"
  printf 'tmux\n' > "$HOME_DIR/config/backend"

  out=$(RUN_SQUAD_BACKEND=tuios run_spawn "$id" 1 0)
  status=$?
  [ "$status" -ne 0 ] || fail "the environment-selected tuios must stop the dispatch when it refuses: $out"
  assert_grep 'backend=tuios' "$HOME_DIR/state/.backend-refusal" 'the environment-selected refusal must be recorded under a differing config'
  assert_grep 'source=env' "$HOME_DIR/state/.backend-refusal" 'the environment-selected refusal must be stamped env'

  out=$(RUN_SQUAD_BACKEND=tuios run_spawn "$id" 1 0)
  assert_not_contains "$out" 'cleared the tuios refusal' 'an unchanged config must not clear the env-stamped record'
  assert_present "$HOME_DIR/state/.backend-refusal" 'an env-stamped record must stand while config/backend has not moved'
  [ "$(tmux_invocations)" = 0 ] || fail 'a refusal standing on an unchanged config must not reach the tmux default'

  rec=$(make_case config-genuine-change "$id-genuine" '1 2 3')
  read_case "$rec"
  rm -f "$HOME_DIR/config/backend"
  out=$(RUN_SQUAD_BACKEND=tuios run_spawn "$id-genuine" 1 0)
  status=$?
  [ "$status" -ne 0 ] || fail "the unset-config environment tuios must stop the dispatch when it refuses: $out"
  assert_present "$HOME_DIR/state/.backend-refusal" 'the refusal under an unset config must leave a record'

  printf 'tmux\n' > "$HOME_DIR/config/backend"
  out=$(run_spawn "$id-genuine" 1 0)
  status=$?
  expect_code 0 "$status" "the configured tmux must take the mission once config/backend genuinely names it: $out"
  assert_contains "$out" "NOTICE: cleared the tuios refusal: config/backend now selects 'tmux' (it was 'unset' when tuios was refused)" \
    'the clearing notice must state the real config transition, not a false one'
  assert_absent "$HOME_DIR/state/.backend-refusal" 'a genuine config change must clear the env-stamped record'
  pass 'an environment-stamped refusal stands while config/backend is unchanged and clears on a genuine config change, with an accurate notice'
}

# Clause (b), one owner, withdrawn override: config/backend names tmux while
# SQUAD_BACKEND selected tuios when it refused. Changing the override to another
# value never ends the record, because that is a bypass. Withdrawing the override
# while config/backend names another backend ends it: the configured backend is no
# longer shadowed, and the notice states that real transition.
test_withdrawn_env_override_clears_record_when_config_names_another_backend() {
  local rec id out status
  id=backend-env-withdrawn-config-tmux
  rec=$(make_case env-withdrawn-config-tmux "$id" '1 2 3')
  read_case "$rec"
  printf 'tmux\n' > "$HOME_DIR/config/backend"

  out=$(RUN_SQUAD_BACKEND=tuios run_spawn "$id" 1 0)
  status=$?
  [ "$status" -ne 0 ] || fail "the environment-selected tuios must stop the dispatch when it refuses: $out"
  assert_grep 'source=env' "$HOME_DIR/state/.backend-refusal" 'the refusal must be stamped env under a differing config'

  out=$(RUN_SQUAD_BACKEND=tmux run_spawn "$id" 1 0)
  status=$?
  [ "$status" -ne 0 ] || fail "a changed SQUAD_BACKEND must not clear the env-stamped refusal: $out"
  assert_present "$HOME_DIR/state/.backend-refusal" 'a changed environment value must leave the record standing'
  [ "$(tmux_invocations)" = 0 ] || fail 'a changed environment value must not reach the substituting backend'

  out=$(run_spawn "$id" 1 0)
  status=$?
  expect_code 0 "$status" "withdrawing SQUAD_BACKEND must let the configured tmux take the mission: $out"
  assert_contains "$out" "NOTICE: cleared the tuios refusal: SQUAD_BACKEND is withdrawn and config/backend selects 'tmux'" \
    'the clearing notice must state the real transition'
  assert_absent "$HOME_DIR/state/.backend-refusal" 'withdrawing the override under a config naming another backend must clear the record'
  pass 'an environment-stamped refusal survives a changed override and clears when the override is withdrawn under a config naming another backend'
}

# Clause (b), endpoint text: a TUIOS new-window refusal records the daemon's own
# stderr, not the generic fallback, and the operator sees the text exactly once.
test_endpoint_refusal_records_the_daemons_own_text() {
  local rec id out status daemon_text
  id=backend-new-window-daemon-text
  daemon_text='error: daemon refused window creation: workspace 2 is read-only'
  rec=$(make_case new-window-daemon-text "$id" '')
  read_case "$rec"

  out=$(SQUAD_FAKE_TUIOS_NEW_WINDOW_RC=1 SQUAD_FAKE_TUIOS_NEW_WINDOW_ERR="$daemon_text" run_spawn "$id" 1 0)
  status=$?
  [ "$status" -ne 0 ] || fail "a refused new-window must stop the dispatch: $out"
  assert_contains "$out" "$daemon_text" 'the daemon text must still reach the operator'
  [ "$(printf '%s\n' "$out" | grep -c -F "$daemon_text")" = 1 ] || fail "the refusal must reach the operator as one message, not repeated: $out"
  assert_grep "reason=$daemon_text" "$HOME_DIR/state/.backend-refusal" 'the record must carry the daemon own refusal text'
  assert_no_grep 'without a captured message' "$HOME_DIR/state/.backend-refusal" 'the record must not fall back to the generic message'
  [ "$(tmux_invocations)" = 0 ] || fail 'a refused new-window must not touch another backend'
  pass 'a TUIOS new-window refusal records the daemon own refusal text'
}

# Clause (b), one owner, ambient resolution: a base that selects nothing resolves to
# the tmux default. When that default refuses, nothing was selected, so no record is
# written and no other backend is locked out. The explicit selection of the same
# backend, by contrast, is the base's own and must still be recorded.
test_ambient_default_refusal_records_nothing() {
  local rec id out status
  id=backend-ambient-default
  rec=$(make_case ambient-default "$id" '')
  read_case "$rec"
  rm -f "$HOME_DIR/config/backend"

  out=$(SQUAD_FAKE_TMUX_FAIL=1 run_spawn "$id" 1 0)
  status=$?
  [ "$status" -ne 0 ] || fail "a refusing default backend must stop the dispatch: $out"
  [ "$(tmux_invocations)" -gt 0 ] || fail 'the ambient default backend must be the one that refused'
  assert_absent "$HOME_DIR/state/.backend-refusal" 'an ambient resolution must not record a refusal'

  out=$(run_spawn "$id" 1 0 --backend tuios)
  assert_not_contains "$out" 'refusing to spawn' 'a later explicit dispatch on another backend must not be refused by a record'
  assert_absent "$HOME_DIR/state/.backend-refusal" 'a later explicit dispatch must leave no record behind'

  rec=$(make_case explicit-default "$id-explicit" '')
  read_case "$rec"
  rm -f "$HOME_DIR/config/backend"
  out=$(RUN_SQUAD_BACKEND=tmux SQUAD_FAKE_TMUX_FAIL=1 run_spawn "$id-explicit" 1 0)
  status=$?
  [ "$status" -ne 0 ] || fail "an explicitly selected refusing backend must stop the dispatch: $out"
  assert_grep 'backend=tmux' "$HOME_DIR/state/.backend-refusal" 'an explicit selection of the refusing backend must still be recorded'
  pass 'an ambient resolution refusal records nothing, while an explicit selection still records'
}

# Clause (a), queue: a dispatch parked behind a head that holds the session's
# allocation queue longer than one head's budget must keep its turn rather than
# stop at the lock. The external holder stands in for a head that is still polling.
# Clause (b), endpoint: a TUIOS new-window that refuses with status 3 is the
# backend's own refusal, not the task-owned label collision that the same status
# means elsewhere. It must be recorded and must not reach another backend.
test_new_window_refusal_with_status_3_is_recorded() {
  local rec id out status
  id=backend-new-window-status-3
  rec=$(make_case new-window-status-3 "$id" '')
  read_case "$rec"

  out=$(SQUAD_FAKE_TUIOS_NEW_WINDOW_RC=3 run_spawn "$id" 1 0)
  status=$?
  [ "$status" -ne 0 ] || fail "a refused new-window must stop the dispatch: $out"
  assert_present "$HOME_DIR/state/.backend-refusal" 'a refused new-window with status 3 must leave a durable record'
  assert_grep 'backend=tuios' "$HOME_DIR/state/.backend-refusal" 'the record must name the refusing backend'
  assert_grep 'source=config' "$HOME_DIR/state/.backend-refusal" 'the record must say config/backend selected the refused backend'
  assert_grep 'next_action=free a TUIOS workspace' "$HOME_DIR/state/.backend-refusal" 'the record must name the next action'
  assert_absent "$HOME_DIR/state/$id.meta" 'a refused new-window must publish no task record'
  [ "$(tmux_invocations)" = 0 ] || fail 'a refused new-window must not touch another backend'
  pass 'a TUIOS new-window refusal with status 3 is recorded as a backend refusal'
}

# Clause (b), validation: an unknown SQUAD_BACKEND name is operator misconfiguration,
# not the backend refusing. It stops the dispatch loudly, records nothing, and so
# cannot lock the base out once the typo is withdrawn.
test_unknown_env_backend_is_rejected_without_a_record() {
  local rec id out status
  id=backend-unknown-env-name
  rec=$(make_case unknown-env-name "$id" '')
  read_case "$rec"
  rm -f "$HOME_DIR/config/backend"

  out=$(RUN_SQUAD_BACKEND=tuio run_spawn "$id" 1 0)
  status=$?
  [ "$status" -ne 0 ] || fail "an unknown SQUAD_BACKEND must stop the dispatch: $out"
  assert_contains "$out" "unknown backend 'tuio'" 'the typo must be reported as an unknown backend'
  assert_absent "$HOME_DIR/state/.backend-refusal" 'an unknown backend name must not be recorded as a refusal'

  out=$(run_spawn "$id" 1 0)
  assert_not_contains "$out" 'refusing to spawn' 'withdrawing the typo must not leave a standing refusal behind'
  pass 'an unknown SQUAD_BACKEND name is rejected without recording a backend refusal'
}

test_dispatch_queued_behind_a_long_head_keeps_its_turn() {
  local rec id out status holder lockfile
  id=backend-queued-long-head
  rec=$(make_case queued-long-head "$id" '')
  read_case "$rec"
  lockfile="$CASE_DIR/runtime/.squad-tuios-workspace-owned.flock"
  ( exec 9>"$lockfile" && flock -x 9 && exec sleep 33 ) &
  holder=$!
  for _ in $(seq 1 100); do
    flock -n "$lockfile" true 2>/dev/null || break
    sleep 0.1
  done
  flock -n "$lockfile" true 2>/dev/null && { kill "$holder" 2>/dev/null; fail 'the allocation queue must be held before the dispatch starts'; }

  out=$(run_spawn "$id" 1 0)
  status=$?
  wait "$holder" 2>/dev/null || true
  expect_code 0 "$status" "a dispatch queued behind a long head must take its turn: $out"
  assert_not_contains "$out" 'busy behind another dispatch' 'a queued dispatch must not give up at the lock'
  assert_absent "$HOME_DIR/state/.backend-refusal" 'waiting in the queue must record no refusal'
  assert_grep 'backend=tuios' "$HOME_DIR/state/$id.meta" 'the queued mission must land on the configured backend'
  [ "$(tmux_invocations)" = 0 ] || fail 'a queued dispatch must never move to another backend'
  pass 'a dispatch queued behind a long head keeps its turn in the configured backend queue'
}

# Clause (b), contention: a dispatch that cannot take its turn in the session's
# allocation queue because another dispatch holds it is contention, not the
# backend refusing. It stops, records nothing, and an existing record is untouched.
test_contended_allocation_queue_records_no_refusal() {
  local rec id holder out status lockfile
  id=backend-contended-queue
  rec=$(make_case contended-queue "$id" '')
  read_case "$rec"
  lockfile="$CASE_DIR/runtime/.squad-tuios-workspace-owned.flock"
  ( exec 9>"$lockfile" && flock -x 9 && exec sleep 120 ) &
  holder=$!
  for _ in $(seq 1 100); do
    flock -n "$lockfile" true 2>/dev/null || break
    sleep 0.1
  done
  flock -n "$lockfile" true 2>/dev/null && { kill "$holder" 2>/dev/null; fail 'the allocation queue must be held before the dispatch starts'; }

  out=$(run_spawn "$id" 0 0)
  status=$?
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  [ "$status" -ne 0 ] || fail "a dispatch behind a held allocation queue must stop: $out"
  assert_contains "$out" 'is busy behind another dispatch' 'the contention must be reported with its own message'
  assert_absent "$HOME_DIR/state/.backend-refusal" 'contention on the allocation queue must not record a backend refusal'
  assert_not_contains "$out" 'next action:' 'contention must not print a backend next action'
  assert_absent "$HOME_DIR/state/$id.meta" 'a stopped dispatch must publish no task record'
  [ "$(tmux_invocations)" = 0 ] || fail 'contention must never move the mission to another backend'
  pass 'contention on the allocation queue stops the dispatch without recording a backend refusal'
}

# Selection rule, explicit configuration: an environment-selected refusal is
# cleared by an explicit config/backend naming another backend - a configuration
# change, not an environment one. A bare SQUAD_BACKEND change before that leaves
# the record standing, so the environment alone never ends it.
test_env_selected_refusal_is_cleared_by_an_explicit_config_change() {
  local rec id out status
  id=backend-env-config-change
  rec=$(make_case env-config-change "$id" '1 2 3')
  read_case "$rec"
  rm -f "$HOME_DIR/config/backend"

  out=$(RUN_SQUAD_BACKEND=tuios run_spawn "$id" 1 0)
  status=$?
  [ "$status" -ne 0 ] || fail "an environment-selected tuios must stop the dispatch when it refuses: $out"
  assert_grep 'source=env' "$HOME_DIR/state/.backend-refusal" 'the refusal must be stamped as selected by the environment'

  out=$(RUN_SQUAD_BACKEND=tmux run_spawn "$id" 1 0)
  status=$?
  [ "$status" -ne 0 ] || fail "a bare SQUAD_BACKEND change must not let tmux take the mission: $out"
  assert_present "$HOME_DIR/state/.backend-refusal" 'a bare SQUAD_BACKEND change must leave the environment refusal standing'
  [ "$(tmux_invocations)" = 0 ] || fail 'a bare SQUAD_BACKEND change must never invoke the substitute'

  printf 'tmux\n' > "$HOME_DIR/config/backend"
  out=$(run_spawn "$id" 1 0)
  status=$?
  expect_code 0 "$status" "an explicit config/backend naming tmux must clear the record and spawn: $out"
  assert_contains "$out" "config/backend now selects 'tmux' (it was 'unset' when tuios was refused)" 'the configuration change must be announced with its real transition'
  assert_absent "$HOME_DIR/state/.backend-refusal" 'an explicit config/backend change must clear an environment-stamped record'
  pass 'an environment-stamped refusal is cleared by an explicit config change but never by a bare environment change'
}

# Relaunch exemption: the refusal is for tuios, but the existing task already
# lives on tmux. Relaunching it on tmux recovers work where it is and must
# proceed. A NEW dispatch on tmux is still refused while the record stands.
test_relaunch_on_its_recorded_backend_proceeds_while_another_refusal_stands() {
  local rec id other out status
  id=backend-relaunch-exempt
  other=backend-relaunch-exempt-new
  rec=$(make_case relaunch-exempt "$id" '')
  read_case "$rec"
  rm -f "$HOME_DIR/config/backend"

  out=$(run_spawn "$id" 1 0 --backend tmux)
  status=$?
  expect_code 0 "$status" "the task must first spawn on tmux: $out"
  assert_present "$HOME_DIR/state/$id.meta" 'the task must have a task record on tmux'

  mkdir -p "$HOME_DIR/data/$other"
  printf 'brief for %s\necho done >> %s.status\n' "$other" "$other" > "$HOME_DIR/data/$other/brief.md"
  printf 'tuios\n' > "$HOME_DIR/config/backend"
  printf '1 2 3\n' > "$CASE_DIR/held"
  out=$(run_spawn "$other" 1 0)
  status=$?
  [ "$status" -ne 0 ] || fail "the tuios dispatch must be refused to set the record: $out"
  assert_grep 'backend=tuios' "$HOME_DIR/state/.backend-refusal" 'a tuios refusal must stand for the relaunch test'

  out=$(run_spawn "$id" 1 0 --backend tmux)
  status=$?
  assert_not_contains "$out" 'refusing to spawn on backend=tmux' 'a relaunch on the task recorded backend must not be refused by another backend refusal'
  expect_code 0 "$status" "a relaunch on the task recorded backend must proceed: $out"

  out=$(run_spawn "$other" 1 0 --backend tmux)
  status=$?
  [ "$status" -ne 0 ] || fail "a new dispatch on tmux must stay refused while the tuios refusal stands: $out"
  assert_contains "$out" 'refusing to spawn on backend=tmux' 'a new dispatch on another backend must be refused'
  assert_absent "$HOME_DIR/state/$other.meta" 'a refused new dispatch must publish no task record'
  pass 'a relaunch on its own recorded backend proceeds while another backend refusal stands, and new dispatches stay refused'
}

# Notice wording: an explicit --backend is a per-task override, while a divergence
# that came only from SQUAD_BACKEND is named as the environment override it is.
test_divergence_notice_names_its_source() {
  local rec id out status
  id=backend-notice-source
  rec=$(make_case notice-source "$id" '')
  read_case "$rec"

  out=$(RUN_SQUAD_BACKEND=tmux run_spawn "$id" 1 0)
  status=$?
  expect_code 0 "$status" "an environment override must still spawn: $out"
  assert_contains "$out" 'this is an environment override (SQUAD_BACKEND)' 'an SQUAD_BACKEND divergence must be named as the environment override'
  assert_not_contains "$out" 'this is a per-task override' 'an SQUAD_BACKEND divergence must not be called a per-task override'

  rec=$(make_case notice-source-flag "$id-flag" '')
  read_case "$rec"
  out=$(run_spawn "$id-flag" 1 0 --backend tmux)
  status=$?
  expect_code 0 "$status" "a per-task backend must still spawn: $out"
  assert_contains "$out" 'this is a per-task override (--backend)' 'an explicit --backend must be named as the per-task override'
  pass 'the divergence notice names an environment override and a per-task --backend by their sources'
}

test_refused_configured_backend_is_recorded
test_divergent_backend_is_refused_while_the_refusal_stands
test_divergence_without_a_refusal_is_recorded_not_silent
test_held_workspace_waits_in_the_configured_backend
test_refusal_record_clears_when_the_configured_backend_serves_again
test_unservable_configured_backend_is_misconfiguration_not_a_refusal
test_refusal_is_recorded_even_when_no_capture_file_can_be_created
test_task_owned_endpoint_failure_is_not_recorded_as_a_refusal
test_env_override_is_refused_while_the_configured_refusal_stands
test_env_override_without_a_refusal_is_announced_and_recorded
test_task_owned_duplicate_label_on_tmux_is_not_recorded
test_interrupted_queue_wait_records_no_refusal
test_relaunch_provenance_read_failure_is_recorded_as_a_backend_refusal
test_configured_refusal_is_recorded_under_an_env_override
test_refusal_clears_when_config_no_longer_selects_the_backend
test_interrupt_during_create_call_records_no_refusal
test_env_selected_refusal_survives_env_change_and_clears_on_a_served_spawn
test_env_refusal_clears_only_on_a_genuine_config_change
test_withdrawn_env_override_clears_record_when_config_names_another_backend
test_ambient_default_refusal_records_nothing
test_contended_allocation_queue_records_no_refusal
test_dispatch_queued_behind_a_long_head_keeps_its_turn
test_new_window_refusal_with_status_3_is_recorded
test_endpoint_refusal_records_the_daemons_own_text
test_unknown_env_backend_is_rejected_without_a_record
test_env_selected_refusal_is_cleared_by_an_explicit_config_change
test_relaunch_on_its_recorded_backend_proceeds_while_another_refusal_stands
test_divergence_notice_names_its_source

echo "# all sq-spawn-backend-refusal tests passed"
