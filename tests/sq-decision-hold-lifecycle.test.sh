#!/usr/bin/env bash
# End-to-end tests for durable commander-held decisions discovered by investigations
# and visual reviews.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TEARDOWN="$ROOT/bin/sq-teardown.sh"
SITREP="$ROOT/bin/sq-sitrep-snapshot.sh"
TMP_ROOT=$(fm_test_tmproot sq-decision-hold)
TASKS_AXI_BIN=$(command -v tasks-axi || true)

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: sq-tasks not found"; exit 0; }
tasks-axi hold --help 2>&1 | grep -F -- '--kind commander' >/dev/null \
  || { echo "skip: sq-tasks lacks the commander-hold contract (forked sq-tasks, M2)"; exit 0; }

make_home() {  # <name>
  local home="$TMP_ROOT/$1" fakebin
  mkdir -p "$home/data" "$home/state" "$home/config" "$home/projects"
  cp "$ROOT/.tasks.toml" "$home/.tasks.toml"
  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
  fakebin=$(fm_fakebin "$home")
  fm_fake_exit0 "$fakebin" tmux fob drill gh sq-gh
  printf '%s\n' "$home"
}

run_bearings() {  # <home>
  local home=$1
  PATH="$home/fakebin:$PATH" SQUAD_BASE="$home" SQUAD_BEARINGS_NOW=2026-07-14T12:00:00Z \
    "$SITREP" --json
}

run_teardown() {  # <home> <id>
  local home=$1 id=$2
  PATH="$home/fakebin:$PATH" SQUAD_ROOT_OVERRIDE="$ROOT" SQUAD_BASE="$home" \
    SQUAD_STATE_OVERRIDE="$home/state" SQUAD_DATA_OVERRIDE="$home/data" \
    SQUAD_CONFIG_OVERRIDE="$home/config" "$TEARDOWN" "$id"
}

# Reproduces the loss exactly with privacy-safe synthetic names: the investigation
# and visual review have ended, the only genuine unresolved decision is report prose,
# no held backlog item or open status exists, and the authoritative Sitrep view
# correctly omits it. Completion must now refuse before teardown can erase the source.
test_uninventoried_report_decision_refuses_completion() {
  local home id json rc
  home=$(make_home omitted-decision)
  id=sample-route-review
  mkdir -p "$home/data/$id"
  cat > "$home/data/backlog.md" <<EOF
## In flight
- [ ] $id - Investigate sample routing (repo: sample) (kind: recon) (since 2026-07-14)

## Queued

## Done
EOF
  fm_write_meta "$home/state/$id.meta" \
    "window=Squad:sq-$id" \
    "worktree=$home/projects/missing-scratch" \
    "project=$home/projects/sample" \
    "harness=codex" \
    "kind=recon" \
    "mode=recon"
  printf 'done: report and visual review complete\n' > "$home/state/$id.status"
  cat > "$home/data/$id/report.md" <<'EOF'
# Sample route review

The evidence is complete.
The commander still needs to choose route north or route south before follow-up work starts.
EOF

  json=$(run_bearings "$home") || fail "Sitrep failed for unresolved-decision regression"
  printf '%s' "$json" | jq -e '
    (.decisions_open | length) == 0
      and (.gates | length) == 0
      and (.reports | any(.id == "sample-route-review"))
  ' >/dev/null || fail "the pre-policy omission shape was not reproduced: $json"

  set +e
  run_teardown "$home" "$id" > "$home/teardown.out" 2> "$home/teardown.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "completed investigation teardown erased a report-only unresolved decision"
  assert_present "$home/state/$id.meta" "refused completion must preserve investigation metadata"
  assert_grep "REFUSED" "$home/teardown.err" "refusal must be explicit"
  pass "report-only unresolved decision is reproduced and completion refuses before loss"
}

tasks_in() {  # <home> <sq-tasks args...>
  local home=$1
  shift
  (cd "$home" && tasks-axi "$@")
}

run_decisions() {  # <home> <command args...>
  local home=$1
  shift
  PATH="$home/fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" \
    SQUAD_BASE="$home" SQUAD_STATE_OVERRIDE="$home/state" SQUAD_DATA_OVERRIDE="$home/data" \
    SQUAD_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/sq-decision-hold.sh" "$@"
}

write_origin_meta() {  # <home> <id> [kind]
  local home=$1 id=$2 kind=${3:-recon}
  fm_write_meta "$home/state/$id.meta" \
    "window=Squad:sq-$id" \
    "worktree=$home/projects/missing-$id" \
    "project=$home/projects/sample" \
    "harness=codex" \
    "kind=$kind" \
    "mode=$kind"
}

