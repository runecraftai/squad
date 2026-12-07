#!/usr/bin/env bash
# Merge a task's PR only after sq-gh has freshly read its head, checks, and
# mergeability, comparing against a recorded head when present and binding
# the merge to the fresh SHA otherwise.
# Record pr= and pr_head= through bin/sq-pr-check.sh only after merge succeeds.
# A successful merge command is not itself a landing: its own confirmation read
# can arrive before GitHub updates the pull request, so a queued, unconfirmed, or
# otherwise unclear result is re-read with backoff until GitHub reports the pull
# request MERGED, and only a confirmed merge refreshes task metadata. A merge
# GitHub genuinely has not completed still fails after that bounded window, and
# a confirmed re-read prints one `merge_confirmed:` line before the refresh.
# The full canonical GitHub PR URL is parsed by bin/sq-pr-lib.sh and the derived
# owner/repository and PR number are passed to sq-gh as separate arguments.
#
# Merge method defaults to --squash when the caller passes none of --squash,
# --merge, --rebase, or --method after the optional -- separator. Extra args
# must not include --repo or -R because the repository comes only from the URL,
# --expected-head because the comparison head comes only from task metadata, or
# --auto or --disable-auto because neither completes a merge.
# A direct merge then tears the landed task down with bin/sq-teardown.sh
# (SQUAD_TEARDOWN_BIN overrides it). That teardown is best effort: its refusal is
# reported as a warning and never changes the merge's success, because a sq-gh
# return is only authoritative once GitHub reports the pull request MERGED.
# Inside a TUIOS pane it also reports itself over the Program Status Protocol:
# `working` once when the merge attempt starts, then exactly one terminal `done`
# or `error` when it ends, carrying the task id, so the daemon's rail, pane title,
# and Inbox show a merge the commander is waiting on. bin/sq-progstatus-lib.sh's
# header owns that report's grammar, limits, and silence-only failure mode, and a
# report never changes a merge outcome or exit code.
# Usage: sq-pr-merge.sh <task-id> <pr-url> [-- <extra sq-gh pr merge args>]
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SQUAD_ROOT="${SQUAD_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
SQUAD_BASE="${SQUAD_BASE:-${SQUAD_HOME:-${SQUAD_ROOT_OVERRIDE:-$SQUAD_ROOT}}}"
STATE="${SQUAD_STATE_OVERRIDE:-$SQUAD_BASE/state}"
TEARDOWN_BIN="${SQUAD_TEARDOWN_BIN:-$SCRIPT_DIR/sq-teardown.sh}"

# shellcheck source=bin/sq-pr-lib.sh
. "$SCRIPT_DIR/sq-pr-lib.sh"
# shellcheck source=bin/sq-durable-custody.sh
. "$SCRIPT_DIR/sq-durable-custody.sh"
# shellcheck source=bin/sq-progstatus-lib.sh
. "$SCRIPT_DIR/sq-progstatus-lib.sh"

if [ "$#" -lt 2 ]; then
  echo "error: invalid PR merge request" >&2
  exit 2
fi
ID=$1
RAW_URL=$2
# bin/sq-pr-lib.sh parses GitLab merge request URLs so the sentry can follow
# them, but this path still addresses only GitHub by owner/repository. The
# provider check holds that refusal exactly as it was until merge parity lands.
if ! fm_pr_task_id_valid "$ID" || ! fm_pr_url_parse "$RAW_URL" \
  || [ "$SQUAD_PR_PROVIDER" != github ]; then
  echo "error: invalid PR merge request" >&2
  exit 2
fi
# Landing a durable mission belongs to the durable core; a direct call is refused.
durable_custody_check "$ID" landing || exit 3
URL=$SQUAD_PR_URL
PR_OWNER=$SQUAD_PR_OWNER
PR_REPO=$SQUAD_PR_REPO
PR_NUMBER=$SQUAD_PR_NUMBER
shift 2

# TUIOS knows the state of the agent panes it runs but nothing about this merge,
# so the pane's program status record reports it: `working` once when the merge
# attempt starts, then exactly one terminal state, and never per inner step. One
# EXIT trap covers every success and refusal path, and reporting is silent on
# failure, so it never changes a merge outcome or exit code.
# A merge the shell never finished - interrupted by a signal, for example - exits
# the trap zero without having completed, so completion is recorded explicitly and
# such a run reports error, never done.
PROGSTATUS_TERMINAL_REPORTED=0
PR_MERGE_COMPLETED=0
pr_merge_finish() {  # <exit code>
  local rc=$1
  set +eu
  if [ "$PROGSTATUS_TERMINAL_REPORTED" -eq 0 ]; then
    PROGSTATUS_TERMINAL_REPORTED=1
    if [ "$rc" -ne 0 ]; then
      fm_progstatus error sq-pr-merge "PR #$PR_NUMBER merge failed (exit $rc)" --id "$ID"
    elif [ "$PR_MERGE_COMPLETED" -eq 1 ]; then
      fm_progstatus 'done' sq-pr-merge "PR #$PR_NUMBER merged" --id "$ID"
    else
      fm_progstatus error sq-pr-merge "PR #$PR_NUMBER merge interrupted" --id "$ID"
    fi
  fi
  exit "$rc"
}
trap 'pr_merge_finish "$?"' EXIT
fm_progstatus working sq-pr-merge "merging PR #$PR_NUMBER" --id "$ID"
[ "${1:-}" = "--" ] && shift

