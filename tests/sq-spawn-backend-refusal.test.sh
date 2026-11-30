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
    printf '{"agents":[{"window_id":"%s","state":"working","foreground":"codex","harness_id":"codex","confidence":"certain"}],"success":true}\n' \
      "${SQUAD_FAKE_TUIOS_ID:?}"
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
case "$*" in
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

run_spawn() {
  local id=$1 wait_secs=$2 free_after=$3
  shift 3
  SQUAD_ROOT_OVERRIDE='' SQUAD_BASE="$HOME_DIR" \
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
    "$SPAWN" "$id" "$PROJ_DIR" --harness codex --mode drill --yolo off "$@" 2>&1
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

# Clause (b), preflight: a refusal before the endpoint window (here the configured
# backend is not a backend this build can run) is as durable as an endpoint
# refusal. It must write the record and leave no capture file in TMPDIR, and a
# hand-passed --backend tmux must still be refused with tmux never invoked.
test_preflight_refusal_is_recorded_and_leaves_no_capture() {
  local rec id out status leftovers
  id=backend-preflight-refusal
  rec=$(make_case preflight-refusal "$id" '')
  read_case "$rec"
  printf 'nosuchbackend\n' > "$HOME_DIR/config/backend"

  out=$(run_spawn "$id" 1 0)
  status=$?
  [ "$status" -ne 0 ] || fail "an unsupported configured backend must stop the dispatch: $out"
  assert_present "$HOME_DIR/state/.backend-refusal" 'a preflight refusal must leave a durable record'
  assert_grep 'backend=nosuchbackend' "$HOME_DIR/state/.backend-refusal" \
    'the preflight record must name the refusing backend'
  leftovers=("$CASE_DIR"/tmp/sq-spawn-backend.*)
  [ ! -e "${leftovers[0]}" ] || fail 'a preflight refusal must not leave its capture file behind'

  out=$(run_spawn "$id" 1 0 --backend tmux)
  status=$?
  [ "$status" -ne 0 ] || fail 'a divergent backend must be refused while the preflight refusal stands'
  [ "$(tmux_invocations)" = 0 ] || fail 'the substituting backend must never be invoked after a preflight refusal'
  pass 'a preflight refusal records the backend, leaves no capture file and blocks a substitute'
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

test_refused_configured_backend_is_recorded
test_divergent_backend_is_refused_while_the_refusal_stands
test_divergence_without_a_refusal_is_recorded_not_silent
test_held_workspace_waits_in_the_configured_backend
test_refusal_record_clears_when_the_configured_backend_serves_again
test_preflight_refusal_is_recorded_and_leaves_no_capture
test_refusal_is_recorded_even_when_no_capture_file_can_be_created
test_task_owned_endpoint_failure_is_not_recorded_as_a_refusal

echo "# all sq-spawn-backend-refusal tests passed"