test_structured_holds_survive_teardown_and_route_resolution() {
  local home id route_hold access_hold before after json open show
  home=$(make_home durable-lifecycle)
  id=sample-systems-review
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Investigate sample systems" --kind recon --repo sample --start >/dev/null \
    || fail "could not create investigation backlog fixture"
  write_origin_meta "$home" "$id"
  cat > "$home/state/$id.status" <<'EOF'
needs-decision [key=route]: choose route north or route south
needs-decision [key=access]: choose open or restricted sample access
done: report and visual review complete
EOF
  cat > "$home/data/$id/report.md" <<'EOF'
# Sample systems review

Two choices remain unresolved: the route and the sample access level.
A separate recommendation is already resolved and requires no commander action.
EOF

  if run_decisions "$home" complete "$id" route access > "$home/early-complete.out" 2> "$home/early-complete.err"; then
    fail "completion succeeded before unresolved decisions had commander holds"
  fi
  assert_no_grep "decisions_reviewed=1" "$home/state/$id.meta" \
    "failed completion recorded a false completion attestation"

  route_hold=$(run_decisions "$home" hold "$id" route \
    --title "Choose the sample route" --reason "commander route choice pending" --repo sample) \
    || fail "could not register route hold"
  [ "$route_hold" = "$id-decision-route" ] || fail "route hold identity was not deterministic: $route_hold"
  run_decisions "$home" hold "$id" route \
    --title "Choose the sample route" --reason "commander route choice pending" --repo sample >/dev/null \
    || fail "idempotent hold retry failed"
  if run_decisions "$home" complete "$id" route access > "$home/partial-complete.out" 2> "$home/partial-complete.err"; then
    fail "completion succeeded while one of two distinct decisions lacked a hold"
  fi
  access_hold=$(run_decisions "$home" hold "$id" access \
    --title "Choose the sample access level" --reason "commander access choice pending" --repo sample) \
    || fail "could not register access hold"
  [ "$access_hold" = "$id-decision-access" ] || fail "access hold identity was not distinct: $access_hold"
  [ "$(grep -cE "^- \[ \] $route_hold -" "$home/data/backlog.md")" = 1 ] \
    || fail "idempotent retry duplicated the route hold"
  [ "$(grep -cE "^- \[ \] $access_hold -" "$home/data/backlog.md")" = 1 ] \
    || fail "second decision did not retain one distinct backlog identity"

  run_decisions "$home" complete "$id" route access >/dev/null \
    || fail "shared investigation completion gate failed"
  assert_grep "decisions_reviewed=1" "$home/state/$id.meta" "completion attestation missing"
  assert_grep "decision_keys=access,route" "$home/state/$id.meta" "decision inventory was not deterministic"
  open=$(bash -c '. "$1"; status_open_decisions "$2"' _ \
    "$ROOT/bin/sq-classify-lib.sh" "$home/state/$id.status")
  [ -z "$open" ] || fail "commander-held transfer did not close duplicate live status decisions: $open"

  before=$(shasum -a 256 "$home/data/backlog.md" | awk '{print $1}')
  json=$(run_bearings "$home") || fail "Sitrep failed with commander-held decisions"
  after=$(shasum -a 256 "$home/data/backlog.md" | awk '{print $1}')
  [ "$before" = "$after" ] || fail "Sitrep mutated the authoritative backlog"
  printf '%s' "$json" | jq -e --arg route "$route_hold" --arg access "$access_hold" '
    (.decisions_open | any(.id == $route and .verb == "commander-hold" and .owner == "(main)"))
      and (.decisions_open | any(.id == $access and .verb == "commander-hold" and .owner == "(main)"))
      and (.gates | any(.id == $route or .id == $access) | not)
  ' >/dev/null || fail "Sitrep did not surface structured commander holds: $json"

  run_teardown "$home" "$id" >/dev/null 2> "$home/teardown.err" \
    || fail "reviewed investigation teardown failed: $(cat "$home/teardown.err")"
  tasks_in "$home" "done" "$id" --report "data/$id/report.md" --keep 0 >/dev/null \
    || fail "could not archive completed investigation"
  ! grep -E "^- \[[ x]\] $id -" "$home/data/backlog.md" >/dev/null \
    || fail "origin remained in the live backlog after archival"
  grep -E "^- \[x\] $id -" "$home/data/done-archive.md" >/dev/null \
    || fail "origin was not durably archived"
  json=$(run_bearings "$home") || fail "Sitrep failed after source teardown and archival"
  printf '%s' "$json" | jq -e --arg route "$route_hold" --arg access "$access_hold" '
    (.decisions_open | any(.id == $route and .verb == "commander-hold"))
      and (.decisions_open | any(.id == $access and .verb == "commander-hold"))
      and (.in_flight | any(.id == "sample-systems-review") | not)
  ' >/dev/null || fail "teardown or archival erased a commander-held decision: $json"

  tasks_in "$home" add sample-route-implementation "Apply the selected sample route" \
    --kind ship --repo sample >/dev/null \
    || fail "could not create dependent work fixture"
  printf 'Use route north for the sample system.\n' > "$home/route-decision.txt"
  if run_decisions "$home" resolve "$id" route --decision-file "$home/route-decision.txt" \
    --routed-to sample-route-implementation > "$home/early-resolve.out" 2> "$home/early-resolve.err"; then
    fail "commander hold closed before dependent work had a durable routing edge"
  fi
  show=$(tasks_in "$home" show "$route_hold" --full)
  assert_contains "$show" "state: queued" "failed routing attempt closed the hold"
  assert_contains "$show" "held: yes" "failed routing attempt released the hold"
  tasks_in "$home" block sample-route-implementation --by "$route_hold" >/dev/null \
    || fail "could not route dependent work behind the decision hold"
  tasks_in "$home" add sample-route-followup "Check the selected sample route" \
    --kind ship --repo sample --blocked-by "$route_hold" >/dev/null \
    || fail "could not create second dependent work fixture"
  cat > "$home/fakebin/tasks-axi" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = unblock ] && [ "${2:-}" = sample-route-implementation ] \
  && [ ! -f "$SQUAD_BASE/unblock-failed-once" ]; then
  : > "$SQUAD_BASE/unblock-failed-once"
  exit 1
fi
exec "$REAL_TASKS_AXI" "$@"
EOF
  chmod +x "$home/fakebin/tasks-axi"
  if run_decisions "$home" resolve "$id" route --decision-file "$home/route-decision.txt" \
    --routed-to sample-route-implementation --routed-to sample-route-followup \
    > "$home/partial-route.out" 2> "$home/partial-route.err"; then
    fail "resolution succeeded after a partial dependent-routing failure"
  fi
  show=$(tasks_in "$home" show "$route_hold" --full)
  assert_contains "$show" "state: queued" "partial routing failure closed the hold"
  show=$(tasks_in "$home" show sample-route-followup --full)
  assert_contains "$show" "blocked: no" "partial routing fixture did not release its first dependent"
  show=$(tasks_in "$home" show sample-route-implementation --full)
  assert_contains "$show" "blocked: yes" "partial routing fixture unexpectedly released its second dependent"
  if run_decisions "$home" resolve "$id" route --decision-file "$home/route-decision.txt" \
    --routed-to sample-route-followup > "$home/reduced-retry.out" 2> "$home/reduced-retry.err"; then
    fail "partial resolution retry accepted a reduced routed task set"
  fi
  printf 'Use route south for the sample system.\n' > "$home/changed-route-decision.txt"
  if run_decisions "$home" resolve "$id" route --decision-file "$home/changed-route-decision.txt" \
    --routed-to sample-route-implementation --routed-to sample-route-followup \
    > "$home/partial-drifted-decision.out" 2> "$home/partial-drifted-decision.err"; then
    fail "partial resolution retry accepted a different commander decision"
  fi
  tasks_in "$home" "done" sample-route-followup >/dev/null \
    || fail "could not complete already-routed dependent work"
  run_decisions "$home" resolve "$id" route --decision-file "$home/route-decision.txt" \
    --routed-to sample-route-implementation --routed-to sample-route-followup >/dev/null \
    || fail "could not resume and complete partial decision routing"
  run_decisions "$home" resolve "$id" route --decision-file "$home/route-decision.txt" \
    --routed-to sample-route-implementation --routed-to sample-route-followup >/dev/null \
    || fail "identical resolution retry was not idempotent"
  if run_decisions "$home" resolve "$id" route --decision-file "$home/changed-route-decision.txt" \
    --routed-to sample-route-implementation --routed-to sample-route-followup \
    > "$home/drifted-decision.out" 2> "$home/drifted-decision.err"; then
    fail "resolution retry accepted a different commander decision"
  fi
  if run_decisions "$home" resolve "$id" route --decision-file "$home/route-decision.txt" \
    --routed-to sample-route-implementation \
    > "$home/drifted-routes.out" 2> "$home/drifted-routes.err"; then
    fail "resolution retry accepted a different routed task set"
  fi
  show=$(tasks_in "$home" show "$route_hold" --full)
  assert_contains "$show" "state: done" "resolved hold did not close"
  assert_contains "$show" "Resolution recorded by sq-decision-hold" "resolved hold lost the decision record"
  show=$(tasks_in "$home" show sample-route-implementation --full)
  assert_contains "$show" "blocked: no" "recorded decision did not release dependent work"
  json=$(run_bearings "$home") || fail "Sitrep failed after decision resolution"
  printf '%s' "$json" | jq -e --arg route "$route_hold" --arg access "$access_hold" '
    (.decisions_open | any(.id == $route) | not)
      and (.decisions_open | any(.id == $access and .verb == "commander-hold"))
      and (.gates | any(.id == "sample-route-implementation"))
      and (.decisions_open | any(.id == "sample-systems-review") | not)
  ' >/dev/null || fail "resolved or decision-like report prose produced a false hold: $json"
  pass "commander holds are idempotent, distinct, teardown-safe, Sitrep-visible, and durably routed before close"
}