caller_has_merge_method() {
  local arg
  for arg in "$@"; do
    case "$arg" in
      --squash|--merge|--rebase|--method|--method=*) return 0 ;;
    esac
  done
  return 1
}

reject_repo_overrides() {
  local arg
  for arg in "$@"; do
    case "$arg" in
      --repo|--repo=*|-R|-R?*)
        echo "error: extra merge arguments must not override the repository" >&2
        return 1
        ;;
      --expected-head|--expected-head=*)
        echo "error: extra merge arguments must not override the verified PR head" >&2
        return 1
        ;;
      --auto|--auto=*)
        echo "error: automatic merge is not allowed by the guarded merge path" >&2
        return 1
        ;;
      --disable-auto|--disable-auto=*)
        echo "error: disabling auto-merge is not a landing operation, so the guarded merge path refuses it" >&2
        return 1
        ;;
    esac
  done
}

reject_repo_overrides "$@" || exit 1

# Task-derived paths are constructed only after the canonical ID validation.
META="$STATE/$ID.meta"
if [ ! -f "$META" ] || [ -L "$META" ]; then
  echo "error: task metadata is unavailable" >&2
  exit 1
fi

RECORDED_HEAD=$(grep '^pr_head=' "$META" | tail -1 | cut -d= -f2- || true)
head_args=()
if [ -n "$RECORDED_HEAD" ]; then
  head_args=(--expected-head "$RECORDED_HEAD")
fi

merge_args=()
if ! caller_has_merge_method "$@"; then
  merge_args=(--squash)
fi

merge_rc=0
MERGE_RESULT=$(sq-gh pr merge "$PR_NUMBER" --repo "$PR_OWNER/$PR_REPO" "${head_args[@]+"${head_args[@]}"}" "${merge_args[@]+"${merge_args[@]}"}" "$@") || merge_rc=$?
if [ "$merge_rc" -ne 0 ]; then
  [ -z "$MERGE_RESULT" ] || printf '%s\n' "$MERGE_RESULT" >&2
  exit "$merge_rc"
fi
printf '%s\n' "$MERGE_RESULT"
# The merge command's own confirmation read is not authoritative, so an unclear
# result is re-read until GitHub reports the pull request MERGED.
confirmed=0
if printf '%s\n' "$MERGE_RESULT" | grep -q '^merged:' \
  && printf '%s\n' "$MERGE_RESULT" | grep -q 'status: landed'; then
  confirmed=1
elif fm_pr_await_merged "$PR_OWNER" "$PR_REPO" "$PR_NUMBER"; then
  confirmed=1
  echo "merge_confirmed: number: $PR_NUMBER state: MERGED"
fi
if [ "$confirmed" -eq 0 ]; then
  if printf '%s\n' "$MERGE_RESULT" | grep -Eq '^(auto_)?merge_queued:'; then
    echo "error: the merge was queued instead of completed; task merge was not recorded as landed" >&2
  else
    echo "error: sq-gh did not confirm a completed merge; task metadata was not refreshed or recorded as landed" >&2
  fi
  exit 1
fi
SQUAD_BASE="$SQUAD_BASE" SQUAD_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/sq-dispatch-log.sh" "$ID" outcome \
  --source pr-merge --result landed || true
if ! "$SCRIPT_DIR/sq-pr-check.sh" "$ID" "$URL"; then
  echo "warning: PR merge was confirmed and landing recorded, but metadata refresh failed" >&2
  exit 1
fi
grep -qxF "pr=$URL" "$META" || {
  echo "warning: PR merge was confirmed and landing recorded, but metadata refresh did not record the canonical PR URL" >&2
  exit 1
}
if ! SQUAD_BASE="$SQUAD_BASE" SQUAD_STATE_OVERRIDE="$STATE" "$TEARDOWN_BIN" "$ID"; then
  echo "warning: task $ID: the PR merge landed but teardown refused; the landing stands, so rerun bin/sq-teardown.sh $ID once the refusal is resolved" >&2
fi
PR_MERGE_COMPLETED=1