test_scout_teardown_always_requires_inventory_verification() {
  local home id
  home=$(make_home unconditional-teardown)
  id=sample-absent-review
  mkdir -p "$home/data/$id"
  write_origin_meta "$home" "$id"
  printf '# Sample absent review\n\nNo decision inventory was recorded.\n' > "$home/data/$id/report.md"
  if run_teardown "$home" "$id" > "$home/absent-teardown.out" 2> "$home/absent-teardown.err"; then
    fail "recon teardown skipped verification when its backlog task was absent"
  fi
  assert_present "$home/state/$id.meta" "refused absent-task teardown removed metadata"

  home=$(make_home unavailable-teardown)
  id=sample-unavailable-review
  mkdir -p "$home/data/$id"
  write_origin_meta "$home" "$id"
  printf '# Sample unavailable review\n\nNo decision inventory was recorded.\n' > "$home/data/$id/report.md"
  cat > "$home/fakebin/tasks-axi" <<'EOF'
#!/usr/bin/env bash
exit 127
EOF
  chmod +x "$home/fakebin/tasks-axi"
  if run_teardown "$home" "$id" > "$home/unavailable-teardown.out" 2> "$home/unavailable-teardown.err"; then
    fail "recon teardown skipped verification when sq-tasks was unavailable"
  fi
  assert_present "$home/state/$id.meta" "refused unavailable-task teardown removed metadata"
  pass "non-forced recon teardown always requires durable inventory verification"
}

test_origin_slug_validation_precedes_path_construction() {
  local home escaped
  home=$(make_home origin-validation)
  escaped="$home/escaped-origin.meta"
  printf 'sentinel=unchanged\n' > "$escaped"
  if run_decisions "$home" complete ../escaped-origin --none \
    > "$home/invalid-complete.out" 2> "$home/invalid-complete.err"; then
    fail "completion accepted an origin path traversal"
  fi
  if run_decisions "$home" verify ../escaped-origin \
    > "$home/invalid-verify.out" 2> "$home/invalid-verify.err"; then
    fail "verification accepted an origin path traversal"
  fi
  [ "$(cat "$escaped")" = "sentinel=unchanged" ] \
    || fail "invalid origin changed metadata outside the state directory"
  pass "completion and verification validate origins before constructing paths"
}

test_visual_review_uses_shared_completion_owner() {
  local home id hold json
  home=$(make_home visual-review)
  id=sample-board-review
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Review the sample board" --kind recon --repo sample --start >/dev/null
  write_origin_meta "$home" "$id"
  printf 'done: investigation complete\n' > "$home/state/$id.status"
  printf '# Sample board investigation\n\nThe initial findings need no commander choice.\n' > "$home/data/$id/report.md"
  run_decisions "$home" complete "$id" --none >/dev/null \
    || fail "initial investigation could not pass the shared completion owner"
  run_teardown "$home" "$id" >/dev/null 2> "$home/visual-teardown.err" \
    || fail "completed investigation teardown failed: $(cat "$home/visual-teardown.err")"
  tasks_in "$home" "done" "$id" --report "data/$id/report.md" --keep 0 >/dev/null

  mkdir -p "$home/.sq-report"
  printf '<html><body>Synthetic sample board</body></html>\n' > "$home/.sq-report/sample-board.html"
  hold=$(run_decisions "$home" hold "$id" layout \
    --title "Choose the sample layout" --reason "commander layout choice pending" --repo sample) \
    || fail "post-teardown visual review could not use the shared hold owner"
  run_decisions "$home" complete "$id" layout >/dev/null \
    || fail "post-teardown visual review could not use the shared completion owner"
  [ "$hold" = "$id-decision-layout" ] || fail "visual review used a separate identity policy"
  json=$(run_bearings "$home") || fail "Sitrep failed after the ended visual review"
  printf '%s' "$json" | jq -e --arg hold "$hold" '
    .decisions_open | any(.id == $hold and .verb == "commander-hold")
  ' >/dev/null || fail "ended visual review did not leave its durable Commander Call: $json"
  [ ! -e "$home/data/visual-review-decisions.json" ] \
    || fail "visual review created a second decision database"
  pass "ended visual review follows the same decision-hold completion owner"
}

test_none_inventory_and_resolved_prose_do_not_create_holds() {
  local home id json
  home=$(make_home no-false-holds)
  id=sample-resolved-review
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Review a resolved sample finding" --kind recon --repo sample --start >/dev/null
  write_origin_meta "$home" "$id"
  printf 'resolved [key=old-choice]: the sample choice was already recorded\ndone: report complete\n' \
    > "$home/state/$id.status"
  cat > "$home/data/$id/report.md" <<'EOF'
# Resolved sample finding

Decision record: the earlier choice is resolved.
The recommendation is informational and needs no commander action.
EOF
  run_decisions "$home" complete "$id" --none >/dev/null \
    || fail "explicit no-decision inventory failed"
  json=$(run_bearings "$home") || fail "Sitrep failed for no-decision inventory"
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.id | startswith("sample-resolved-review")) | not)
  ' >/dev/null || fail "resolved findings or decision-like prose created a false hold: $json"
  pass "resolved findings and decision-like prose do not create false holds"
}

test_terminal_single_owner_status_decision_does_not_block_empty_inventory() {
  local home id open XO
  home=$(make_home stale-terminal-decision)
  id=sample-terminal-review
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Review a terminal sample finding" --kind recon --repo sample --start >/dev/null
  write_origin_meta "$home" "$id"
  printf 'needs-decision [key=default]: choose route A or route B\ndone: report complete\n' \
    > "$home/state/$id.status"
  printf '# Terminal sample review\n\nNo unresolved commander choice remains.\n' > "$home/data/$id/report.md"
  open=$(bash -c '. "$1"; status_open_decisions "$2"' _ \
    "$ROOT/bin/sq-classify-lib.sh" "$home/state/$id.status")
  assert_contains "$open" "default" "fixture must retain the raw stale status decision"
  run_decisions "$home" complete "$id" --none >/dev/null \
    || fail "terminal single-owner stale status decision blocked empty inventory completion"
  run_decisions "$home" verify "$id" >/dev/null \
    || fail "terminal single-owner stale status decision blocked inventory verification"
  run_teardown "$home" "$id" >/dev/null 2> "$home/terminal-teardown.err" \
    || fail "terminal single-owner stale status decision blocked teardown: $(cat "$home/terminal-teardown.err")"

  XO=sample-XO
  write_origin_meta "$home" "$XO" xo
  printf 'needs-decision [key=route]: choose route A or route B\ndone: heartbeat complete\n' \
    > "$home/state/$XO.status"
  if run_decisions "$home" complete "$XO" --none \
    > "$home/XO-terminal.out" 2> "$home/XO-terminal.err"; then
    fail "XO terminal status decision was incorrectly cleared"
  fi
  pass "terminal single-owner stale status decisions do not block empty inventory"
}

# Regression for the writer side of the same ledger: both commander-held
# writers (the transfer line and the complete --none close) must start their
# line on its own physical record when the ledger's final record is
# unterminated, so the fold can see the close.
test_complete_separates_unterminated_status_records() {
  local home id hold status expected open
  home=$(make_home unterminated-transfer)
  id=sample-unterminated-review
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Review unterminated status sample" --kind recon --repo sample --start >/dev/null \
    || fail "could not create investigation backlog fixture"
  write_origin_meta "$home" "$id"
  hold=$(run_decisions "$home" hold "$id" route \
    --title "Choose the sample route" --reason "commander route choice pending" --repo sample) \
    || fail "could not register route hold"
  status="$home/state/$id.status"
  printf 'needs-decision [key=route]: choose route north or route south' > "$status"
  assert_contains "$(bash -c '. "$1"; status_open_decisions "$2"' _ \
    "$ROOT/bin/sq-classify-lib.sh" "$status")" $'route\tneeds-decision' \
    "precondition: the unterminated record should open a decision"

  run_decisions "$home" complete "$id" route >/dev/null \
    || fail "completion over an unterminated status ledger failed"
  expected="$TMP_ROOT/unterminated-transfer.expected"
  printf 'needs-decision [key=route]: choose route north or route south\ncommander-held [key=route]: tracked by %s\n' \
    "$hold" > "$expected"
  cmp -s "$expected" "$status" \
    || fail "the commander-held transfer folded into the unterminated record: $(cat "$status")"
  open=$(bash -c '. "$1"; status_open_decisions "$2"' _ "$ROOT/bin/sq-classify-lib.sh" "$status")
  [ -z "$open" ] || fail "the transferred decision stayed open: $open"
  pass "complete separates an unterminated record when transferring a decision"

  home=$(make_home unterminated-none)
  id=sample-unterminated-none
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Review stale sample decision" --kind recon --repo sample --start >/dev/null \
    || fail "could not create investigation backlog fixture"
  write_origin_meta "$home" "$id"
  status="$home/state/$id.status"
  printf 'needs-decision [key=default]: choose route A or route B\ndone: report complete' > "$status"

  run_decisions "$home" complete "$id" --none >/dev/null \
    || fail "no-decision completion over an unterminated status ledger failed"
  expected="$TMP_ROOT/unterminated-none.expected"
  printf 'needs-decision [key=default]: choose route A or route B\ndone: report complete\ncommander-held [key=default]: closed by complete --none\n' \
    > "$expected"
  cmp -s "$expected" "$status" \
    || fail "the complete --none close folded into the unterminated record: $(cat "$status")"
  open=$(bash -c '. "$1"; status_open_decisions "$2"' _ "$ROOT/bin/sq-classify-lib.sh" "$status")
  [ -z "$open" ] || fail "the stale decision stayed open after the --none close: $open"
  pass "complete --none separates an unterminated final status record"
}

test_XO_hold_stays_in_authoritative_home() {
  local parent mate origin hold json
  parent=$(make_home main-routing)
  mate="$TMP_ROOT/sample-mate-home"
  mkdir -p "$mate/data" "$mate/state" "$mate/config" "$mate/projects" "$mate/bin"
  cp "$ROOT/.tasks.toml" "$mate/.tasks.toml"
  printf '# Synthetic XO home\n' > "$mate/AGENTS.md"
  printf 'sample-mate\n' > "$mate/.sq-xo-home"
  cat > "$mate/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
  fakebin=$(fm_fakebin "$mate")
  fm_fake_exit0 "$fakebin" tmux fob drill gh sq-gh
  origin=sample-mate-review
  mkdir -p "$mate/data/$origin"
  tasks_in "$mate" add "$origin" "Investigate XO sample" --kind recon --repo sample --start >/dev/null
  write_origin_meta "$mate" "$origin"
  printf 'done: report and visual review complete\n' > "$mate/state/$origin.status"
  printf '# Sample XO review\n\nOne commander choice remains.\n' > "$mate/data/$origin/report.md"
  hold=$(run_decisions "$mate" hold "$origin" release \
    --title "Choose the sample release" --reason "commander release choice pending" --repo sample) \
    || fail "XO-owned hold creation failed"
  run_decisions "$mate" complete "$origin" release >/dev/null \
    || fail "XO-owned completion failed"
  run_teardown "$mate" "$origin" >/dev/null 2> "$mate/teardown.err" \
    || fail "XO investigation teardown failed: $(cat "$mate/teardown.err")"
  tasks_in "$mate" "done" "$origin" --report "data/$origin/report.md" --keep 0 >/dev/null

  printf -- '- sample-mate - synthetic scope (home: %s; scope: sample reviews; projects: sample; added 2026-07-14)\n' \
    "$mate" > "$parent/data/XOs.md"
  fm_write_XO_meta "$parent/state/sample-mate.meta" "$mate" \
    "Squad:sq-sample-mate" sample
  json=$(run_bearings "$parent") || fail "parent Sitrep could not read XO hold"
  printf '%s' "$json" | jq -e --arg hold "$hold" '
    .decisions_open | any(.owner == "sample-mate" and .verb == "commander-hold" and (.id | endswith($hold)))
  ' >/dev/null || fail "XO commander hold did not surface with authoritative owner: $json"
  assert_no_grep "$hold" "$parent/data/backlog.md" "XO hold leaked into the main backlog"
  assert_grep "$hold" "$mate/data/backlog.md" "XO hold left its authoritative backlog"
  pass "main-home and XO-home commander holds remain correctly routed"
}

# sq-tasks quotes multi-entry blocked_by values as "a,b,c". resolve must strip
# those surrounding quotes before comma-boundary membership so the first and last
# list elements match, not only middle elements.
test_resolve_matches_quoted_blocked_by_edges() {
  local home origin hold_first hold_mid hold_last hold_absent show
  home=$(make_home quoted-blocked-by-edges)
  origin=sample-quote-review
  mkdir -p "$home/data/$origin"
  tasks_in "$home" add "$origin" "Quoted blocked_by edge review" --kind recon --repo sample --start >/dev/null \
    || fail "could not create quote-edge origin"
  write_origin_meta "$home" "$origin"
  printf 'done: report complete\n' > "$home/state/$origin.status"
  printf '# Quote edge review\n\nThree edge decisions and one absent control.\n' > "$home/data/$origin/report.md"

  hold_first=$(run_decisions "$home" hold "$origin" edge-first \
    --title "First edge decision" --reason "commander first pending" --repo sample) \
    || fail "could not register first-edge hold"
  hold_mid=$(run_decisions "$home" hold "$origin" edge-mid \
    --title "Middle edge decision" --reason "commander mid pending" --repo sample) \
    || fail "could not register mid-edge hold"
  hold_last=$(run_decisions "$home" hold "$origin" edge-last \
    --title "Last edge decision" --reason "commander last pending" --repo sample) \
    || fail "could not register last-edge hold"
  hold_absent=$(run_decisions "$home" hold "$origin" edge-absent \
    --title "Absent edge decision" --reason "commander absent pending" --repo sample) \
    || fail "could not register absent-edge hold"

  tasks_in "$home" add pad-a "Pad A" --kind ship --repo sample >/dev/null \
    || fail "could not create pad-a blocker"
  tasks_in "$home" add pad-b "Pad B" --kind ship --repo sample >/dev/null \
    || fail "could not create pad-b blocker"

  tasks_in "$home" add dep-first "Dep first position" --kind ship --repo sample >/dev/null \
    || fail "could not create first-position dependent"
  tasks_in "$home" block dep-first --by "$hold_first" >/dev/null || fail "could not block dep-first by first hold"
  tasks_in "$home" block dep-first --by pad-a >/dev/null || fail "could not block dep-first by pad-a"
  tasks_in "$home" block dep-first --by pad-b >/dev/null || fail "could not block dep-first by pad-b"
  show=$(tasks_in "$home" show dep-first --full)
  assert_contains "$show" "blocked_by: \"$hold_first,pad-a,pad-b\"" \
    "first-position fixture must quote multi-entry blocked_by"
  printf 'Decide first edge.\n' > "$home/d-first.txt"
  if ! run_decisions "$home" resolve "$origin" edge-first --decision-file "$home/d-first.txt" \
    --routed-to dep-first > "$home/first.out" 2> "$home/first.err"; then
    fail "resolve failed when hold id is FIRST in quoted blocked_by: $(cat "$home/first.err")"
  fi

  tasks_in "$home" add dep-mid "Dep mid position" --kind ship --repo sample >/dev/null \
    || fail "could not create mid-position dependent"
  tasks_in "$home" block dep-mid --by pad-a >/dev/null || fail "could not block dep-mid by pad-a"
  tasks_in "$home" block dep-mid --by "$hold_mid" >/dev/null || fail "could not block dep-mid by mid hold"
  tasks_in "$home" block dep-mid --by pad-b >/dev/null || fail "could not block dep-mid by pad-b"
  show=$(tasks_in "$home" show dep-mid --full)
  assert_contains "$show" "blocked_by: \"pad-a,$hold_mid,pad-b\"" \
    "middle-position fixture must quote multi-entry blocked_by"
  printf 'Decide mid edge.\n' > "$home/d-mid.txt"
  if ! run_decisions "$home" resolve "$origin" edge-mid --decision-file "$home/d-mid.txt" \
    --routed-to dep-mid > "$home/mid.out" 2> "$home/mid.err"; then
    fail "resolve failed when hold id is MIDDLE in quoted blocked_by: $(cat "$home/mid.err")"
  fi

  tasks_in "$home" add dep-last "Dep last position" --kind ship --repo sample >/dev/null \
    || fail "could not create last-position dependent"
  tasks_in "$home" block dep-last --by pad-a >/dev/null || fail "could not block dep-last by pad-a"
  tasks_in "$home" block dep-last --by pad-b >/dev/null || fail "could not block dep-last by pad-b"
  tasks_in "$home" block dep-last --by "$hold_last" >/dev/null || fail "could not block dep-last by last hold"
  show=$(tasks_in "$home" show dep-last --full)
  assert_contains "$show" "blocked_by: \"pad-a,pad-b,$hold_last\"" \
    "last-position fixture must quote multi-entry blocked_by"
  printf 'Decide last edge.\n' > "$home/d-last.txt"
  if ! run_decisions "$home" resolve "$origin" edge-last --decision-file "$home/d-last.txt" \
    --routed-to dep-last > "$home/last.out" 2> "$home/last.err"; then
    fail "resolve failed when hold id is LAST in quoted blocked_by: $(cat "$home/last.err")"
  fi

  tasks_in "$home" add dep-absent "Dep absent control" --kind ship --repo sample >/dev/null \
    || fail "could not create absent-control dependent"
  tasks_in "$home" block dep-absent --by pad-a >/dev/null || fail "could not block dep-absent by pad-a"
  tasks_in "$home" block dep-absent --by pad-b >/dev/null || fail "could not block dep-absent by pad-b"
  show=$(tasks_in "$home" show dep-absent --full)
  assert_contains "$show" "blocked_by: \"pad-a,pad-b\"" \
    "absent-control fixture must quote multi-entry blocked_by without the hold id"
  printf 'Decide absent edge.\n' > "$home/d-absent.txt"
  if run_decisions "$home" resolve "$origin" edge-absent --decision-file "$home/d-absent.txt" \
    --routed-to dep-absent > "$home/absent.out" 2> "$home/absent.err"; then
    fail "resolve succeeded when hold id is genuinely absent from blocked_by"
  fi
  assert_grep "not durably blocked by" "$home/absent.err" \
    "absent id must fail with durable-block error"
  show=$(tasks_in "$home" show "$hold_absent" --full)
  assert_contains "$show" "state: queued" "failed absent resolve must leave the hold open"
  assert_contains "$show" "held: yes" "failed absent resolve must leave the hold held"

  pass "resolve matches first/middle/last in quoted blocked_by and rejects a genuinely absent id"
}

test_teardown_refuses_with_open_status_decisions() {
  local home id show json
  home=$(make_home teardown-open-decisions)
  id=sample-strike-decision
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Build the sample feature" --kind ship --repo sample --start >/dev/null \
    || fail "could not create strike task fixture"
  write_origin_meta "$home" "$id" ship
  # Status file has an OPEN decision - the defect case
  printf 'needs-decision [key=api-shape]: choose REST or GraphQL for the API\ndone: implementation complete\n' \
    > "$home/state/$id.status"

  # Verify the open decision is detected
  local open
  open=$(bash -c '. "$1"; status_open_decisions "$2"' _ \
    "$ROOT/bin/sq-classify-lib.sh" "$home/state/$id.status")
  [ -n "$open" ] || fail "fixture must have open decisions before teardown"
  assert_contains "$open" "api-shape" "open decisions must include the api-shape key"

  # Teardown must refuse because of the open decision
  set +e
  run_teardown "$home" "$id" > "$home/td-refused.out" 2> "$home/td-refused.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "teardown succeeded with open status decisions (defect not fixed)"
  assert_present "$home/state/$id.status" "refused teardown must preserve the status file"
  assert_present "$home/state/$id.meta" "refused teardown must preserve metadata"
  assert_grep "REFUSED" "$home/td-refused.err" "refusal must be explicit"
  assert_grep "open commander decisions" "$home/td-refused.err" "refusal must name the reason"

  # Now transfer the decision to a commander hold, which closes it in the fold
  local hold
  hold=$(run_decisions "$home" hold "$id" api-shape \
    --title "Choose the API shape" --reason "commander API choice pending" --repo sample) \
    || fail "could not register hold"
  run_decisions "$home" complete "$id" api-shape >/dev/null \
    || fail "could not complete inventory"

  # Verify the open decision is now closed in the fold
  open=$(bash -c '. "$1"; status_open_decisions "$2"' _ \
    "$ROOT/bin/sq-classify-lib.sh" "$home/state/$id.status")
  [ -z "$open" ] || fail "commander-held transfer did not close the status decision: $open"

  # Now teardown should succeed
  run_teardown "$home" "$id" >/dev/null 2> "$home/td-allowed.err" \
    || fail "teardown failed after decision was transferred to hold: $(cat "$home/td-allowed.err")"
  # The commander hold must survive
  show=$(tasks_in "$home" show "$hold" --full)
  assert_contains "$show" "state: queued" "commander hold must survive teardown"
  assert_contains "$show" "held: yes" "commander hold must remain held after teardown"

  pass "teardown refuses with open status decisions and succeeds after transfer"
}

test_reconcile_closes_moot_decision_with_evidence() {
  local home id hold show
  home=$(make_home reconcile-decision)
  id=sample-reconcile-review
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Review the sample system" --kind recon --repo sample --start >/dev/null \
    || fail "could not create recon fixture"
  write_origin_meta "$home" "$id"
  printf 'done: investigation complete\n' > "$home/state/$id.status"
  printf '# Sample review\n\nThe original choice is now moot.\n' > "$home/data/$id/report.md"

  # Create a hold
  hold=$(run_decisions "$home" hold "$id" layout \
    --title "Choose the sample layout" --reason "commander layout choice pending" --repo sample) \
    || fail "could not register hold"
  [ "$hold" = "$id-decision-layout" ] || fail "hold identity mismatch: $hold"
  run_decisions "$home" complete "$id" layout >/dev/null \
    || fail "could not complete inventory"

  # Verify the hold is active
  show=$(tasks_in "$home" show "$hold" --full)
  assert_contains "$show" "state: queued" "hold must be queued before reconcile"
  assert_contains "$show" "held: yes" "hold must be held before reconcile"

  # Create evidence file
  printf 'The sample layout question is moot because the project switched to a different framework.\n' \
    > "$home/reconcile-evidence.txt"

  # Reconcile the hold
  run_decisions "$home" reconcile "$id" layout \
    --evidence-file "$home/reconcile-evidence.txt" >/dev/null \
    || fail "reconcile failed"

  # Verify the hold is now resolved (done state)
  show=$(tasks_in "$home" show "$hold" --full)
  assert_contains "$show" "state: done" "reconciled hold must be done"
  assert_contains "$show" "Reconciliation recorded by sq-decision-hold" \
    "reconciled hold must carry reconciliation record"
  assert_contains "$show" "Reconciliation evidence:" \
    "reconciled hold must carry evidence"

  # Verify reconcile is idempotent
  run_decisions "$home" reconcile "$id" layout \
    --evidence-file "$home/reconcile-evidence.txt" >/dev/null \
    || fail "reconcile retry was not idempotent"

  # Verify the hold is still done after retry
  show=$(tasks_in "$home" show "$hold" --full)
  assert_contains "$show" "state: done" "reconciled hold must remain done after retry"

  # Verify verify_hold_resolved accepts the reconciliation format
  run_decisions "$home" verify "$id" >/dev/null \
    || fail "verify must accept a reconciled hold"

  # Verify verify_hold_durable accepts the reconciliation format
  # (re-run verify which calls verify_hold_durable internally)
  run_decisions "$home" verify "$id" >/dev/null \
    || fail "durable check must accept a reconciled hold"

  pass "reconcile closes a moot decision with evidence and is idempotent"
}

# Backlog retention prunes resolved Done records out of the live backlog and into
# the active home's done-archive.md. A decision answered and then archived is still
# durably answered, so the completion gate must count it exactly like a live one.
test_pruned_resolved_hold_satisfies_verify() {
  local home origin hold archive
  home=$(make_home pruned-resolved-hold)
  origin=sample-pruned-review
  mkdir -p "$home/data/$origin"
  tasks_in "$home" add "$origin" "Review the sample prune path" --kind recon --repo sample --start >/dev/null \
    || fail "could not create the prune-path origin"
  write_origin_meta "$home" "$origin"
  printf 'done: report complete\n' > "$home/state/$origin.status"
  printf '# Sample prune review\n\nOne commander choice remains.\n' > "$home/data/$origin/report.md"

  hold=$(run_decisions "$home" hold "$origin" layout \
    --title "Choose the sample layout" --reason "commander layout choice pending" --repo sample) \
    || fail "could not register the prune-path hold"
  run_decisions "$home" complete "$origin" layout >/dev/null \
    || fail "could not complete the prune-path inventory"
  tasks_in "$home" add sample-prune-followup "Apply the chosen sample layout" \
    --kind ship --repo sample --blocked-by "$hold" >/dev/null \
    || fail "could not create the prune-path dependent"
  printf 'Use the two-column layout.\n' > "$home/prune-decision.txt"
  run_decisions "$home" resolve "$origin" layout --decision-file "$home/prune-decision.txt" \
    --routed-to sample-prune-followup >/dev/null \
    || fail "could not resolve the prune-path hold"
  run_decisions "$home" verify "$origin" >/dev/null \
    || fail "verify refused a live resolved hold before retention pruned it"

  tasks_in "$home" prune --keep 0 >/dev/null || fail "could not prune the retained Done section"
  assert_no_grep "$hold" "$home/data/backlog.md" "the pruned hold stayed in the live backlog"
  archive="$home/data/done-archive.md"
  assert_present "$archive" "retention did not archive the pruned Done record"
  [ "$(grep -cE "^- \[x\] $hold - " "$archive")" = 1 ] \
    || fail "the archived Done record is not exactly one identity line: $(grep -E "^- \[x\] $hold" "$archive")"
  run_decisions "$home" verify "$origin" >/dev/null \
    || fail "verify refused a resolved hold that retention archived"
  : > "$archive"
  if run_decisions "$home" verify "$origin" > "$home/archive-removed.out" 2> "$home/archive-removed.err"; then
    fail "verify passed after the fixture archive was emptied"
  fi
  assert_grep "commander decision $hold is absent from" "$home/archive-removed.err" \
    "the active home's archive, not the checkout, must be the source of truth for an archived hold"
  pass "a resolved hold archived by retention still satisfies verify from the active home's data"
}

# The inventory can be larger than the retention window itself: a review that resolves
# more decisions than done_keep keeps leaves some records live and some archived at the
# same time. Every key must be counted from its own durable record, so the split must
# never decide whether the completion gate passes.
test_inventory_larger_than_retained_done_window_completes() {
  local home origin hold archive live archived n keys
  home=$(make_home inventory-over-retention)
  origin=sample-window-review
  mkdir -p "$home/data/$origin"
  tasks_in "$home" add "$origin" "Review the sample retention window" --kind recon --repo sample --start >/dev/null \
    || fail "could not create the retention-window origin"
  write_origin_meta "$home" "$origin"
  printf 'done: report complete\n' > "$home/state/$origin.status"
  printf '# Sample retention window review\n\nFour commander choices were made.\n' > "$home/data/$origin/report.md"

  # The retention window is the fixture's own config, not a --keep flag: four resolved
  # decisions against done_keep = 2 is exactly the shape that used to deadlock.
  cat > "$home/.tasks.toml" <<'EOF'
backend = "markdown"

[markdown]
path = "data/backlog.md"
archive = "data/done-archive.md"
done_keep = 2
EOF

  keys=()
  for n in 1 2 3 4; do
    hold=$(run_decisions "$home" hold "$origin" "topic-$n" \
      --title "Choose sample topic $n" --reason "commander choice $n pending" --repo sample) \
      || fail "could not register retention-window hold topic-$n"
    tasks_in "$home" add "sample-window-route-$n" "Apply sample topic $n" \
      --kind ship --repo sample --blocked-by "$hold" >/dev/null \
      || fail "could not create the retention-window dependent for topic-$n"
    printf 'Topic %s: use option A.\n' "$n" > "$home/window-decision-$n.txt"
    run_decisions "$home" resolve "$origin" "topic-$n" \
      --decision-file "$home/window-decision-$n.txt" \
      --routed-to "sample-window-route-$n" >/dev/null \
      || fail "could not resolve retention-window hold topic-$n"
    keys+=("topic-$n")
  done

  tasks_in "$home" prune >/dev/null \
    || fail "could not prune the fixture Done section to its retention window"
  archive="$home/data/done-archive.md"
  live=$(grep -cE "^- \[x\] $origin-decision-topic-" "$home/data/backlog.md" || true)
  archived=$(grep -cE "^- \[x\] $origin-decision-topic-" "$archive" || true)
  [ "$live" = 2 ] && [ "$archived" = 2 ] \
    || fail "precondition: retention must split 4 resolved decisions into 2 live and 2 archived (live=$live archived=$archived)"
  assert_grep "- [x] $origin-decision-topic-1 - " "$archive" \
    "precondition: the oldest resolved decision must be archived"
  assert_grep "- [x] $origin-decision-topic-4 - " "$home/data/backlog.md" \
    "precondition: the newest resolved decision must stay live"

  run_decisions "$home" complete "$origin" "${keys[@]}" > "$home/window-complete.out" \
    || fail "the completion gate refused an inventory larger than the retained Done window"
  for n in 1 2 3 4; do
    assert_grep "topic-$n" "$home/window-complete.out" \
      "the completion inventory must count the resolved key topic-$n"
  done
  run_decisions "$home" verify "$origin" >/dev/null \
    || fail "verify refused an inventory larger than the retained Done window"

  # The pass must come from each key's durable archived record, not from a gate that
  # stopped checking: emptying the archive has to reopen the archived half only.
  : > "$archive"
  if run_decisions "$home" verify "$origin" > "$home/window-emptied.out" 2> "$home/window-emptied.err"; then
    fail "verify accepted the inventory after the fixture archive was emptied"
  fi
  assert_grep "commander decision $origin-decision-topic-1 is absent from" "$home/window-emptied.err" \
    "the archived half of the inventory must still be verified against its durable record"
  pass "an inventory larger than the retained Done window completes and verifies from each record"
}

# Retention can archive the same identity more than once: an out-of-band close lands
# a marker-less block first, and a later recreated-and-resolved hold lands a second
# block that carries the resolution. The durable read must not stop at the first.
test_resolved_block_after_archived_out_of_band_close_still_verifies() {
  local home origin hold archive
  home=$(make_home archived-out-of-band-close)
  origin=sample-repeat-review
  mkdir -p "$home/data/$origin"
  tasks_in "$home" add "$origin" "Review the sample repeat path" --kind recon --repo sample --start >/dev/null \
    || fail "could not create the repeat-path origin"
  write_origin_meta "$home" "$origin"
  printf 'done: report complete\n' > "$home/state/$origin.status"
  printf '# Sample repeat review\n\nOne commander choice remains.\n' > "$home/data/$origin/report.md"

  hold=$(run_decisions "$home" hold "$origin" layout \
    --title "Choose the sample layout" --reason "commander layout choice pending" --repo sample) \
    || fail "could not register the repeat-path hold"
  run_decisions "$home" complete "$origin" layout >/dev/null \
    || fail "could not complete the repeat-path inventory"
  tasks_in "$home" add sample-repeat-followup "Apply the chosen sample layout" \
    --kind ship --repo sample --blocked-by "$hold" >/dev/null \
    || fail "could not create the repeat-path dependent"
  tasks_in "$home" "done" "$hold" >/dev/null \
    || fail "could not close the repeat-path hold out of band"
  tasks_in "$home" prune --keep 0 >/dev/null || fail "could not prune the out-of-band close"
  archive="$home/data/done-archive.md"
  assert_grep "- [x] $hold - " "$archive" \
    "precondition: the out-of-band close must be archived first"
  if run_decisions "$home" verify "$origin" > "$home/out-of-band.out" 2> "$home/out-of-band.err"; then
    fail "verify accepted a marker-less archived hold"
  fi

  run_decisions "$home" hold "$origin" layout \
    --title "Choose the sample layout" --reason "commander layout choice pending" --repo sample >/dev/null \
    || fail "could not recreate the pruned hold"
  printf 'Use the three-column layout.\n' > "$home/repeat-decision.txt"
  run_decisions "$home" resolve "$origin" layout --decision-file "$home/repeat-decision.txt" \
    --routed-to sample-repeat-followup >/dev/null \
    || fail "could not resolve the recreated hold"
  tasks_in "$home" prune --keep 0 >/dev/null || fail "could not prune the recreated resolved hold"
  [ "$(grep -cE "^- \[x\] $hold - " "$archive")" = 2 ] \
    || fail "precondition: retention must archive two blocks for one identity"
  run_decisions "$home" verify "$origin" >/dev/null \
    || fail "verify read only the first archived block for a recreated resolved hold"
  pass "a resolved archived block is found even after a marker-less block for the same identity"
}

# The gate must not be what stops teardown once the answered decision is archived:
# teardown must reach and finish its ordinary cleanup instead of refusing.
test_pruned_resolved_hold_reaches_teardown_ordinary_checks() {
  local home origin hold
  home=$(make_home pruned-resolved-teardown)
  origin=sample-pruned-teardown
  mkdir -p "$home/data/$origin"
  tasks_in "$home" add "$origin" "Review the sample teardown path" --kind recon --repo sample --start >/dev/null \
    || fail "could not create the prune-teardown origin"
  write_origin_meta "$home" "$origin"
  printf 'done: report complete\n' > "$home/state/$origin.status"
  printf '# Sample prune teardown review\n\nOne commander choice remains.\n' > "$home/data/$origin/report.md"

  hold=$(run_decisions "$home" hold "$origin" layout \
    --title "Choose the sample layout" --reason "commander layout choice pending" --repo sample) \
    || fail "could not register the prune-teardown hold"
  run_decisions "$home" complete "$origin" layout >/dev/null \
    || fail "could not complete the prune-teardown inventory"
  tasks_in "$home" add sample-teardown-followup "Apply the chosen sample layout" \
    --kind ship --repo sample --blocked-by "$hold" >/dev/null \
    || fail "could not create the prune-teardown dependent"
  printf 'Use the single-column layout.\n' > "$home/teardown-decision.txt"
  run_decisions "$home" resolve "$origin" layout --decision-file "$home/teardown-decision.txt" \
    --routed-to sample-teardown-followup >/dev/null \
    || fail "could not resolve the prune-teardown hold"
  tasks_in "$home" prune --keep 0 >/dev/null || fail "could not prune the retained Done section"
  assert_no_grep "$hold" "$home/data/backlog.md" "the pruned hold stayed in the live backlog"

  run_teardown "$home" "$origin" > "$home/pruned-teardown.out" 2> "$home/pruned-teardown.err" \
    || fail "teardown refused a pruned and resolved decision: $(cat "$home/pruned-teardown.err")"
  assert_no_grep "unresolved-decision completion gate" "$home/pruned-teardown.err" \
    "teardown stopped at the decision gate instead of its ordinary checks"
  assert_grep "teardown $origin complete" "$home/pruned-teardown.out" \
    "teardown did not finish its ordinary cleanup"
  assert_absent "$home/state/$origin.meta" "teardown left the finished task's metadata behind"
  pass "an archived resolved hold lets recon teardown reach its ordinary checks"
}

# Archiving must not become a blanket pass: a key that was never registered is
# still absent, and the refusal still names it.
test_never_registered_decision_still_fails_after_retention() {
  local home origin
  home=$(make_home never-registered-decision)
  origin=sample-unregistered-review
  mkdir -p "$home/data/$origin"
  tasks_in "$home" add "$origin" "Review an unregistered sample decision" --kind recon --repo sample --start >/dev/null \
    || fail "could not create the unregistered-decision origin"
  write_origin_meta "$home" "$origin"
  printf 'done: report complete\n' > "$home/state/$origin.status"
  printf '# Unregistered sample review\n\nThe inventory claims a decision nobody registered.\n' \
    > "$home/data/$origin/report.md"
  tasks_in "$home" add "$origin-decision-layout" "Archived sample layout choice" \
    --kind strike --repo sample >/dev/null || fail "could not create the archive fixture"
  tasks_in "$home" "done" "$origin-decision-layout" >/dev/null \
    || fail "could not close the archive fixture"
  tasks_in "$home" prune --keep 0 >/dev/null || fail "could not prune the archive fixture"
  assert_grep "- [x] $origin-decision-layout - " "$home/data/done-archive.md" \
    "precondition: a non-commander record must be archived for this control"
  printf 'decisions_reviewed=1\ndecision_keys=layout\n' >> "$home/state/$origin.meta"

  if run_decisions "$home" verify "$origin" > "$home/unregistered.out" 2> "$home/unregistered.err"; then
    fail "verify accepted a decision key that was never registered"
  fi
  assert_grep "$origin-decision-layout" "$home/unregistered.err" \
    "the refusal must name the unregistered decision key"
  pass "a never-registered decision still fails and the refusal names it"
}

# A live backlog card that is not an active commander hold, a Done card with no
# resolution record, and an archived identity that only starts with the requested
# one are three different things from a durably answered decision.
test_open_and_similar_records_still_fail_the_durable_check() {
  local home origin hold
  home=$(make_home open-and-similar-records)
  origin=sample-open-review
  mkdir -p "$home/data/$origin"
  tasks_in "$home" add "$origin" "Review an open sample decision" --kind recon --repo sample --start >/dev/null \
    || fail "could not create the open-decision origin"
  write_origin_meta "$home" "$origin"
  printf 'done: report complete\n' > "$home/state/$origin.status"
  printf '# Open sample review\n\nOne commander choice remains.\n' > "$home/data/$origin/report.md"
  tasks_in "$home" add "$origin-decision-layout" "Unheld sample layout choice" \
    --kind commander --repo sample >/dev/null || fail "could not create the open-card fixture"
  printf 'decisions_reviewed=1\ndecision_keys=layout\n' >> "$home/state/$origin.meta"
  if run_decisions "$home" verify "$origin" > "$home/open.out" 2> "$home/open.err"; then
    fail "verify accepted a present and open card that is not an active commander hold"
  fi
  assert_grep "neither actively held nor durably resolved" "$home/open.err" \
    "the open non-hold refusal changed"

  home=$(make_home done-without-resolution)
  origin=sample-unresolved-done
  mkdir -p "$home/data/$origin"
  tasks_in "$home" add "$origin" "Review a done sample decision" --kind recon --repo sample --start >/dev/null \
    || fail "could not create the done-decision origin"
  write_origin_meta "$home" "$origin"
  printf 'done: report complete\n' > "$home/state/$origin.status"
  printf '# Done sample review\n\nOne commander choice remains.\n' > "$home/data/$origin/report.md"
  tasks_in "$home" add "$origin-decision-layout" "Resolved sample layout choice" \
    --kind commander --repo sample >/dev/null || fail "could not create the done-card fixture"
  tasks_in "$home" "done" "$origin-decision-layout" >/dev/null \
    || fail "could not close the done-card fixture"
  printf 'decisions_reviewed=1\ndecision_keys=layout\n' >> "$home/state/$origin.meta"
  if run_decisions "$home" verify "$origin" > "$home/done.out" 2> "$home/done.err"; then
    fail "verify accepted a Done card that records no resolution"
  fi
  assert_grep "neither actively held nor durably resolved" "$home/done.err" \
    "the unresolved Done refusal changed"

  home=$(make_home archived-similar-identity)
  origin=sample-prefix-review
  mkdir -p "$home/data/$origin"
  tasks_in "$home" add "$origin" "Review a prefix sample decision" --kind recon --repo sample --start >/dev/null \
    || fail "could not create the prefix origin"
  write_origin_meta "$home" "$origin"
  printf 'done: report complete\n' > "$home/state/$origin.status"
  printf '# Prefix sample review\n\nOne commander choice remains.\n' > "$home/data/$origin/report.md"
  hold=$(run_decisions "$home" hold "$origin" layout-extra \
    --title "Choose the extra sample layout" --reason "commander layout choice pending" --repo sample) \
    || fail "could not register the prefix hold"
  [ "$hold" = "$origin-decision-layout-extra" ] || fail "prefix hold identity was not deterministic: $hold"
  tasks_in "$home" add sample-prefix-followup "Apply the chosen sample layout" \
    --kind ship --repo sample --blocked-by "$hold" >/dev/null \
    || fail "could not create the prefix dependent"
  printf 'Use the drei-column layout.\n' > "$home/prefix-decision.txt"
  run_decisions "$home" resolve "$origin" layout-extra --decision-file "$home/prefix-decision.txt" \
    --routed-to sample-prefix-followup >/dev/null \
    || fail "could not resolve the prefix hold"
  tasks_in "$home" prune --keep 0 >/dev/null || fail "could not prune the prefix Done section"
  assert_no_grep "$hold" "$home/data/backlog.md" "the pruned prefix hold stayed in the live backlog"
  assert_grep "- [x] $hold - " "$home/data/done-archive.md" \
    "precondition: a resolved similar identity must be archived"
  printf 'decisions_reviewed=1\ndecision_keys=layout\n' >> "$home/state/$origin.meta"
  if run_decisions "$home" verify "$origin" > "$home/prefix.out" 2> "$home/prefix.err"; then
    fail "verify accepted an archived identity that merely starts with the requested one"
  fi
  assert_grep "commander decision $origin-decision-layout is absent from" "$home/prefix.err" \
    "the refusal must name the requested identity, not the similar archived one"
  pass "open, unresolved Done, and merely similar archived records all still fail the durable check"
}

test_uninventoried_report_decision_refuses_completion

test_scout_teardown_always_requires_inventory_verification
test_structured_holds_survive_teardown_and_route_resolution
test_origin_slug_validation_precedes_path_construction
test_visual_review_uses_shared_completion_owner
test_none_inventory_and_resolved_prose_do_not_create_holds
test_terminal_single_owner_status_decision_does_not_block_empty_inventory
test_complete_separates_unterminated_status_records
test_XO_hold_stays_in_authoritative_home
test_resolve_matches_quoted_blocked_by_edges
test_teardown_refuses_with_open_status_decisions
test_reconcile_closes_moot_decision_with_evidence
test_pruned_resolved_hold_satisfies_verify
test_inventory_larger_than_retained_done_window_completes
test_resolved_block_after_archived_out_of_band_close_still_verifies
test_pruned_resolved_hold_reaches_teardown_ordinary_checks
test_never_registered_decision_still_fails_after_retention
test_open_and_similar_records_still_fail_the_durable_check
