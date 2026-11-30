#!/usr/bin/env bash
# Spawn a direct report: an operator in a fob or Orca worktree, or a
# XO in its isolated Squad base.
# Usage: sq-spawn.sh <task-id> <project-dir> --mode <drill|direct-PR|local-only> --yolo <on|off> [--harness <name>|harness|launch-command] [--model <name>] [--effort <level>] [--backend <name>] [--account <label>]
#        sq-spawn.sh <task-id> <project-dir> --recon [--harness <name>|harness|launch-command] [--model <name>] [--effort <level>] [--backend <name>] [--account <label>]
#        sq-spawn.sh <task-id> [<Squad-base>] [--harness <name>|harness|launch-command] [--model <name>] [--effort <level>] [--backend <name>] [--account <label>] --xo
#   --mode and --yolo are this task's delivery contract, REQUIRED for every ship
#   spawn and refused on --recon and --xo spawns. Squad resolves both
#   per task at intake (AGENTS.md section 7); data/projects.md holds the commander's
#   standing posture as context, not as this task's answer, so a spawn never looks
#   the mode up. A ship spawn additionally reads the brief's recorded
#   "Delivery contract: mode=<mode>" line and REFUSES a mismatch, so the worker's
#   instructions and the recorded task delivery cannot drift apart; a brief
#   scaffolded before that line existed warns once and launches on the flag. When
#   the explicit mode carries less rigor than the project's standing posture, a
#   loud one-line deviation notice is printed and the spawn continues.
#   drill-prod-only is a registry policy rather than a task mode and is
#   refused as a flag value.
#   --harness <name> is the explicit per-spawn harness/profile adapter. The old
#   positional harness arg still works for back-compat.
#   --model <name> and --effort <low|medium|high|xhigh|max> are concrete profile
#   axes chosen by Squad at intake. They are only threaded into harnesses whose
#   installed CLIs were verified to support that axis; unsupported axes are omitted
#   from that harness's launch rather than guessed.
#   --backend <name> is the explicit runtime session-provider backend for this
#   exact task only (docs/configuration.md "Runtime backend" owns when that flag
#   is authorized). Without it, the script resolves SQUAD_BACKEND, then
#   config/backend, then runtime auto-detection from the runtime Squad's
#   environment: $TMUX, HERDR_ENV=1, or cmux runtime signals (via
#   bin/sq-backend.sh's fm_backend_detect, with cmux fallback details in
#   docs/cmux-backend.md),
#   then tmux.
#   Spawn-capable backends are the reference tmux adapter and experimental
#   herdr, zellij, orca, cmux, and TUIOS. Orca owns both the task worktree and
#   terminal, so ship/recon Orca spawns do not run fob get; cmux and TUIOS are
#   session providers only, exactly like herdr/zellij, so they do. TUIOS
#   acquires its worktree non-interactively (`fob get --lease`, then a top-level
#   `cd`) because it reports only its own top-level shell's cwd and cannot see
#   the nested subshell `fob get` opens; every other backend keeps the
#   historical `fob get` + cwd-poll sequence unchanged
#   (docs/tuios-backend.md "Worktree acquisition"). An
#   auto-detected herdr or cmux spawn prints a loud stderr notice;
#   auto-detected tmux stays silent; zellij, orca, and TUIOS are never auto-detected.
#   codex-app is not a known backend yet; docs/codex-app-backend.md owns that
#   blocked backend contract. Default tmux spawns do not write backend= to meta;
#   absent backend= means tmux. cmux does not support --xo spawns yet.
#   A backend spawn refusal (missing dependency, version gate, unauthenticated
#   socket, unsupported XO mode, or no available workspace) is terminal for that
#   selected backend. That contract is enforced here, not left to the caller:
#   the refused spawn writes a durable record (state/.backend-refusal, owned by
#   bin/sq-backend.sh's record helpers) naming the backend, the refusal text and
#   the next action, and every later dispatch of the base REFUSES any other
#   backend while that record stands, so neither an automatic retry nor a
#   hand-passed --backend can quietly take the refused backend's place. The
#   refusal is recorded whichever of config/backend or SQUAD_BACKEND selected the
#   refused backend. The record clears when a spawn on the recorded backend
#   succeeds; a record that config/backend selected also clears when config/backend
#   stops naming it - changing the configured backend is the deliberate,
#   auditable way to move a base. SQUAD_BACKEND and --backend are overrides that
#   never clear an environment-selected record, and while any record stands they
#   are refused too.
#   A per-task --backend that diverges from the
#   configured backend stays legal under current authority for that exact task,
#   and it is never silent: it prints a notice naming both backends and records
#   backend_diverged_from=<configured> in the task's meta, so the unit's own
#   state shows every divergence.
#   --account <label> selects one of the commander's registered Claude
#   accounts (config/claude-accounts; bin/sq-claude-account.sh owns lookup and
#   verification) so an operator can move off an account that hit its session
#   limit. It applies only when the resolved harness is claude - a mismatched
#   harness, an unregistered label, or a config dir that is not logged in
#   refuses the spawn before any endpoint exists rather than falling back to
#   whatever CLAUDE_CONFIG_DIR this Squad process happens to carry. It is
#   refused for a remote --xo route (docs/configuration.md "Claude account
#   selection"). Absent --account leaves today's ambient-forwarding behavior
#   unchanged, and state/<id>.meta records account= only when it was passed.
#   --decision-profile <name> or --decision-reason <text> names the intake
#   decision recorded by bin/sq-dispatch-log.sh decision; --quota-summary <json>
#   is passed through to it. Without either, the decision reason is derived
#   from the resolution source. Batch and --xo spawns refuse these flags. The
#   recording rule is owned by docs/configuration.md.
#   A herdr operator or recon is placed in the exact workspace of the Squad
#   or XO process launching it, resolved from that process's own herdr
#   pane rather than from a workspace label (herdr enforces no label uniqueness,
#   so a label cannot tell two "Squad" workspaces apart). A claimed parent
#   identity that is unreadable, contradictory, stale, or from another herdr
#   session stops the spawn before any worker endpoint exists. A launcher
#   outside herdr has no workspace to inherit and uses this base's own labeled
#   workspace, which must then match exactly one. --xo is the deliberate
#   exception: it stands up that XO base's own workspace.
#   Herdr additionally uses a presentation-only layout by default when the
#   selected client and running server meet the Herdr 0.8.0 floor. The local
#   config/herdr-presentation-spaces file can say off to disable it or on to
#   opt in below that floor; an empty file remains the historical opt-in form.
#   A clean fresh task first writes state/<id>.herdr-presentation atomically,
#   then creates a disposable
#   workspace containing only the ordinary task pane. A successful clean create
#   upgrades its attempt journal with exact base, session, workspace, tab, pane,
#   parent, and label bindings. On a same-identity restart, that complete binding
#   plus authoritative metadata may replace one exact agent-free husk in place.
#   The journal, visible token, and labels alone are never endpoint or ownership
#   authority, and every ambiguous recovery stays on the flat fallback after
#   duplicate-agent risk is independently absent. FOB allocation and task
#   metadata are unchanged.
#   A clean projected create or exact resume makes one bounded attempt to hold
#   the one session-scoped presentation-order lock (keyed by named session plus
#   canonical socket, outside any base's state/) through launch handoff. Lock
#   contention warns and falls back to the ordinary flat layout before any
#   projection mutation. The exact response-derived new workspace is inserted
#   immediately after its owning parent (Squad or xo-<id>) contiguous
#   child block. Ordering never authorizes lifecycle cleanup, and any
#   unavailable, ambiguous, or failed move warns while the spawn continues.
#   Every projected create, prune, and move captures and verifies the named
#   session's exact active workspace and tab. A detected focus change restores
#   only that exact tab id; an ambiguous pre-operation snapshot refuses the
#   focus-sensitive presentation mutation.
#   Every single-task invocation holds one task-id-scoped lock across backend
#   creation through metadata publication, so concurrent same-id spawns serialize
#   even when they select different backends.
#   With no harness arg, an operator/recon spawn resolves the CREW harness only when
#   config/crew-dispatch.json is absent. When that file exists, operator/recon
#   spawns require an explicit harness so Squad cannot silently skip dispatch
#   profile consultation. A --xo spawn is exempt and resolves the XO
#   harness (config/xo-harness -> config/crew-harness -> own), so the
#   XO-vs-operator split is DURABLE across every respawn (recovery,
#   /updatesquad, restart). A bare adapter name (claude|codex|opencode|pi|pi-signed|grok|kimi|muse)
#   overrides it for this spawn (either kind). A non-flag string containing
#   whitespace is treated as a RAW launch command - the escape hatch for verifying
#   new adapters. pi-signed launches that exact executable name from PATH and
#   refuses before endpoint creation when it is unavailable; it never falls back to pi.
#   config/xo-harness may also carry an optional model and effort as extra
#   whitespace-separated tokens ("<harness> [<model>] [<effort>]"). For a
#   --xo spawn, those tokens apply only when this spawn also resolves its
#   harness from config/xo-harness. An explicit per-spawn --harness,
#   positional harness arg, or raw launch command starts with clean model/effort
#   defaults unless the caller also passes explicit --model/--effort flags. When
#   the file governs the spawn, its model/effort tokens are re-resolved on every
#   respawn exactly like the harness axis, and explicit --model/--effort flags
#   still win over the file's tokens.
#   A --xo spawn also propagates the primary's declared inherited local
#   material, so the XO's OWN operators inherit primary config and the
#   XO receives the primary's read-only shared commander-preference file
#   (sq-config-inherit-lib.sh). A successful launch clears pending inherited
#   config reread generations because the new agent reads the converged files.
#   --recon records kind=recon in the task's meta (report deliverable, scratch worktree;
#   see AGENTS.md task lifecycle); --xo records kind=xo and launches in a
#   provisioned Squad base; the default is kind=strike.
#   Before an XO launch, the base is locally fast-forwarded to the primary
#   default-branch commit when safe; skipped syncs warn and launch unchanged.
#   Ship/recon spawns refuse to launch unless the resolved task path is a real
#   git worktree root distinct from the primary project checkout.
# Batch dispatch: pass one or more `id=repo` pairs instead of a single <id> <project>, e.g.
#     sq-spawn.sh fix-a-k3=projects/foo add-b-q7=projects/bar [--recon]
#   Each pair re-execs this script in single-task mode, so the single path stays the only
#   source of truth; shared --recon/--harness/--model/--effort/--backend/--mode/--yolo
#   applies to every pair. A ship batch therefore carries one delivery contract, and each
#   pair still checks it against its own brief; a batch spanning modes is two invocations.
#   If config/crew-dispatch.json exists, shared --harness is required for operator
#   and recon batches. The loop lives here, in bash, so callers never hand-write a
#   multi-task shell loop (the tool shell is zsh, which does not word-split unquoted
#   $vars and silently breaks ad-hoc `for ... in $pairs` loops).
#   Launch templates live in launch_template() below; placeholders replaced before launch:
#     __BRIEF__    absolute path to data/<task-id>/brief.md
#     __TURNEND__  absolute path to state/<task-id>.turn-ended (for harnesses whose
#                  turn-end signal rides the launch command, e.g. codex -c notify=[...])
#     __PIEXT__    absolute path to state/<task-id>.pi-ext.ts (pi turn-end extension,
#                  written by this script; outside the worktree to avoid pi's trust gate)
#     __PITURNEND__ absolute path to .pi/extensions/sq-primary-turnend-guard.ts in a pi XO base
#     __PIWATCH__   absolute path to .pi/extensions/sq-primary-pi-watch.ts in a pi XO base
#     __ORCASTATUS__ optional "-e <path>" for Orca's managed Pi status extension, set only when
#                  a Pi-family spawn on the Orca backend finds the file named by
#                  ORCA_OMP_STATUS_EXTENSION or, when that is unset or empty, the documented
#                  default $HOME/.config/orca/omp-managed-status-extension/orca-agent-status.ts;
#                  an absent file leaves that launch unchanged
#     __OPINPUT__   absolute path to the canonical operational-input encoder
#     __PISESSION__ / __PIPROMPT__ pi operator template only: the conversation flag and the
#                  prompt argument, resolved after the relaunch decision below.
# Pi operator conversation (pi and pi-signed; operators and recon, never XO or a raw launch
# command): a first spawn pins the conversation to sq-<task-id> with --session-id and records
# pi_session_id= in the meta. A relaunch into a recovered agentless TUIOS window (the window the
# backend reused) resumes that conversation with --session and one short continuation note,
# instead of re-sending the brief, only when every gate holds: a pi_session_id is recorded, the
# harness and model match the recorded ones, the transcript in pi's cwd-keyed session store is
# readable, and it is at most SQUAD_RESUME_MAX_BYTES (default 4194304). Any refused gate relaunches
# a fresh conversation with the full brief and no pin, exactly as before the pin existed, so a
# refused transcript is never reopened. A recorded pi_session_id that is not sq-<task-id> refuses
# the spawn with an error before any launch rather than silently re-briefing. Every pi operator
# relaunch of existing metadata appends exactly one status line: resumed: same conversation
# (session <id>), or relaunched: fresh brief (<reason>). XO relaunches and every non-pi relaunch append no status line.
# The backend's own resume-agent verb is attempted by the recovery procedure before a relaunch,
# never by this script.
# Verified per-harness turn-end hooks are installed automatically where enabled; some live outside the worktree.
# Kimi uses one surgically installed Squad region in $HOME/.kimi-code/config.toml,
# a Squad-owned global hook and registry, and a gitignored per-task pointer.
# grok uses a Squad-owned global hook under ${GROK_HOME:-$HOME/.grok}/hooks
# plus a gitignored .sq-grok-turnend worktree pointer and a state token.
# muse installs no hook at all - its plugin engine is off in the default build - so
# it writes state/<id>.muse-session to bind the pane to muse's own session event
# log; muse is operator/recon only and is refused for --xo.
# On success prints: spawned <id> harness=<name> kind=<strike|recon|XO> [mode=<mode> yolo=<on|off>] window=<backend-target> worktree=<path>
# A strike task records the explicit mode/yolo it was passed; an XO spawn records
# mode=xo, yolo=off, home=, and projects=; a recon records neither, and both the
# success line and state/<id>.meta omit them.
# When the base session's frozen trace-context decision is enabled (see
# docs/configuration.md and bin/sq-trace-context-lib.sh), the meta also records
# one W3C traceparent= carrier, the same value injected into the pane as
# TRACEPARENT; the default-off path writes neither, leaving the generated meta
# and launch environment unchanged.
#   --traceparent <carrier> delivers a carrier that a REMOTE parent already
#   resolved and will record, instead of resolving one from this base's frozen
#   decision. It is accepted only for --xo spawns, only as a strictly
#   validated W3C traceparent, and exists because a remote XO's task
#   identity is owned by the parent base that holds its task metadata, while the
#   pane export happens on the remote host (bin/sq-remote-xo-control.sh).
#   Local spawns never pass it and resolve their own carrier exactly as before.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  # The whole leading comment block, ending at the first line that is not a
  # comment. Derived rather than a fixed line range, which silently truncated
  # this help mid-sentence every time the header above grew.
  sed -n '2,${/^#/!q;p;}' "$0" | sed 's/^# \{0,1\}//'
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac

SQUAD_ROOT="${SQUAD_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
SQUAD_BASE="${SQUAD_BASE:-${SQUAD_HOME:-${SQUAD_ROOT_OVERRIDE:-$SQUAD_ROOT}}}"

resolve_directory_input() {
  local name=$1 path=$2 resolved
  case "$path" in
    /*) printf '%s\n' "$path"; return 0 ;;
  esac
  resolved=$(CDPATH='' cd -- "$path" 2>/dev/null && pwd -P) || {
    echo "error: $name directory cannot be resolved: $path" >&2
    return 1
  }
  printf '%s\n' "$resolved"
}

SQUAD_BASE=$(resolve_directory_input SQUAD_BASE "$SQUAD_BASE") || exit 1
if [ -n "${SQUAD_STATE_OVERRIDE:-}" ]; then
  SQUAD_STATE_OVERRIDE=$(resolve_directory_input SQUAD_STATE_OVERRIDE "$SQUAD_STATE_OVERRIDE") || exit 1
fi
if [ -n "${SQUAD_DATA_OVERRIDE:-}" ]; then
  SQUAD_DATA_OVERRIDE=$(resolve_directory_input SQUAD_DATA_OVERRIDE "$SQUAD_DATA_OVERRIDE") || exit 1
fi
STATE="${SQUAD_STATE_OVERRIDE:-$SQUAD_BASE/state}"
DATA="${SQUAD_DATA_OVERRIDE:-$SQUAD_BASE/data}"
PROJECTS="${SQUAD_PROJECTS_OVERRIDE:-$SQUAD_BASE/projects}"
CONFIG="${SQUAD_CONFIG_OVERRIDE:-$SQUAD_BASE/config}"
SUB_HOME_MARKER=".sq-xo-home"
# shellcheck source=bin/sq-ff-lib.sh
. "$SCRIPT_DIR/sq-ff-lib.sh"
# shellcheck source=bin/sq-stand-to-lib.sh
. "$SCRIPT_DIR/sq-stand-to-lib.sh"
# shellcheck source=bin/sq-xo-nudge-lib.sh
. "$SCRIPT_DIR/sq-xo-nudge-lib.sh"
# shellcheck source=bin/sq-config-inherit-lib.sh
. "$SCRIPT_DIR/sq-config-inherit-lib.sh"
# shellcheck source=bin/sq-backend.sh
. "$SCRIPT_DIR/sq-backend.sh"
# shellcheck source=bin/sq-gate-refuse-lib.sh
. "$SCRIPT_DIR/sq-gate-refuse-lib.sh"
# shellcheck source=bin/sq-busy-lib.sh
. "$SCRIPT_DIR/sq-busy-lib.sh"
# shellcheck source=bin/sq-pr-lib.sh
. "$SCRIPT_DIR/sq-pr-lib.sh"
# shellcheck source=bin/sq-trace-context-lib.sh
. "$SCRIPT_DIR/sq-trace-context-lib.sh"
# shellcheck source=bin/sq-remote-readiness-lib.sh
. "$SCRIPT_DIR/sq-remote-readiness-lib.sh"
# shellcheck source=bin/sq-classify-lib.sh
. "$SCRIPT_DIR/sq-classify-lib.sh"
# shellcheck source=bin/sq-durable-custody.sh
. "$SCRIPT_DIR/sq-durable-custody.sh"
# Fail closed before any unit mutation: a drill gate agent must never spawn
# a direct report (see bin/sq-gate-refuse-lib.sh).
fm_refuse_if_gate_agent
# Skip the sentry guard when re-exec'd for one pair of a batch (SQUAD_SPAWN_NO_GUARD is
# set by the batch loop below), so the guard runs once for the batch, not once per pair.
[ -n "${SQUAD_SPAWN_NO_GUARD:-}" ] || "$SQUAD_ROOT/bin/sq-guard.sh" || true
KIND=strike
HARNESS_ARG=
MODEL=
EFFORT=
BACKEND_ARG=
MODE=
YOLO=
PLAYBOOK_META=
PLAYBOOK_VERSION_META=
TRACEPARENT_ARG=
ACCOUNT_ARG=
HARNESS_SET=0
MODEL_SET=0
EFFORT_SET=0
BACKEND_SET=0
MODE_SET=0
YOLO_SET=0
TRACEPARENT_SET=0
ACCOUNT_SET=0
DECISION_PROFILE_ARG=
DECISION_PROFILE_SET=0
DECISION_REASON_ARG=
DECISION_REASON_SET=0
QUOTA_SUMMARY_ARG=
QUOTA_SET=0
POS=()
want_value=
for a in "$@"; do
  if [ -n "$want_value" ]; then
    case "$a" in
      --*) echo "error: --$want_value requires a value" >&2; exit 1 ;;
    esac
    case "$want_value" in
      harness) HARNESS_ARG=$a; HARNESS_SET=1 ;;
      model) MODEL=$a; MODEL_SET=1 ;;
      effort) EFFORT=$a; EFFORT_SET=1 ;;
      backend) BACKEND_ARG=$a; BACKEND_SET=1 ;;
      mode) MODE=$a; MODE_SET=1 ;;
      yolo) YOLO=$a; YOLO_SET=1 ;;
      traceparent) TRACEPARENT_ARG=$a; TRACEPARENT_SET=1 ;;
      account) ACCOUNT_ARG=$a; ACCOUNT_SET=1 ;;
      decision-profile) DECISION_PROFILE_ARG=$a; DECISION_PROFILE_SET=1 ;;
      decision-reason) DECISION_REASON_ARG=$a; DECISION_REASON_SET=1 ;;
      quota-summary) QUOTA_SUMMARY_ARG=$a; QUOTA_SET=1 ;;
      *) echo "error: internal parser state for --$want_value" >&2; exit 1 ;;
    esac
    want_value=
    continue
  fi
  case "$a" in
    --recon) KIND=recon ;;
    --xo) KIND=xo ;;
    --harness) want_value=harness ;;
    --harness=*) HARNESS_ARG=${a#--harness=}; HARNESS_SET=1 ;;
    --model) want_value=model ;;
    --model=*) MODEL=${a#--model=}; MODEL_SET=1 ;;
    --effort) want_value=effort ;;
    --effort=*) EFFORT=${a#--effort=}; EFFORT_SET=1 ;;
    --backend) want_value=backend ;;
    --backend=*) BACKEND_ARG=${a#--backend=}; BACKEND_SET=1 ;;
    --mode) want_value=mode ;;
    --mode=*) MODE=${a#--mode=}; MODE_SET=1 ;;
    --yolo) want_value=yolo ;;
    --yolo=*) YOLO=${a#--yolo=}; YOLO_SET=1 ;;
    --traceparent) want_value=traceparent ;;
    --traceparent=*) TRACEPARENT_ARG=${a#--traceparent=}; TRACEPARENT_SET=1 ;;
    --account) want_value=account ;;
    --account=*) ACCOUNT_ARG=${a#--account=}; ACCOUNT_SET=1 ;;
    --decision-profile) want_value=decision-profile ;;
    --decision-profile=*) DECISION_PROFILE_ARG=${a#--decision-profile=}; DECISION_PROFILE_SET=1 ;;
    --decision-reason) want_value=decision-reason ;;
    --decision-reason=*) DECISION_REASON_ARG=${a#--decision-reason=}; DECISION_REASON_SET=1 ;;
    --quota-summary) want_value=quota-summary ;;
    --quota-summary=*) QUOTA_SUMMARY_ARG=${a#--quota-summary=}; QUOTA_SET=1 ;;
    *) POS+=("$a") ;;
  esac
done
[ -z "$want_value" ] || { echo "error: --$want_value requires a value" >&2; exit 1; }
[ "$HARNESS_SET" -eq 0 ] || [ -n "$HARNESS_ARG" ] || { echo "error: --harness requires a non-empty value" >&2; exit 1; }
[ "$MODEL_SET" -eq 0 ] || [ -n "$MODEL" ] || { echo "error: --model requires a non-empty value" >&2; exit 1; }
[ "$EFFORT_SET" -eq 0 ] || [ -n "$EFFORT" ] || { echo "error: --effort requires a non-empty value" >&2; exit 1; }
[ "$BACKEND_SET" -eq 0 ] || [ -n "$BACKEND_ARG" ] || { echo "error: --backend requires a non-empty value" >&2; exit 1; }
[ "$MODE_SET" -eq 0 ] || [ -n "$MODE" ] || { echo "error: --mode requires a non-empty value" >&2; exit 1; }
[ "$YOLO_SET" -eq 0 ] || [ -n "$YOLO" ] || { echo "error: --yolo requires a non-empty value" >&2; exit 1; }
[ "$TRACEPARENT_SET" -eq 0 ] || [ -n "$TRACEPARENT_ARG" ] || { echo "error: --traceparent requires a non-empty value" >&2; exit 1; }
[ "$ACCOUNT_SET" -eq 0 ] || [ -n "$ACCOUNT_ARG" ] || { echo "error: --account requires a non-empty value" >&2; exit 1; }
[ "$DECISION_PROFILE_SET" -eq 0 ] || [ -n "$DECISION_PROFILE_ARG" ] || { echo "error: --decision-profile requires a non-empty value" >&2; exit 1; }
[ "$DECISION_REASON_SET" -eq 0 ] || [ -n "$DECISION_REASON_ARG" ] || { echo "error: --decision-reason requires a non-empty value" >&2; exit 1; }
[ "$QUOTA_SET" -eq 0 ] || [ -n "$QUOTA_SUMMARY_ARG" ] || { echo "error: --quota-summary requires a non-empty value" >&2; exit 1; }
if [ "$DECISION_PROFILE_SET" -eq 1 ] && [ "$DECISION_REASON_SET" -eq 1 ]; then
  echo "error: pass only one of --decision-profile or --decision-reason" >&2
  exit 1
fi
if { [ "$DECISION_PROFILE_SET" -eq 1 ] || [ "$DECISION_REASON_SET" -eq 1 ] || [ "$QUOTA_SET" -eq 1 ]; } && [ "$KIND" = xo ]; then
  echo "error: --decision-profile, --decision-reason and --quota-summary apply only to operator and recon spawns" >&2
  exit 1
fi
# A parent-delivered carrier replaces this base's own resolution, so it is
# refused unless it is an XO spawn carrying a strictly valid W3C value.
# Nothing else may reach the pane's TRACEPARENT export.
if [ "$TRACEPARENT_SET" -eq 1 ]; then
  [ "$KIND" = xo ] || {
    echo "error: --traceparent applies only to --xo spawns; every other spawn resolves its own carrier from this home's frozen trace-context decision" >&2
    exit 1
  }
  fm_trace_context_valid "$TRACEPARENT_ARG" || {
    echo "error: --traceparent is not a valid W3C traceparent" >&2
    exit 1
  }
fi
case "$EFFORT" in
  ''|low|medium|high|xhigh|max) ;;
  *) echo "error: --effort must be one of low, medium, high, xhigh, max" >&2; exit 1 ;;
esac

# Delivery contract (AGENTS.md section 7). A strike task's mode and yolo are
# Squad's per-task decision, so they are required and closed-set validated
# here rather than resolved from the project registry. Scouts deliver a report
# and record no delivery posture; XO spawns hardcode theirs.
if [ "$KIND" = strike ]; then
  [ "$MODE_SET" -eq 1 ] || {
    echo "error: strike spawns require --mode <drill|direct-PR|local-only>; resolve it at intake from the commander's instruction and the project's registered posture in data/projects.md" >&2
    exit 1
  }
  [ "$YOLO_SET" -eq 1 ] || {
    echo "error: strike spawns require --yolo <on|off>; it is this task's routine approval authority, not a project lookup" >&2
    exit 1
  }
  case "$MODE" in
    drill|direct-PR|local-only) ;;
    drill-prod-only)
      echo "error: drill-prod-only is a registry policy, not a task mode; classify this task's surface and resolve it to drill or direct-PR at intake" >&2
      exit 1 ;;
    *) echo "error: --mode must be one of drill, direct-PR, local-only (got '$MODE')" >&2; exit 1 ;;
  esac
  case "$YOLO" in
    on|off) ;;
    *) echo "error: --yolo must be on or off (got '$YOLO')" >&2; exit 1 ;;
  esac
else
  [ "$MODE_SET" -eq 0 ] || {
    echo "error: --mode applies only to strike spawns; a recon delivers a report and an XO records its own fixed posture" >&2
    exit 1
  }
  [ "$YOLO_SET" -eq 0 ] || {
    echo "error: --yolo applies only to strike spawns; a recon delivers a report and an XO records its own fixed posture" >&2
    exit 1
  }
fi

spawn_remote_XO() {
  local id=$1 remote host root home harness positional model effort backend out rc meta tmp
  local remote_backend remote_target remote_harness remote_herdr_session registry_lock remote_lock remote_generation
  local remote_traceparent remote_recorded_traceparent
  local -a launch_args
  id=${POS[0]:-}
  fm_task_id_creation_valid "$id" || { echo "error: invalid task id" >&2; return 2; }
  mkdir -p "$STATE" || { echo "error: could not create parent state directory" >&2; return 1; }
  SPAWN_TASK_LOCK="$STATE/.spawn-$id.lock"
  if ! fm_lock_try_acquire "$SPAWN_TASK_LOCK"; then
    echo "error: another spawn is already creating task $id" >&2
    return 1
  fi
  registry_lock=$(XO_registry_lock_path "$STATE")
  if ! fm_lock_acquire_wait "$registry_lock"; then
    fm_lock_release "$SPAWN_TASK_LOCK" || true
    echo "error: XO registry could not be locked for remote spawn" >&2
    return 1
  fi
  remote=$(XO_registry_field "$DATA/XOs.md" "$id" remote 2>/dev/null || true)
  if [ "$remote" != 1 ]; then
    fm_lock_release "$registry_lock" || true
    fm_lock_release "$SPAWN_TASK_LOCK" || true
    return 3
  fi
  # The Claude account axis (docs/configuration.md "Claude account
  # selection") maps a label to a CLAUDE_CONFIG_DIR path on THIS host; a
  # remote XO route runs on a different host where that path is meaningless,
  # so refuse rather than silently sending an inapplicable selector.
  if [ "$ACCOUNT_SET" -eq 1 ]; then
    fm_lock_release "$registry_lock" || true
    fm_lock_release "$SPAWN_TASK_LOCK" || true
    echo "error: --account is not supported for a remote XO route; config/claude-accounts directories are host-local paths that do not resolve on another host" >&2
    return 1
  fi
  host=$(XO_registry_field "$DATA/XOs.md" "$id" host)
  root=$(XO_registry_field "$DATA/XOs.md" "$id" root)
  home=$(XO_registry_field "$DATA/XOs.md" "$id" home)
  positional=${POS[1]:-}
  if [ "${#POS[@]}" -gt 2 ]; then
    fm_lock_release "$registry_lock" || true
    fm_lock_release "$SPAWN_TASK_LOCK" || true
    echo "error: remote XO spawn accepts no local home positional argument" >&2
    return 2
  fi
  if [ -n "$HARNESS_ARG" ]; then
    harness=$HARNESS_ARG
  elif [ -n "$positional" ]; then
    harness=$positional
  else
    harness=$("$SQUAD_ROOT/bin/sq-harness.sh" XO)
  fi
  case "$harness" in
    claude|codex|opencode|pi|pi-signed|grok|kimi) ;;
    *)
      fm_lock_release "$registry_lock" || true
      fm_lock_release "$SPAWN_TASK_LOCK" || true
      echo "error: remote XO spawn requires a verified harness adapter, not a raw launch command: $harness" >&2
      return 1
      ;;
  esac
  model=${MODEL:--}
  effort=${EFFORT:--}
  if [ -z "$HARNESS_ARG" ] && [ -z "$positional" ]; then
    if [ "$MODEL_SET" -eq 0 ]; then
      model=$("$SCRIPT_DIR/sq-harness.sh" XO-model)
      [ -n "$model" ] || model=-
    fi
    if [ "$EFFORT_SET" -eq 0 ]; then
      effort=$("$SCRIPT_DIR/sq-harness.sh" XO-effort)
      [ -n "$effort" ] || effort=-
    fi
  fi
  # A remote second mate always runs on Herdr: its server belongs to the host's
  # own GUI login session, so the endpoint outlives every SSH connection that
  # supervises it. bin/sq-remote-doctor.sh gates that host on the same
  # requirement, and the remote base's config/backend never overrides it.
  case "${BACKEND_ARG:--}" in
    -|herdr) backend=herdr ;;
    *)
      fm_lock_release "$registry_lock" || true
      fm_lock_release "$SPAWN_TASK_LOCK" || true
      echo "error: a remote XO runs only on the herdr backend, not '$BACKEND_ARG'" >&2
      return 1
      ;;
  esac
  case "$effort" in
    -|low|medium|high|xhigh|max) ;;
    *)
    fm_lock_release "$registry_lock" || true
    fm_lock_release "$SPAWN_TASK_LOCK" || true
      echo "error: invalid configured remote XO effort: $effort" >&2
      return 1
      ;;
  esac
  meta="$STATE/$id.meta"
  if [ -e "$meta" ] || [ -L "$meta" ]; then
    if [ ! -f "$meta" ] || [ -L "$meta" ] \
      || [ "$(fm_meta_get "$meta" kind)" != xo ] \
      || [ "$(fm_meta_get "$meta" remote_host)" != "$host" ] \
      || [ "$(fm_meta_get "$meta" remote_root)" != "$root" ] \
      || [ "$(fm_meta_get "$meta" home)" != "$home" ]; then
      fm_lock_release "$registry_lock" || true
      fm_lock_release "$SPAWN_TASK_LOCK" || true
      echo "error: existing metadata for $id does not identify this remote XO route" >&2
      return 1
    fi
  fi
  # Gate the host before anything is published or transferred, so a host that
  # cannot hold a durable Herdr endpoint refuses here rather than half-way
  # through a launch. This is also the readiness gate every liveness relaunch
  # passes through, because recovery respawns through this same route.
  rc=0
  fm_remote_readiness_ensure "$SCRIPT_DIR" "$id" || rc=$?
  if [ "$rc" -ne 0 ]; then
    fm_lock_release "$registry_lock" || true
    fm_lock_release "$SPAWN_TASK_LOCK" || true
    # Summary first, then the doctor's own text: a caller that reports only the
    # first line, such as the startup liveness sweep, must still say something
    # actionable.
    if [ "$rc" -eq 255 ]; then
      echo "error: remote XO $id readiness could not be confirmed; preserved route $host:$home" >&2
    else
      echo "error: remote XO $id host $host is not ready for a remote second mate; launch refused" >&2
    fi
    [ -z "$SQUAD_REMOTE_READINESS_OUT" ] || printf '%s\n' "$SQUAD_REMOTE_READINESS_OUT" >&2
    [ "$rc" -ne 255 ] || return 255
    return 1
  fi
  remote_lock=$(fm_remote_inherit_transaction_lock_path "$STATE" "$id")
  if ! fm_lock_acquire_wait "$remote_lock"; then
    fm_lock_release "$registry_lock" || true
    fm_lock_release "$SPAWN_TASK_LOCK" || true
    echo "error: remote XO $id inheritance transaction could not be locked" >&2
    return 1
  fi
  remote_generation=$(fm_remote_inherit_generation_next "$STATE" "$id" 2>/dev/null || true)
  if [ -z "$remote_generation" ]; then
    fm_lock_release "$remote_lock" || true
    fm_lock_release "$registry_lock" || true
    fm_lock_release "$SPAWN_TASK_LOCK" || true
    echo "error: remote XO $id inheritance generation could not be published" >&2
    return 1
  fi
  if "$SCRIPT_DIR/sq-remote-inherit-push.sh" "$id" "$remote_generation" >/dev/null; then
    :
  else
    rc=$?
    fm_lock_release "$remote_lock" || true
    fm_lock_release "$registry_lock" || true
    fm_lock_release "$SPAWN_TASK_LOCK" || true
    if [ "$rc" -eq 255 ]; then
      echo "error: remote XO $id inheritance completion is unknown; launch refused and route preserved for reconciliation" >&2
    else
      echo "error: remote XO $id inheritance failed; launch refused" >&2
    fi
    return "$rc"
  fi
  # This parent base owns the remote XO's task identity because it holds
  # the task metadata an observer reads, exactly as for a local spawn: the
  # carrier is resolved against THIS task's own meta (reused verbatim on
  # relaunch, freshly rooted otherwise, never adopting this process's ambient
  # TRACEPARENT) under this base's frozen decision, then handed to the remote
  # host to export into the agent's pane. Disabled resolves to empty and the
  # remote launch call stays byte-identical to the untraced one.
  remote_traceparent=
  if [ "$(fm_trace_context_session_effective "$STATE/.trace-context-effective")" = on ]; then
    remote_traceparent=$(SQUAD_TRACE_CONTEXT=on fm_trace_context_resolve "$CONFIG" "$meta" || true)
  fi
  launch_args=("$id" "$harness" "$model" "$effort" "$backend")
  [ -z "$remote_traceparent" ] || launch_args+=("$remote_traceparent")
  if out=$("$SCRIPT_DIR/sq-on.sh" "$id" sq-remote-xo-control.sh launch \
    "${launch_args[@]}" < /dev/null 2>&1); then
    rc=0
  else
    rc=$?
  fi
  if [ "$rc" -ne 0 ]; then
    fm_lock_release "$remote_lock" || true
    fm_lock_release "$registry_lock" || true
    fm_lock_release "$SPAWN_TASK_LOCK" || true
    [ -z "$out" ] || printf '%s\n' "$out" >&2
    if [ "$rc" -eq 255 ]; then
      echo "error: remote XO $id is unavailable or launch completion is unknown; preserved route $host:$home" >&2
    fi
    return "$rc"
  fi
  remote_backend=$(printf '%s\n' "$out" | sed -n 's/^backend=//p' | tail -1)
  remote_target=$(printf '%s\n' "$out" | sed -n 's/^target=//p' | tail -1)
  remote_harness=$(printf '%s\n' "$out" | sed -n 's/^harness=//p' | tail -1)
  remote_herdr_session=$(printf '%s\n' "$out" | sed -n 's/^herdr_session=//p' | tail -1)
  if [ "$remote_backend" != herdr ]; then
    fm_lock_release "$remote_lock" || true
    fm_lock_release "$registry_lock" || true
    fm_lock_release "$SPAWN_TASK_LOCK" || true
    echo "error: remote launch returned backend '${remote_backend:-missing}', expected herdr; preserving the remote route for reconciliation" >&2
    return 1
  fi
  [ -n "$remote_target" ] && [ "$remote_harness" = "$harness" ] || {
    fm_lock_release "$remote_lock" || true
    fm_lock_release "$registry_lock" || true
    fm_lock_release "$SPAWN_TASK_LOCK" || true
    echo "error: remote launch returned malformed route metadata; preserving the remote route for reconciliation" >&2
    return 1
  }
  if [ "$remote_herdr_session" != sq-remote ] || [ "${remote_target%%:*}" != "$remote_herdr_session" ]; then
    fm_lock_release "$remote_lock" || true
    fm_lock_release "$registry_lock" || true
    fm_lock_release "$SPAWN_TASK_LOCK" || true
    echo "error: remote launch returned Herdr session '${remote_herdr_session:-missing}', expected 'sq-remote'; preserving the remote route for reconciliation" >&2
    return 1
  fi
  # Record what the remote endpoint ACTUALLY carries, read back from its own
  # launch, rather than what this side hoped to deliver. That keeps the #995
  # guarantee that the recorded carrier is the identity the child received even
  # when the remote host already had a live agent and reused its endpoint. An
  # off decision delivers no carrier, but an endpoint already holding one still
  # reports it here so the parent does not deny the agent's actual identity.
  remote_recorded_traceparent=$(printf '%s\n' "$out" | sed -n 's/^traceparent=//p' | tail -1)
  fm_trace_context_valid "$remote_recorded_traceparent" || remote_recorded_traceparent=
  tmp="$meta.tmp.$$"
  {
    echo "window=remote:$id"
    echo "endpoint_task_id=$id"
    echo "worktree=$home"
    echo "project=$root"
    echo "harness=$harness"
    echo "kind=xo"
    echo "mode=xo"
    echo "yolo=off"
    echo "tasktmp="
    echo "model=${model#-}"
    echo "effort=${effort#-}"
    echo "home=$home"
    echo "projects=$(XO_registry_field "$DATA/XOs.md" "$id" projects)"
    echo "remote_host=$host"
    echo "remote_root=$root"
    echo "remote_backend=$remote_backend"
    echo "remote_herdr_session=$remote_herdr_session"
    echo "remote_target=$remote_target"
    [ -z "$remote_recorded_traceparent" ] || echo "traceparent=$remote_recorded_traceparent"
  } > "$tmp"
  mv -f -- "$tmp" "$meta"
  fm_lock_release "$remote_lock" || true
  fm_lock_release "$registry_lock" || true
  fm_lock_release "$SPAWN_TASK_LOCK" || true
  if ! "$SCRIPT_DIR/sq-procevent-remote-reply.sh" arm "$id" >/dev/null; then
    echo "error: remote XO $id launched, but its reply source could not be armed; endpoint metadata is preserved" >&2
    return 1
  fi
  local logged_model=${model#-} logged_effort=${effort#-}
  [ -n "$logged_model" ] || logged_model=default
  [ -n "$logged_effort" ] || logged_effort=default
  SQUAD_DATA_OVERRIDE="$DATA" "$SCRIPT_DIR/sq-dispatch-log.sh" "$id" spawn \
    --harness "$harness" --model "$logged_model" --effort "$logged_effort" || true
  echo "spawned $id harness=$harness kind=xo mode=xo yolo=off window=remote:$id worktree=$home remote=$host backend=$remote_backend"
  return 0
}

if [ "$KIND" = xo ]; then
  durable_custody_check "${POS[0]:-}" xo-routing || exit 3
  if spawn_remote_XO "${POS[0]:-}"; then
    exit 0
  else
    remote_spawn_rc=$?
  fi
  [ "$remote_spawn_rc" -eq 3 ] || exit "$remote_spawn_rc"
fi

# A capture window is the span in which a failure is the BACKEND's refusal: the
# preflight around validate-and-source, and endpoint creation. stderr is mirrored
# live through a tee into a per-window temp file while a window is open, so the refused
# dispatch can record the exact text the adapter refused with. ARMED records
# whether a window is open right now; a failure between windows is the task's own
# setup and never a refusal.
SPAWN_BACKEND_CAPTURE_ACTIVE=0
SPAWN_BACKEND_CAPTURE_ARMED=0
SPAWN_BACKEND_CAPTURE_LOG=
SPAWN_BACKEND_CAPTURE_TEE_PID=

spawn_backend_refusal_capture_begin() {
  local log
  [ "$KIND" = xo ] && return 0
  SPAWN_BACKEND_CAPTURE_ACTIVE=1
  SPAWN_BACKEND_CAPTURE_ARMED=1
  log=$(mktemp "${TMPDIR:-/tmp}/sq-spawn-backend.XXXXXX") || return 0
  SPAWN_BACKEND_CAPTURE_LOG=$log
  # Keep the caller's stderr on a private descriptor: the tee writes there, and
  # closing fd 2 is what ends the capture deterministically (see the close).
  exec 3>&2
  exec 2> >(tee -a "$log" >&3)
  SPAWN_BACKEND_CAPTURE_TEE_PID=$!
}

spawn_backend_refusal_capture_close() {
  [ "$SPAWN_BACKEND_CAPTURE_ACTIVE" = 1 ] || return 0
  SPAWN_BACKEND_CAPTURE_ACTIVE=0
  [ -n "$SPAWN_BACKEND_CAPTURE_TEE_PID" ] || return 0
  # Closing this shell's stderr gives the tee its EOF; waiting for it before
  # reading guarantees the recorded refusal text is complete.
  exec 2>&-
  wait "$SPAWN_BACKEND_CAPTURE_TEE_PID" 2>/dev/null || true
  SPAWN_BACKEND_CAPTURE_TEE_PID=
  exec 2>&3
  exec 3>&-
}

# Leaving a capture window normally disarms it: only a failure that happens
# while the window is still open is the backend's own refusal.
spawn_backend_refusal_capture_end() {
  spawn_backend_refusal_capture_close
  SPAWN_BACKEND_CAPTURE_ARMED=0
  [ -z "$SPAWN_BACKEND_CAPTURE_LOG" ] || rm -f "$SPAWN_BACKEND_CAPTURE_LOG"
  SPAWN_BACKEND_CAPTURE_LOG=
}

spawn_backend_refusal_class() {  # backend|task: the single owner of a failure's class
  case "$1" in
    backend) SPAWN_BACKEND_CAPTURE_ARMED=$SPAWN_BACKEND_CAPTURE_ACTIVE ;;
    task) SPAWN_BACKEND_CAPTURE_ARMED=0 ;;
    *) echo "internal error: unknown backend refusal class '$1'" >&2; return 1 ;;
  esac
}

# An operator interrupt is the task's own dispatch being stopped, never the
# backend refusing it. The adapter's child dies from the same signal, so the
# caller would otherwise see an ordinary failure and record it.
spawn_backend_refusal_interrupt() {
  spawn_backend_refusal_class task
  spawn_backend_refusal_capture_end
  exit 130
}
trap spawn_backend_refusal_interrupt INT TERM

# Every failed endpoint call exits through one of these, so an operator interrupt
# (a 128+ status, which the adapter's subshell may hand back as-is) is classified
# at the call site rather than depending on whether the trap ran first.
spawn_backend_adapter_failed() {  # <status>
  [ "$1" -lt 128 ] || { spawn_backend_refusal_class task; exit "$1"; }
  exit 1
}

spawn_backend_create_failed() {  # <status>: 3 is the adapter's task-owned label or provenance collision
  [ "$1" -ne 3 ] || spawn_backend_refusal_class task
  spawn_backend_adapter_failed "$1"
}

spawn_backend_preflight_exit() {  # [<status>]: an interrupt in preflight is task-owned, never a refusal
  local status=${1:-1}
  spawn_backend_refusal_settle "$status" || true
  spawn_backend_adapter_failed "$status"
}

# spawn_backend_refusal_settle: turn a finished dispatch into the durable
# record. Called last in the EXIT trap, after every cleanup warning, because it
# consumes the captured stderr.
spawn_backend_refusal_settle() {  # <exit-status>
  local status=$1 log reason line armed owner captured=0
  armed=$SPAWN_BACKEND_CAPTURE_ARMED
  SPAWN_BACKEND_CAPTURE_ARMED=0
  spawn_backend_refusal_capture_close
  log=$SPAWN_BACKEND_CAPTURE_LOG
  SPAWN_BACKEND_CAPTURE_LOG=
  if [ "$status" -eq 0 ]; then
    [ -z "$log" ] || rm -f "$log"
    # A spawn on the recorded backend is serving again, so the refusal is over.
    # Anything that never reached a resolved backend (a remote XO route, an early
    # usage exit) says nothing about the record and leaves it alone.
    if [ -n "${BACKEND:-}" ] && [ "$BACKEND" = "$(fm_backend_refusal_field backend)" ]; then
      fm_backend_refusal_clear
    fi
    return 0
  fi
  # An interrupt (a signal's 128+ status) is the operator stopping the dispatch,
  # never the backend refusing it.
  [ "$status" -lt 128 ] || armed=0
  # Only a failure INSIDE a capture window is a backend refusal: everything
  # between the windows belongs to the task's own setup. The refusal record names
  # only a backend the base selects, through config/backend or SQUAD_BACKEND; an
  # ambient resolution (runtime auto-detection or the tmux default) selects
  # nothing, so its refusal is never recorded and never locks out another backend.
  owner=$(fm_backend_refusal_source "${BACKEND:-}")
  if [ "$armed" != 1 ] || [ -z "$owner" ]; then
    [ -z "$log" ] || rm -f "$log"
    return 0
  fi
  reason=
  if [ -n "$log" ] && [ -f "$log" ]; then
    while IFS= read -r line; do
      case "$line" in
        error:*) reason="${reason}${reason:+$'\n'}$line" ;;
      esac
    done < "$log"
    if [ -z "$reason" ]; then
      reason=$(grep -v '^[[:space:]]*$' "$log" | grep -v '^warning:' | tail -n 3 || true)
    fi
    rm -f "$log"
    # One line per distinct refusal, in arrival order, so a poll that repeats the
    # same refusal cannot bury it in copies.
    reason=$(printf '%s\n' "$reason" | awk 'NF && !seen[$0]++' | tail -n 5)
    [ -z "$reason" ] || captured=1
  fi
  [ -n "$reason" ] || reason="backend=${BACKEND:-unknown} refused the dispatch without a captured message"
  if fm_backend_refusal_write "${BACKEND:-unknown}" "$reason"; then
    echo "error: backend=${BACKEND:-unknown} refused this dispatch; the refusal is recorded in $(fm_backend_refusal_path) and no other backend will be tried" >&2
  else
    echo "error: backend=${BACKEND:-unknown} refused this dispatch, but the refusal could NOT be recorded in $(fm_backend_refusal_path); a later dispatch is not guarded against another backend until the record can be written" >&2
  fi
  [ "$captured" = 1 ] || echo "error: refusal: $(printf '%s' "$reason" | tr '\n' ' ')" >&2
  echo "error: next action: $(fm_backend_refusal_next_action "${BACKEND:-unknown}")" >&2
}

# spawn_backend_refusal_guard: a refused backend stays refused until it succeeds,
# so nothing can quietly take its place. A configuration change ends the record
# and is announced: config/backend set to a known backend that differs from both
# the recorded one and the config in force at the refusal, or removed while the
# record was stamped config. An env-stamped record also ends when SQUAD_BACKEND is
# withdrawn while config/backend names another known backend. A bare SQUAD_BACKEND
# change never ends it, so an environment value cannot bypass the refusal. A relaunch of
# an existing task already on the backend this dispatch resolves to is exempt,
# since it recovers work that lives there rather than moving the mission.
spawn_backend_refusal_guard() {
  local recorded reason next source current refused_config changed clears meta
  recorded=$(fm_backend_refusal_field backend)
  [ -n "$recorded" ] || return 0
  source=$(fm_backend_refusal_field source)
  refused_config=$(fm_backend_refusal_field config)
  current=$(fm_backend_base_configured)
  changed=
  if [ -n "$current" ]; then
    if fm_backend_is_known "$current" && [ "$current" != "$recorded" ]; then
      if [ "$current" != "$refused_config" ]; then
        changed=config
      elif [ "$source" = env ] && [ -z "${SQUAD_BACKEND:-}" ]; then
        changed=override
      fi
    fi
  elif [ "$source" = config ]; then
    changed=config
  fi
  if [ -n "$changed" ]; then
    fm_backend_refusal_clear
    if [ "$changed" = override ]; then
      echo "NOTICE: cleared the $recorded refusal: SQUAD_BACKEND is withdrawn and config/backend selects '$current' (the environment override selected $recorded when it was refused)" >&2
    elif [ -n "$current" ]; then
      echo "NOTICE: cleared the $recorded refusal: config/backend now selects '$current' (it was '${refused_config:-unset}' when $recorded was refused)" >&2
    else
      echo "NOTICE: cleared the $recorded refusal: config/backend is now unset (it was '${refused_config:-unset}' when $recorded was refused)" >&2
    fi
    return 0
  fi
  [ "$BACKEND" != "$recorded" ] || return 0
  if fm_task_id_creation_valid "${POS[0]:-}"; then
    meta="$STATE/${POS[0]}.meta"
    if [ -f "$meta" ] && [ "$(fm_backend_of_meta "$meta")" = "$BACKEND" ]; then
      return 0
    fi
  fi
  reason=$(fm_backend_refusal_reasons)
  next=$(fm_backend_refusal_field next_action)
  clears="a $recorded spawn succeeds"
  [ "$source" != config ] || clears="$clears or config/backend stops selecting $recorded"
  echo "error: backend=$recorded refused the last dispatch, so it is still the backend of record; refusing to spawn on backend=$BACKEND" >&2
  echo "error: refusal: ${reason:-unrecorded}" >&2
  echo "error: next action: ${next:-fix the $recorded refusal}" >&2
  echo "error: the refusal record is $(fm_backend_refusal_path); it clears when $clears" >&2
  exit 1
}

# Backend selection (data/sq-backend-design-d7): explicit --backend, else
# SQUAD_BACKEND env, else config/backend, else runtime auto-detection, else
# default tmux (fm_backend_name). fm_backend_validate_spawn refuses unknown or
# non-spawn-capable backends. The resolved value is
# recorded in meta only when it is NOT tmux (sq-teardown.sh and sq-sentry.sh's
# window_backend/fm_backend_of_meta already treat an absent backend= as tmux),
# so the default path's meta stays byte-identical.
if [ "$BACKEND_SET" -eq 1 ]; then
  BACKEND=$BACKEND_ARG
else
  BACKEND=$(fm_backend_name)
fi
# A per-task override is measured against what this base explicitly configured,
# never against the runtime-resolved default: an absent configuration has
# nothing to diverge from.
BACKEND_CONFIGURED=$(fm_backend_selected)
BACKEND_DIVERGED_FROM=
if [ -n "$BACKEND_CONFIGURED" ] && [ "$BACKEND" != "$BACKEND_CONFIGURED" ]; then
  BACKEND_DIVERGED_FROM=$BACKEND_CONFIGURED
fi
# A backend refusal is durable and terminal for its dispatch; every later
# dispatch of this base honours it instead of substituting another backend.
# An XO launch is out of scope: a remote XO runs only on its own route, so it is
# never the substitution this guard exists to stop.
[ "$KIND" = xo ] || spawn_backend_refusal_guard
# A divergent per-task backend stays legal only under current authority for that
# exact task, and it is never silent: the notice names both backends and the
# task's record carries the divergence, so the unit's own state shows it.
if [ -n "$BACKEND_DIVERGED_FROM" ]; then
  if [ "$BACKEND_SET" -eq 1 ]; then
    echo "NOTICE: backend=$BACKEND diverges from the configured backend=$BACKEND_DIVERGED_FROM; this is a per-task override (--backend), legal only under current authority for this exact task, and the divergence is recorded with the task" >&2
  else
    echo "NOTICE: backend=$BACKEND diverges from the configured backend=$BACKEND_DIVERGED_FROM; this is an environment override (SQUAD_BACKEND), not a per-task override, and the divergence is recorded with the task" >&2
  fi
fi
spawn_backend_refusal_capture_begin
fm_backend_validate_spawn "$BACKEND" || spawn_backend_preflight_exit $?
fm_backend_source "$BACKEND" || spawn_backend_preflight_exit $?
if [ "$BACKEND" = orca ] && [ "$KIND" = xo ]; then
  echo "error: backend=orca does not support --xo spawns yet" >&2
  spawn_backend_preflight_exit
fi
if [ "$BACKEND" = cmux ] && [ "$KIND" = xo ]; then
  echo "error: backend=cmux does not support --xo spawns yet" >&2
  spawn_backend_preflight_exit
fi
if [ "$BACKEND" = tuios ] && [ "$KIND" = xo ]; then
  echo "error: backend=tuios does not support --xo spawns yet" >&2
  spawn_backend_preflight_exit
fi
if [ "$BACKEND" = herdr-core ] && [ "$KIND" = xo ]; then
  echo "error: backend=herdr-core does not support --xo spawns yet" >&2
  spawn_backend_preflight_exit
fi
ORCA_HOST_WORKSPACE_ID=
if [ "$BACKEND" = orca ]; then
  fm_backend_orca_runtime_check || spawn_backend_preflight_exit $?
  ORCA_HOST_WORKSPACE_ID=$(fm_backend_orca_host_workspace "$SQUAD_BASE") || spawn_backend_preflight_exit $?
fi
# Preflight ends here: everything after this point that can still refuse is the
# task's own setup, not the backend's.
spawn_backend_refusal_capture_end
ORCA_ABORT_CLEANUP=0
ORCA_WORKTREE_ID=
ORCA_TERMINAL=
ORCA_MISSION_TAB=
TUIOS_ABORT_CLEANUP=0
TUIOS_WORKSPACE_ID=
# A herdr-core spawn records the opaque address it created so a failure before
# the meta is published closes exactly that terminal, and nothing else.
HERDR_CORE_SESSION=
HERDR_CORE_ADDRESS=
HERDR_CORE_CORE_ID=
HERDR_CORE_ABORT_CLEANUP=0
HERDR_PROJECTION_ABORT_CLEANUP=0
HERDR_PROJECTION_ABORT_SESSION=
HERDR_PROJECTION_ABORT_TASK_PANE=
HERDR_PROJECTION_ABORT_SEEDED_PANE=
HERDR_PRESENTATION_ORDER_LOCK=
HERDR_PRESENTATION_ORDER_LOCK_HELD=0
SPAWN_TASK_LOCK=
SPAWN_TASK_LOCK_HELD=0
SPAWN_TUIOS_LEASE=
CONFIG_INHERIT_LOCK=
CONFIG_INHERIT_LOCK_HELD=0

parse_orca_worktree_result() {
  local raw=$1 rest
  ORCA_WORKTREE_ID=${raw%%$'\t'*}
  if [ "$raw" = "$ORCA_WORKTREE_ID" ]; then
    WT=
    ORCA_TERMINAL=
    return 1
  fi
  rest=${raw#*$'\t'}
  WT=${rest%%$'\t'*}
  if [ "$rest" != "$WT" ]; then
    ORCA_TERMINAL=${rest#*$'\t'}
  else
    ORCA_TERMINAL=
  fi
}

spawn_abort_cleanup() {
  local status=$?
  if [ "$HERDR_PROJECTION_ABORT_CLEANUP" = 1 ] \
     && [ "$HERDR_PRESENTATION_ORDER_LOCK_HELD" != 1 ]; then
    if ! spawn_herdr_presentation_order_lock_acquire "${HERDR_PROJECTION_ABORT_SESSION:-}"; then
      echo "warning: herdr presentation focus lock unavailable; retaining the projection journal and refusing concurrent abort cleanup" >&2
      HERDR_PROJECTION_ABORT_CLEANUP=0
    fi
  fi
  if [ "$HERDR_PROJECTION_ABORT_CLEANUP" = 1 ]; then
    HERDR_PROJECTION_ABORT_CLEANUP=0
    fm_backend_herdr_projection_cleanup_exact \
      "$HERDR_PROJECTION_ABORT_SESSION" \
      "$HERDR_PROJECTION_ABORT_TASK_PANE" \
      "$HERDR_PROJECTION_ABORT_SEEDED_PANE" || true
  fi
  if [ "$HERDR_PRESENTATION_ORDER_LOCK_HELD" = 1 ]; then
    HERDR_PRESENTATION_ORDER_LOCK_HELD=0
    fm_lock_release "$HERDR_PRESENTATION_ORDER_LOCK" || true
  fi
  if [ "$ORCA_ABORT_CLEANUP" = 1 ]; then
    ORCA_ABORT_CLEANUP=0
    ORCA_ABORT_PRESERVE_RECORD=0
    if [ -n "${ORCA_TERMINAL:-}" ]; then
      if [ -n "${ORCA_MISSION_TAB:-}" ]; then
        fm_backend_orca_close "$ORCA_TERMINAL" 2>/dev/null || ORCA_ABORT_PRESERVE_RECORD=1
      else
        fm_backend_kill orca "$ORCA_TERMINAL" 2>/dev/null || true
      fi
    fi
    if [ "$ORCA_ABORT_PRESERVE_RECORD" = 1 ]; then
      echo "warning: Orca mission tab close for $ID was not confirmed; preserving its record for teardown" >&2
    fi
    if [ "$ORCA_ABORT_PRESERVE_RECORD" = 0 ] && [ -n "${ORCA_WORKTREE_ID:-}" ]; then
      fm_backend_remove_worktree orca "$ORCA_WORKTREE_ID" 2>/dev/null || ORCA_ABORT_PRESERVE_RECORD=1
    fi
    if [ "$ORCA_ABORT_PRESERVE_RECORD" = 1 ] && [ -n "${ORCA_WORKTREE_ID:-}" ]; then
      mkdir -p "$STATE" 2>/dev/null || true
      if [ -d "$STATE" ]; then
        {
          echo "window=$W"
          echo "worktree=${WT:-}"
          echo "project=$PROJ_ABS"
          echo "harness=$HARNESS"
          echo "kind=$KIND"
          [ -z "${MODE:-}" ] || echo "mode=$MODE"
          [ -z "${YOLO:-}" ] || echo "yolo=$YOLO"
          echo "tasktmp=${TASK_TMP:-}"
          echo "model=${MODEL:-default}"
          echo "effort=${EFFORT:-default}"
          echo "backend=orca"
          echo "endpoint_task_id=$ID"
          echo "orca_worktree_id=$ORCA_WORKTREE_ID"
          # A record that names a hosting workspace may name only a mission tab, never
          # the worktree-bound endpoint Orca returned before that tab existed. A
          # record that never minted one says so explicitly, because a missing
          # terminal is otherwise the signal of incomplete metadata.
          if [ -n "${ORCA_MISSION_TAB:-}" ]; then
            echo "orca_host_workspace_id=$ORCA_HOST_WORKSPACE_ID"
            echo "terminal=$ORCA_MISSION_TAB"
          else
            echo "orca_mission_tab=none"
            [ -z "${ORCA_TERMINAL:-}" ] || echo "terminal=$ORCA_TERMINAL"
          fi
        } > "$STATE/$ID.meta" 2>/dev/null || true
      fi
    fi
  fi
  if [ "$TUIOS_ABORT_CLEANUP" = 1 ]; then
    TUIOS_ABORT_CLEANUP=0
    fm_backend_tuios_kill "$TUIOS_SES:$TUIOS_WINDOW_ID" '' "sq-$ID" >/dev/null 2>&1 || true
    fm_backend_tuios_unname_workspace_if_empty "$TUIOS_SES" "$TUIOS_WORKSPACE_ID" "sq-$ID" >/dev/null 2>&1 || \
      echo "warning: could not release the task workspace for $ID; its exact workspace name is preserved" >&2
  fi
  if [ "$HERDR_CORE_ABORT_CLEANUP" = 1 ] && [ -n "$HERDR_CORE_ADDRESS" ]; then
    HERDR_CORE_ABORT_CLEANUP=0
    # Exactly the address this spawn created, verified against its own task
    # label by the adapter: no sweep, no name, and no other terminal.
    fm_backend_herdr_core_kill "$HERDR_CORE_SESSION:$HERDR_CORE_ADDRESS" '' "sq-$ID" >/dev/null 2>&1 || \
      echo "warning: could not close the herdr-core terminal $HERDR_CORE_SESSION:$HERDR_CORE_ADDRESS for $ID; close that exact address by hand: HC_SESSION=$HERDR_CORE_SESSION hc kill $HERDR_CORE_ADDRESS; HC_SESSION=$HERDR_CORE_SESSION hc rm $HERDR_CORE_ADDRESS" >&2
  fi
  if [ -n "${SPAWN_TUIOS_LEASE:-}" ]; then
    tuios_release_lease "$SPAWN_TUIOS_LEASE" || true
  fi
  if [ "$SPAWN_TASK_LOCK_HELD" = 1 ]; then
    SPAWN_TASK_LOCK_HELD=0
    fm_lock_release "$SPAWN_TASK_LOCK" || true
  fi
  if [ "$CONFIG_INHERIT_LOCK_HELD" = 1 ]; then
    CONFIG_INHERIT_LOCK_HELD=0
    fm_lock_release "$CONFIG_INHERIT_LOCK" || true
  fi
  # Last, because it consumes the captured stderr and restores the caller's own.
  spawn_backend_refusal_settle "$status" || true
  return "$status"
}
trap spawn_abort_cleanup EXIT

# One bounded lock per live Herdr session/socket, shared across all bases.
# <session> is required so XO and primary spawns serialize against the
# same session without writing any other base's state directory.
spawn_herdr_presentation_order_lock_acquire() {
  local session=${1:-} attempt lock_path
  [ -n "$session" ] || session=$(fm_backend_herdr_session)
  lock_path=$(fm_backend_herdr_presentation_session_lock_path "$session") || return 1
  HERDR_PRESENTATION_ORDER_LOCK="$lock_path"
  attempt=0
  while [ "$attempt" -lt 50 ]; do
    if fm_lock_try_acquire "$HERDR_PRESENTATION_ORDER_LOCK"; then
      HERDR_PRESENTATION_ORDER_LOCK_HELD=1
      return 0
    fi
    sleep 0.1
    attempt=$((attempt + 1))
  done
  return 1
}

spawn_herdr_presentation_order_lock_release() {
  [ "$HERDR_PRESENTATION_ORDER_LOCK_HELD" = 1 ] || return 0
  HERDR_PRESENTATION_ORDER_LOCK_HELD=0
  fm_lock_release "$HERDR_PRESENTATION_ORDER_LOCK" || true
}

# Batch dispatch (see header): when the first positional is an `id=repo` pair, treat every
# positional as one and spawn each by re-execing this script in single-task mode. We use
# the SQUAD_ROOT path (not $0) so it works whatever cwd or relative path invoked us, and reuse
# the single path verbatim. A failed pair is reported and skipped; the rest still launch;
# exit is non-zero if any pair failed. Single-task invocations never carry an '=' in arg
# one (task ids are bare slugs), so they fall straight through to the logic below.
idpart=${POS[0]:-}
idpart=${idpart%%=*}
if [ "${#POS[@]}" -gt 0 ] && [ "${POS[0]}" != "$idpart" ] && case "$idpart" in */*) false ;; *) true ;; esac; then
  if [ "$KIND" != xo ] && [ -z "$HARNESS_ARG" ] && [ -f "$CONFIG/crew-dispatch.json" ]; then
    echo "error: config/crew-dispatch.json is active - pass an explicit harness resolved from the dispatch rules (the consultation backstop, so the rules are never silently skipped)." >&2
    exit 1
  fi
  # A batch coordinator only re-execs this script once per task; each child owns
  # its own backend refusal record, so the coordinator records nothing itself.
  spawn_backend_refusal_capture_end
  BACKEND_CONFIGURED=
  if [ "$DECISION_PROFILE_SET" -eq 1 ] || [ "$DECISION_REASON_SET" -eq 1 ] || [ "$QUOTA_SET" -eq 1 ]; then
    echo "error: --decision-profile, --decision-reason and --quota-summary are per task; spawn each pair singly to set its decision" >&2
    exit 1
  fi
  rc=0
  shared_args=()
  [ -z "$HARNESS_ARG" ] || shared_args+=(--harness "$HARNESS_ARG")
  [ -z "$MODEL" ] || shared_args+=(--model "$MODEL")
  [ -z "$EFFORT" ] || shared_args+=(--effort "$EFFORT")
  [ -z "$BACKEND_ARG" ] || shared_args+=(--backend "$BACKEND_ARG")
  [ "$ACCOUNT_SET" -eq 0 ] || shared_args+=(--account "$ACCOUNT_ARG")
  # One delivery contract applies to every pair in a batch, exactly like the shared
  # harness. Each pair still re-validates it against its own brief, so a batch
  # spanning several modes is two invocations rather than a silent mixed dispatch.
  [ "$MODE_SET" -eq 0 ] || shared_args+=(--mode "$MODE")
  [ "$YOLO_SET" -eq 0 ] || shared_args+=(--yolo "$YOLO")
  for pair in "${POS[@]}"; do
    case "$pair" in
      *=*) : ;;
      *) echo "error: batch dispatch expects every argument as id=repo; got '$pair'" >&2; rc=2; continue ;;
    esac
    if [ "$KIND" = xo ]; then
      echo "error: batch dispatch does not support --xo; spawn each XO explicitly" >&2
      rc=2
      continue
    elif [ "$KIND" = recon ]; then
      if SQUAD_SPAWN_NO_GUARD=1 "$SQUAD_ROOT/bin/sq-spawn.sh" "${pair%%=*}" "${pair#*=}" "${shared_args[@]+"${shared_args[@]}"}" --recon; then :; else echo "batch: FAILED to spawn ${pair%%=*} (${pair#*=})" >&2; rc=1; fi
    else
      if SQUAD_SPAWN_NO_GUARD=1 "$SQUAD_ROOT/bin/sq-spawn.sh" "${pair%%=*}" "${pair#*=}" "${shared_args[@]+"${shared_args[@]}"}"; then :; else echo "batch: FAILED to spawn ${pair%%=*} (${pair#*=})" >&2; rc=1; fi
    fi
  done
  exit "$rc"
fi
ID=${POS[0]}
fm_task_id_creation_valid "$ID" || { echo "error: invalid task id" >&2; exit 2; }
# Custody before the first write: a durable mission is launched only once the
# durable core confirms its admission, and never as an XO.
if [ "$KIND" != xo ]; then
  durable_custody_check "$ID" admission spawn retry || exit 3
fi
SPAWN_TASK_LOCK="$STATE/.spawn-$ID.lock"
if ! fm_lock_try_acquire "$SPAWN_TASK_LOCK"; then
  echo "error: another spawn is already creating task $ID" >&2
  exit 1
fi
SPAWN_TASK_LOCK_HELD=1
PROJ=
ARG3=
XO_HOME=

if [ "$KIND" = xo ]; then
  case "${POS[1]:-}" in
    ''|claude|codex|opencode|pi|pi-signed|grok|kimi|muse)
      ARG3=${POS[1]:-}
      ;;
    *' '*)
      if [ "${#POS[@]}" -gt 2 ] || [ -d "${POS[1]}" ]; then
        XO_HOME=${POS[1]}
        ARG3=${POS[2]:-}
      else
        ARG3=${POS[1]}
      fi
      ;;
    *)
      XO_HOME=${POS[1]}
      ARG3=${POS[2]:-}
      ;;
  esac
else
  PROJ=${POS[1]}
  ARG3=${POS[2]:-}
fi
[ -z "$HARNESS_ARG" ] || ARG3=$HARNESS_ARG

# The verified launch command per adapter. The knowledge half of each adapter
# (busy-state source, exit command, dialogs, quirks) lives in the harness-adapters skill.
launch_template() {
  local harness=$1 kind=${2:-ship}
  # shellcheck disable=SC2016  # single quotes are deliberate: $(cat ...) expands in the operator pane, not here
  case "$harness" in
    # CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false disables claude's interactive
    # predicted-next-prompt ghost text, which renders as dim/faint text inside an
    # otherwise-empty composer and would otherwise read like real typed input when
    # Squad captures the pane (see the harness-adapters skill). It is a per-launch env
    # prefix scoped to this Squad-launched agent; it never touches the commander's
    # global config. The CLI's --prompt-suggestions flag is print/SDK-mode only and
    # does NOT suppress the interactive ghost text (verified empirically), so the env
    # var is the correct control. The dim-aware composer reader in sq-tmux-lib.sh is
    # the defense-in-depth backstop for any pane this flag cannot reach.
    claude) printf '%s' 'CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false claude --dangerously-skip-permissions __MODELFLAG____EFFORTFLAG__"$(__OPINPUT__ encode launch-brief < __BRIEF__)"' ;;
    codex)
      # herdr-core only: codex must run with --no-daemon, or the commands it
      # runs execute outside hc's terminal and disappear from its record
      # (docs/herdr-core-backend.md "Harness note"). The flag is applied on this
      # backend alone, so every other backend's codex launch stays
      # byte-identical.
      local codex_nodaemon=
      [ "${BACKEND:-}" = herdr-core ] && codex_nodaemon='--no-daemon '
      if [ "$kind" = xo ]; then
        printf '%s' "codex $codex_nodaemon"'__MODELFLAG____EFFORTFLAG__--dangerously-bypass-approvals-and-sandbox "$(__OPINPUT__ encode launch-brief < __BRIEF__)"'
      else
        printf '%s' "codex $codex_nodaemon"'__MODELFLAG____EFFORTFLAG__--dangerously-bypass-approvals-and-sandbox -c "notify=[\"bash\",\"-c\",\"touch __TURNEND__\"]" "$(__OPINPUT__ encode launch-brief < __BRIEF__)"'
      fi
      ;;
    opencode) printf '%s' 'OPENCODE_CONFIG_CONTENT='\''{"permission":{"*":"allow"}}'\'' opencode __MODELFLAG__--prompt "$(__OPINPUT__ encode launch-brief < __BRIEF__)"' ;;
    pi|pi-signed)
      if [ "$kind" = xo ]; then
        printf '%s%s' "$harness" ' __MODELFLAG____EFFORTFLAG__-e __PITURNEND__ -e __PIWATCH__ "$(__OPINPUT__ encode launch-brief < __BRIEF__)"'
      else
        printf '%s%s' "$harness" ' __MODELFLAG____EFFORTFLAG__-e __PIEXT__ __ORCASTATUS____PISESSION____PIPROMPT__'
      fi
      ;;
    # grok (Grok Build TUI): a positional prompt starts the supervised interactive
    # session. --always-approve auto-approves every tool execution (verified: the
    # operator runs fully autonomously, no permission gate), which an unattended
    # operator needs; it is the targeted equivalent of claude's
    # --dangerously-skip-permissions. grok's turn-end signal does NOT ride the
    # launch command - it is a Stop-event hook installed below (global hook +
    # per-task pointer), so the template is identical for ship/recon/XO.
    grok) printf '%s' 'grok --always-approve __MODELFLAG____EFFORTFLAG__"$(__OPINPUT__ encode launch-brief < __BRIEF__)"' ;;
    # Kimi Code rejects a positional prompt, so it launches bare and receives
    # only an absolute brief pointer after the TUI readiness gate below.
    # Its turn-end signal is a globally configured Stop hook plus a guarded
    # per-task worktree token, so no launch placeholder belongs here.
    kimi) printf '%s' '__KIMIBIN__ __MODELFLAG__--auto' ;;
    # muse (Muse Code): a positional prompt starts the supervised interactive
    # session. --yolo is the single flag that makes an operator pane viable: muse
    # ships approval prompts AND a filesystem/network sandbox ON by default
    # (--sandbox-network defaults to proxy-only, which refuses outright without a
    # managed proxy), and it gates a fresh workspace behind a trust dialog. One
    # --yolo disables approval, disables the sandbox so git and network work, and
    # trusts the workspace for the run, so no dialog appears on the fresh
    # per-task worktree (verified, muse 0.1.0-R708.1).
    # MUSE_EXPERIMENTAL_FOREIGN_PERSONAL_CONTEXT_KILL=on is the privacy control:
    # muse otherwise loads the OPERATOR's foreign personal rules from ~/.claude
    # into every run and ships them to Meta-hosted inference, even under an
    # isolated XDG_CONFIG_HOME. exec mode's --no-foreign-personal-context flag is
    # NOT accepted by the interactive TUI (it exits with "unexpected argument"),
    # so this env var is the only control that reaches a pane worker. Verified to
    # drop the foreign rules_file context block while KEEPING the project's own
    # AGENTS.md rules, which the operator contract depends on.
    # muse's turn-end signal rides neither the launch command nor a hook: its
    # plugin engine is off in the default build, so Squad folds muse's own
    # session event log instead (bin/sq-busy-lib.sh), bound by the sidecar
    # written below. Nothing to place in the template for it.
    # codex, opencode, and kimi are also markerless and share this inherited-marker hazard; changing their verified launch boundaries belongs in follow-up work.
    muse) printf '%s' 'env -u CLAUDECODE -u PI_CODING_AGENT -u GROK_AGENT -u SQUAD_PI_HARNESS XDG_CONFIG_HOME=__MUSECONFIG__ XDG_DATA_HOME=__MUSEDATA__ MUSE_EXPERIMENTAL_FOREIGN_PERSONAL_CONTEXT_KILL=on __MUSEBIN__ --yolo __MODELFLAG____EFFORTFLAG__"$(__OPINPUT__ encode launch-brief < __BRIEF__)"' ;;
    *) return 1 ;;
  esac
}

case "$ARG3" in
  *' '*)  # raw launch command (unverified-adapter escape hatch)
    LAUNCH=$ARG3
    HARNESS=""
    decision_reason_source='explicit raw launch command'
    for word in $LAUNCH; do
      case "$word" in [A-Za-z_]*=*) continue ;; *) HARNESS=$(basename "$word"); break ;; esac
    done
    ;;
  '')
    # No explicit harness: resolve from config. An XO AGENT launches on the
    # XO harness (config/xo-harness -> config/crew-harness -> own);
    # every other kind uses the operator harness only when no dispatch profile file is
    # active. Resolving here on every spawn is what makes the split DURABLE - a
    # respawn (recovery, /updatesquad, restart) re-resolves, so
    # config/xo-harness keeps governing XO launches across restarts.
    # The launch_template lookup below is the unverified-adapter guard for both
    # kinds: a harness with no template aborts the spawn.
    if [ "$KIND" = xo ]; then
      HARNESS=$("$SQUAD_ROOT/bin/sq-harness.sh" XO)
      harness_src='config/xo-harness (falling back to config/crew-harness)'
    else
      if [ -f "$CONFIG/crew-dispatch.json" ]; then
        echo "error: config/crew-dispatch.json is active - pass an explicit harness resolved from the dispatch rules (the consultation backstop, so the rules are never silently skipped)." >&2
        exit 1
      fi
      HARNESS=$("$SQUAD_ROOT/bin/sq-harness.sh" crew)
      harness_src='config/crew-harness'
      crew_pin=
      [ ! -f "$CONFIG/crew-harness" ] || crew_pin=$(tr -d '[:space:]' < "$CONFIG/crew-harness" || true)
      if [ -n "$crew_pin" ] && [ "$crew_pin" != default ]; then
        decision_reason_source='config/crew-harness default'
      else
        decision_reason_source='detected own harness (no config/crew-harness pin)'
      fi
    fi
    LAUNCH=$(launch_template "$HARNESS" "$KIND") || { echo "error: no launch template for harness '$HARNESS' (from $harness_src or detection); pass a raw launch command to use an unverified adapter" >&2; exit 1; }
    ;;
  *)
    HARNESS=$ARG3
    decision_reason_source='explicit harness argument'
    LAUNCH=$(launch_template "$HARNESS" "$KIND") || { echo "error: unknown harness '$HARNESS'; pass a raw launch command to use an unverified adapter" >&2; exit 1; }
    ;;
esac
if [ -f "$CONFIG/crew-dispatch.json" ] && [ "$KIND" != xo ]; then
  decision_reason_source="$decision_reason_source; config/crew-dispatch.json active"
fi

case "$HARNESS" in
  pi|pi-signed) LAUNCH="SQUAD_PI_HARNESS=$HARNESS $LAUNCH" ;;
esac

# muse is verified as a OPERATOR/RECON adapter only. An XO is a Squad
# instance, so it needs a primary supervision protocol; muse has none, and its
# Claude-compatible hook dialect explicitly rejects the model-reawakening and
# asyncRewake handlers that Squad's primary turn-end supervision is built on
# (muse 0.1.0-R708.1). Refusing here keeps that gap loud instead of standing up a
# XO whose supervision cycle could never be armed.
if [ "$KIND" = xo ] && [ "$HARNESS" = muse ]; then
  echo "error: muse is a verified operator/recon adapter only and cannot run an XO; it has no primary supervision protocol. Select a harness verified for XOs." >&2
  exit 1
fi

# pi-signed is an explicitly selected executable identity, not an alias that may
# silently fall back to pi. Resolve it from PATH before creating an endpoint and
# retain the literal name in the launch command and task metadata.
if [ "$HARNESS" = pi-signed ] && ! command -v pi-signed >/dev/null 2>&1; then
  echo "error: pi-signed executable not found on PATH; install the signed Pi wrapper or select a different verified harness" >&2
  exit 1
fi

# Claude account axis (docs/configuration.md "Claude account selection"):
# --account is a per-spawn selector into config/claude-accounts, scoped to
# harness=claude only, so Squad can move an operator onto a different
# already-authenticated Claude account when the active one hits its session
# limit. It fails closed - an unknown label or a config dir that is not
# logged in refuses here, before any endpoint exists, rather than silently
# falling back to whatever CLAUDE_CONFIG_DIR this Squad process happens to
# already carry.
SPAWN_CLAUDE_CONFIG_DIR=
if [ "$ACCOUNT_SET" -eq 1 ]; then
  [ "$HARNESS" = claude ] || {
    echo "error: --account applies only to harness=claude; got harness=$HARNESS" >&2
    exit 1
  }
  SPAWN_CLAUDE_CONFIG_DIR=$("$SCRIPT_DIR/sq-claude-account.sh" verify "$ACCOUNT_ARG") || exit 1
fi

# config/xo-harness may carry optional model/effort tokens alongside the
# harness ("<harness> [<model>] [<effort>]"). They apply only when this is a
# --xo spawn and no explicit per-spawn harness/raw launch was supplied, so
# the harness itself came from the XO config fallback chain. Resolving
# here on every spawn makes the pin durable across respawns. Precedence: explicit
# --model/--effort flags still win over the file's tokens.
if [ "$KIND" = xo ] && [ -z "$ARG3" ]; then
  if [ "$MODEL_SET" -eq 0 ]; then
    SM_MODEL=$("$SCRIPT_DIR/sq-harness.sh" XO-model)
    [ -z "$SM_MODEL" ] || MODEL=$SM_MODEL
  fi
  if [ "$EFFORT_SET" -eq 0 ]; then
    SM_EFFORT=$("$SCRIPT_DIR/sq-harness.sh" XO-effort)
    if [ -n "$SM_EFFORT" ]; then
      case "$SM_EFFORT" in
        low|medium|high|xhigh|max) EFFORT=$SM_EFFORT ;;
        *) echo "warning: config/xo-harness effort token '$SM_EFFORT' is not one of low, medium, high, xhigh, max; ignoring" >&2 ;;
      esac
    fi
  fi
fi

if [ "$KIND" != xo ]; then
  decision_args=(--harness "$HARNESS" --model "${MODEL:-default}" --effort "${EFFORT:-default}")
  if [ "$DECISION_PROFILE_SET" -eq 1 ]; then
    decision_args+=(--profile "$DECISION_PROFILE_ARG")
  elif [ "$DECISION_REASON_SET" -eq 1 ]; then
    decision_args+=(--reason "$DECISION_REASON_ARG")
  else
    decision_args+=(--reason "$decision_reason_source")
  fi
  [ "$QUOTA_SET" -eq 0 ] || decision_args+=(--quota-summary "$QUOTA_SUMMARY_ARG")
  SQUAD_DATA_OVERRIDE="$DATA" "$SCRIPT_DIR/sq-dispatch-log.sh" "$ID" decision "${decision_args[@]}" || true
fi

XO_registry_value() {
  XO_registry_field "$DATA/XOs.md" "$1" "$2"
}

shell_quote() {
  printf "'"
  printf '%s' "$1" | sed "s/'/'\\\\''/g"
  printf "'"
}

resolve_kimi_binary() {
  local candidate dir fallback
  candidate=$(command -v kimi 2>/dev/null || true)
  if [ -n "$candidate" ] && [ -x "$candidate" ]; then
    case "$candidate" in
      /*) printf '%s\n' "$candidate"; return 0 ;;
      *)
        dir=$(cd "$(dirname "$candidate")" 2>/dev/null && pwd -P) || dir=
        if [ -n "$dir" ]; then
          printf '%s/%s\n' "$dir" "$(basename "$candidate")"
          return 0
        fi
        ;;
    esac
  fi
  fallback="${HOME:-}/.kimi-code/bin/kimi"
  if [ -n "${HOME:-}" ] && [ -x "$fallback" ]; then
    printf '%s\n' "$fallback"
    return 0
  fi
  echo "error: kimi executable not found; searched PATH for 'kimi' and fallback '$fallback'" >&2
  return 1
}

resolve_muse_binary() {
  local candidate dir
  candidate=$(command -v muse 2>/dev/null || true)
  if [ -n "$candidate" ] && [ -x "$candidate" ]; then
    case "$candidate" in
      /*) printf '%s\n' "$candidate"; return 0 ;;
      *)
        dir=$(cd "$(dirname "$candidate")" 2>/dev/null && pwd -P) || dir=
        if [ -n "$dir" ]; then
          printf '%s/%s\n' "$dir" "$(basename "$candidate")"
          return 0
        fi
        ;;
    esac
  fi
  echo "error: muse executable not found on PATH; install Muse Code or select a different verified harness" >&2
  return 1
}

# muse_credential_present: 0 when a launched muse pane can reach its provider
# without an interactive login. muse offers exactly two credential paths
# (verified, muse 0.1.0-R708.1): the META_API_KEY environment variable, which
# always takes priority, and a stored credential written by `muse auth set` or
# `muse login` into <config>/muse/auth.json. This is a PREFLIGHT rather than a
# rendered-screen check because an unauthenticated pane does not exit - it sits
# on an OAuth device-code prompt ("Sign in at this page ... Waiting for
# approval...") waiting for a human who is not there, which would look to
# supervision like a wedged worker rather than a missing credential.
muse_worker_meta_api_key_present() {
  local session worker_env
  [ "$BACKEND" = tmux ] || return 1
  if [ -n "${TMUX:-}" ]; then
    session=$(tmux display-message -p '#S' 2>/dev/null) || return 1
  else
    tmux has-session -t Squad 2>/dev/null || return 1
    session=Squad
  fi
  worker_env=$(tmux show-environment -t "$session" META_API_KEY 2>/dev/null) || return 1
  case "$worker_env" in
    META_API_KEY=?*) return 0 ;;
  esac
  return 1
}

muse_credential_present() {
  local auth=$1
  [ -s "$auth" ] || muse_worker_meta_api_key_present
}

model_flag_for_harness() {
  local harness=$1 model=$2
  [ -n "$model" ] && [ "$model" != default ] || return 0
  case "$harness" in
    claude|codex|opencode|pi|pi-signed|grok|kimi|muse)
      printf -- '--model %s ' "$(shell_quote "$model")"
      ;;
  esac
}

effort_flag_for_harness() {
  local harness=$1 effort=$2
  [ -n "$effort" ] && [ "$effort" != default ] || return 0
  case "$harness" in
    claude)
      case "$effort" in
        low|medium|high|xhigh|max) printf -- '--effort %s ' "$(shell_quote "$effort")" ;;
      esac
      ;;
    codex)
      # The installed codex config schema uses model_reasoning_effort, and the
      # bundled model catalog advertises low|medium|high|xhigh. Omit max rather
      # than passing an unsupported value.
      case "$effort" in
        low|medium|high|xhigh) printf -- '-c %s ' "$(shell_quote "model_reasoning_effort=\"$effort\"")" ;;
      esac
      ;;
    grok)
      # grok exposes both --effort and --reasoning-effort; Squad's profile
      # axis is the reasoning knob. As of grok 0.2.99, --reasoning-effort accepts
      # only low|medium|high and rejects both xhigh and max, so omit those rather
      # than passing a known-bad value.
      case "$effort" in
        low|medium|high) printf -- '--reasoning-effort %s ' "$(shell_quote "$effort")" ;;
      esac
      ;;
    pi|pi-signed)
      # Pi 0.80.6 accepts the full shared effort vocabulary, including max, through
      # its --thinking flag.
      case "$effort" in
        low|medium|high|xhigh|max) printf -- '--thinking %s ' "$(shell_quote "$effort")" ;;
      esac
      ;;
    muse)
      # muse 0.1.0-R708.1 --reasoning-effort accepts none|minimal|low|medium|
      # high|xhigh|ultra and defaults to high, so low..xhigh map straight across.
      # ultra is muse's max-CLASS level, so Squad's max maps onto it - but
      # only ever as an EXPLICIT commander choice, never as a fallback, because
      # AGENTS.md section 4 forbids selecting max without commander preference and
      # the omitted effort here leaves muse on its own high default. muse's extra
      # none/minimal levels sit below Squad's shared vocabulary and are
      # deliberately unreachable rather than remapped onto low.
      case "$effort" in
        low|medium|high|xhigh) printf -- '--reasoning-effort %s ' "$(shell_quote "$effort")" ;;
        max) printf -- '--reasoning-effort %s ' "$(shell_quote ultra)" ;;
      esac
      ;;
    # opencode's interactive `opencode --prompt` launch has a verified --model
    # flag but no verified effort flag. Its `opencode run --variant` flag belongs
    # to a different, non-interactive launch mode, so sq-spawn does not pass it.
    # kimi likewise has no reasoning-effort flag; the requested axis stays in
    # task metadata but never reaches the launch command.
  esac
}

case "$LAUNCH" in
  *__MUSEBIN__*)
    MUSE_BIN=$(resolve_muse_binary) || exit 1
    MUSE_CONFIG_HOME=$(resolve_directory_input XDG_CONFIG_HOME "${XDG_CONFIG_HOME:-${HOME:-}/.config}") || exit 1
    MUSE_DATA_HOME=$(resolve_directory_input XDG_DATA_HOME "${XDG_DATA_HOME:-${HOME:-}/.local/share}") || exit 1
    MUSE_AUTH_FILE="$MUSE_CONFIG_HOME/muse/auth.json"
    if ! muse_credential_present "$MUSE_AUTH_FILE"; then
      if [ -n "${META_API_KEY:-}" ]; then
        echo "error: muse has no worker-reachable credential; META_API_KEY is set for sq-spawn but cannot be proven present in the $BACKEND worker environment. Store the unit credential at '$MUSE_AUTH_FILE' with 'muse login' or 'muse auth set --api-key-stdin'. The secret will not be copied into the launch command." >&2
      else
        echo "error: muse has no worker-reachable credential; META_API_KEY cannot be proven present in the $BACKEND worker environment and '$MUSE_AUTH_FILE' is absent or empty. Store the unit credential with 'muse login' or 'muse auth set --api-key-stdin'." >&2
      fi
      exit 1
    fi
    LAUNCH=${LAUNCH//__MUSEBIN__/$(shell_quote "$MUSE_BIN")}
    LAUNCH=${LAUNCH//__MUSECONFIG__/$(shell_quote "$MUSE_CONFIG_HOME")}
    LAUNCH=${LAUNCH//__MUSEDATA__/$(shell_quote "$MUSE_DATA_HOME")}
    ;;
esac

case "$LAUNCH" in
  *__KIMIBIN__*)
    KIMI_BIN=$(resolve_kimi_binary) || exit 1
    LAUNCH=${LAUNCH//__KIMIBIN__/$(shell_quote "$KIMI_BIN")}
    if [ "$KIND" != xo ]; then
      "$SQUAD_ROOT/bin/sq-kimi-turnend-hook.sh" install || {
        echo "error: refusing Kimi spawn because the global turn-end hook could not be installed safely" >&2
        exit 1
      }
    fi
    ;;
esac

json_escape() {
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

resolved_existing_dir() {
  local path=$1
  [ -d "$path" ] || { echo "error: Squad home does not exist or is not a directory: $path" >&2; return 1; }
  cd "$path" && pwd -P
}

resolve_project_dir_arg() {
  local path=$1
  case "$path" in
    projects/*) printf '%s/%s\n' "$PROJECTS" "${path#projects/}" ;;
    *) printf '%s\n' "$path" ;;
  esac
}

path_is_ancestor_of() {
  local ancestor=$1 path=$2
  [ -n "$ancestor" ] || return 1
  [ -n "$path" ] || return 1
  [ "$ancestor" != "$path" ] || return 1
  case "$path" in
    "$ancestor"/*) return 0 ;;
  esac
  return 1
}

validate_Squad_home_for_spawn() {
  local id=$1 home=$2 abs_home abs_active_home abs_root marker_id
  abs_home=$(resolved_existing_dir "$home") || return 1
  abs_active_home=$(resolved_existing_dir "$SQUAD_BASE")
  abs_root=$(resolved_existing_dir "$SQUAD_ROOT")
  if [ "$abs_home" = "/" ]; then
    echo "error: XO home cannot be the filesystem root: $home" >&2
    return 1
  fi
  if [ "$abs_home" = "$abs_active_home" ]; then
    echo "error: XO home cannot be the active Squad home: $home" >&2
    return 1
  fi
  if [ "$abs_home" = "$abs_root" ]; then
    echo "error: XO home cannot be the Squad repo: $home" >&2
    return 1
  fi
  if path_is_ancestor_of "$abs_active_home" "$abs_home"; then
    echo "error: XO home cannot be inside the active Squad home: $home" >&2
    return 1
  fi
  if path_is_ancestor_of "$abs_root" "$abs_home"; then
    echo "error: XO home cannot be inside the Squad repo: $home" >&2
    return 1
  fi
  if path_is_ancestor_of "$abs_home" "$abs_active_home"; then
    echo "error: XO home cannot be an ancestor of the active Squad home: $home" >&2
    return 1
  fi
  if path_is_ancestor_of "$abs_home" "$abs_root"; then
    echo "error: XO home cannot be an ancestor of the Squad repo: $home" >&2
    return 1
  fi
  validate_Squad_operational_dirs "$abs_home" "$abs_active_home" "$abs_root" || return 1
  if [ ! -f "$abs_home/$SUB_HOME_MARKER" ]; then
    echo "error: Squad home $home is not a seeded XO home" >&2
    return 1
  fi
  marker_id=$(cat "$abs_home/$SUB_HOME_MARKER" 2>/dev/null || true)
  if [ "$marker_id" != "$id" ]; then
    echo "error: Squad home $home is marked for XO ${marker_id:-unknown}, expected $id" >&2
    return 1
  fi
  if [ ! -f "$abs_home/AGENTS.md" ]; then
    echo "error: $home is not a Squad home (missing AGENTS.md)" >&2
    return 1
  fi
  if [ ! -d "$abs_home/bin" ]; then
    echo "error: $home is not a Squad home (missing bin/)" >&2
    return 1
  fi
  printf '%s\n' "$abs_home"
}

validate_Squad_operational_dirs() {
  local abs_home=$1 abs_active_home=$2 abs_root=$3 name dir abs_dir
  for name in data state config projects; do
    dir="$abs_home/$name"
    if [ -L "$dir" ] && [ ! -e "$dir" ]; then
      echo "error: XO $name directory must resolve inside the XO home: $dir" >&2
      return 1
    fi
    if [ -d "$dir" ]; then
      abs_dir=$(cd "$dir" && pwd -P)
    elif [ -e "$dir" ]; then
      echo "error: XO $name path is not a directory: $dir" >&2
      return 1
    else
      abs_dir="$abs_home/$name"
    fi
    if ! path_is_ancestor_of "$abs_home" "$abs_dir"; then
      echo "error: XO $name directory must resolve inside the XO home: $dir" >&2
      return 1
    fi
    if [ "$abs_dir" = "$abs_active_home" ] || path_is_ancestor_of "$abs_active_home" "$abs_dir"; then
      echo "error: XO $name directory cannot be inside the active Squad home: $dir" >&2
      return 1
    fi
    if [ "$abs_dir" = "$abs_root" ] || path_is_ancestor_of "$abs_root" "$abs_dir"; then
      echo "error: XO $name directory cannot be inside the Squad repo: $dir" >&2
      return 1
    fi
  done
}

if [ "$KIND" = xo ]; then
  if [ -z "$XO_HOME" ] && [ -f "$STATE/$ID.meta" ]; then
    XO_HOME=$(grep '^home=' "$STATE/$ID.meta" | cut -d= -f2- || true)
  fi
  if [ -z "$XO_HOME" ]; then
    XO_HOME=$(XO_registry_value "$ID" home || true)
  fi
fi

if [ "$KIND" = xo ]; then
  [ -n "$XO_HOME" ] || { echo "error: no Squad home supplied or registered for $ID" >&2; exit 1; }
  PROJ_ABS=$(validate_Squad_home_for_spawn "$ID" "$XO_HOME")
  if [ -e "$DATA/XOs.md" ] || [ -L "$DATA/XOs.md" ]; then
    if ! XO_registry_validate_bindings "$DATA/XOs.md" resolve_path "$ID" "$XO_HOME"; then
      echo "error: $XO_REGISTRY_ERROR" >&2
      exit 1
    fi
    XO_PROJECTS=$XO_REGISTRY_MATCH_PROJECTS
  fi
  WT="$PROJ_ABS"
  # Local-HEAD sync: before launch, fast-forward this XO's worktree to the
  # PRIMARY checkout's current default-branch commit, so a freshly spawned or
  # recovery-respawned XO always runs the primary's version (AGENTS.md
  # spawn section). Purely local - no fetch: the base is a worktree of this same
  # repo and already holds the commit. ff-only and guarded; a dirty, diverged, or
  # wrong-branch base is left untouched and launches as-is. The agent re-reads
  # AGENTS.md fresh on launch, so no nudge is needed here.
  if sm_primary_head=$(primary_head_commit "$SQUAD_ROOT"); then
    sm_ff_out=$(ff_target "$PROJ_ABS" "XO $ID" "$sm_primary_head" yes yes 2>&1 || true)
    case "$sm_ff_out" in
      *': skipped:'*)
        sm_ff_line=$(first_line "$sm_ff_out")
        sm_ff_prefix="XO $ID: skipped: "
        sm_ff_reason=${sm_ff_line#"$sm_ff_prefix"}
        echo "warning: XO $ID sync skipped before launch: $sm_ff_reason" >&2
        ;;
    esac
  else
    echo "warning: XO $ID sync skipped before launch: primary default-branch commit cannot be resolved" >&2
  fi
  mkdir -p "$PROJ_ABS/state" || {
    echo "error: could not create XO state directory for $PROJ_ABS" >&2
    exit 1
  }
  if [ "${SQUAD_SKIP_XO_INHERIT:-0}" != 1 ]; then
    CONFIG_INHERIT_LOCK=$(fm_config_inherit_lock_path "$PROJ_ABS") || {
      echo "error: could not resolve XO inheritance lock for $PROJ_ABS" >&2
      exit 1
    }
    if ! fm_lock_acquire_wait "$CONFIG_INHERIT_LOCK"; then
      echo "error: could not acquire XO inheritance lock for $PROJ_ABS" >&2
      exit 1
    fi
    CONFIG_INHERIT_LOCK_HELD=1
    # Inheritance propagation: push the primary-authoritative live-safe local inheritance
    # surface into this XO base (sq-config-inherit-lib.sh).
    SQUAD_CONFIG_INHERIT_LIVE=1 \
      propagate_XO_inheritance "$SQUAD_BASE" "$PROJ_ABS" "$CONFIG" "$DATA" \
      || echo "warning: XO $ID inheritance failed for $PROJ_ABS" >&2
  fi
  if [ -f "$PROJ_ABS/data/charter.md" ]; then
    BRIEF="$PROJ_ABS/data/charter.md"
  else
    BRIEF="$DATA/$ID/brief.md"
  fi
else
  PROJ_ABS="$(cd "$(resolve_project_dir_arg "$PROJ")" && pwd)"
  WT=""
  BRIEF="$DATA/$ID/brief.md"
fi

# WORKFLOW.md is per-project mechanical configuration. The tracked repository
# manifest wins over the private base-local fallback; absence preserves the
# historical built-in defaults.
WORKFLOW_PATH=
WORKFLOW_JSON=
WORKFLOW_REPO="$PROJ_ABS/WORKFLOW.md"
WORKFLOW_PRIVATE="$CONFIG/workflow/$(basename "$PROJ_ABS").md"
if [ -f "$WORKFLOW_REPO" ]; then
  WORKFLOW_PATH="$WORKFLOW_REPO"
elif [ -f "$WORKFLOW_PRIVATE" ]; then
  WORKFLOW_PATH="$WORKFLOW_PRIVATE"
fi
WORKFLOW_VERSION=
if [ -n "$WORKFLOW_PATH" ]; then
  WORKFLOW_JSON=$("$SQUAD_ROOT/bin/sq-workflow.sh" parse "$WORKFLOW_PATH") || {
    echo "error: invalid WORKFLOW.md at $WORKFLOW_PATH" >&2
    exit 1
  }
  WORKFLOW_BUNDLE=("$WORKFLOW_PATH")
  [ -f "$PROJ_ABS/AGENTS.md" ] && WORKFLOW_BUNDLE+=("$PROJ_ABS/AGENTS.md")
  [ -d "$SQUAD_ROOT/.agents/skills" ] && WORKFLOW_BUNDLE+=("$SQUAD_ROOT/.agents/skills")
  WORKFLOW_VERSION=$("$SQUAD_ROOT/bin/sq-workflow.sh" hash "${WORKFLOW_BUNDLE[@]}")
fi

run_workspace_hook() {
  local phase=$1
  [ -n "$WORKFLOW_PATH" ] || return 0
  WORKFLOW_PATH="$WORKFLOW_PATH" SQUAD_BASE="$SQUAD_BASE" \
    "$SCRIPT_DIR/sq-hooks.sh" "$phase" "$WT" "$ID" \
    "${EXEC_ATTEMPT:-0}" "${EXEC_STATE:-}" "${WORKFLOW_VERSION:-}" "$(basename "$PROJ_ABS")"
}
[ -f "$BRIEF" ] || { echo "error: no brief at $BRIEF" >&2; exit 1; }

# Brief status instruction enforcement: refuse to launch if the brief
# lacks the status reporting instruction. Operators that cannot report
# status leave Squad blind to their state.
if ! grep -q '>>.*\.status' "$BRIEF"; then
  echo "error: brief $BRIEF is missing the status reporting instruction (>> ...status). Regenerate with bin/sq-brief.sh or add: echo '{state}: {note}' >> '<state-file>.status'" >&2
  exit 1
fi

# An unedited scaffold still carries the standalone {TASK} placeholder line;
# refuse before any endpoint exists so the operator never receives it.
if grep -qx '{TASK}' "$BRIEF"; then
  echo "error: brief $BRIEF still contains the literal {TASK} placeholder; replace it with the task description, acceptance criteria, and constraints before spawning" >&2
  exit 1
fi

# One key read from a dotenv file, nothing else: a blank line, a comment, an
# unrelated assignment, or no assignment for this name prints nothing, and an
# assignment whose value cannot be parsed whole prints nothing rather than a
# partial key. A later assignment for the same name wins; an unparseable one
# clears the earlier value instead of resurrecting it. The value goes to stdout
# and to no other sink.
dotenv_key() {
  local file=$1 name=$2
  [ -f "$file" ] && [ -r "$file" ] || return 0
  awk -v name="$name" '
    function trim(text) { sub(/^[[:blank:]]+/, "", text); sub(/[[:blank:]]+$/, "", text); return text }
    {
      line = $0
      sub(/\015$/, "", line)
      sub(/^[[:blank:]]+/, "", line)
      if (line == "" || substr(line, 1, 1) == "#") next
      sub(/^export[[:blank:]]+/, "", line)
      if (index(line, "=") == 0) next
      if (trim(substr(line, 1, index(line, "=") - 1)) != name) next
      found = 0
      value = ""
      raw = trim(substr(line, index(line, "=") + 1))
      if (raw == "") { found = 1; next }
      quote = substr(raw, 1, 1)
      if (quote == "\"" || quote == "\047") {
        rest = substr(raw, 2)
        end = index(rest, quote)
        if (end == 0) next
        inner = substr(rest, 1, end - 1)
        tail = trim(substr(rest, end + 1))
        if (tail != "" && substr(tail, 1, 1) != "#") next
        value = inner
      } else {
        sub(/[[:blank:]]+#.*$/, "", raw)
        value = trim(raw)
      }
      found = 1
    }
    END { if (found) printf "%s", value }
  ' "$file" 2>/dev/null
}

# Jev is advisory shadow-only: its response is logged separately and never
# supplies any spawn argument or changes the dispatch decision above.
# Its bearer key travels in the child environment only. The ambient value wins;
# only when the environment does not carry it is that single key read from this
# base's .env, with no other entry consulted and nothing exported into Squad's
# own environment. An absent file or key leaves the client's missing_key path.
JEV_BEARER=
if [ -z "${TYPESAFE_API_KEY:-}" ]; then
  JEV_BEARER=$(dotenv_key "$SQUAD_BASE/.env" TYPESAFE_API_KEY) || true
fi
(
  if [ -n "$JEV_BEARER" ]; then export TYPESAFE_API_KEY="$JEV_BEARER"; fi
  python3 "$SCRIPT_DIR/sq-jev-call.py" --id "$ID" --project "$PROJ_ABS" \
    --task-type "$KIND" --project-config "$CONFIG/crew-dispatch.json" \
    --config "$CONFIG/jev-dispatch.json" --data "$DATA"
) >/dev/null 2>&1 || true
unset JEV_BEARER

# Optional execution-playbook identity is validated before endpoint creation.
PLAYBOOK_LINES=$(grep -c '^Execution playbook: ' "$BRIEF" 2>/dev/null || true)
if [ "$PLAYBOOK_LINES" -gt 1 ]; then
  echo "error: brief $ID contains a duplicated execution playbook identity" >&2
  exit 1
fi
if [ "$PLAYBOOK_LINES" -eq 1 ]; then
  PLAYBOOK_LINE=$(grep '^Execution playbook: ' "$BRIEF")
  case "$PLAYBOOK_LINE" in
    'Execution playbook: id=bug-fix version=1') PLAYBOOK_META=bug-fix; PLAYBOOK_VERSION_META=1; EXPECTED_KINDS=strike ;;
    'Execution playbook: id=investigation version=1') PLAYBOOK_META=investigation; PLAYBOOK_VERSION_META=1; EXPECTED_KINDS=recon ;;
    'Execution playbook: id=react version=1') echo "error: react@1 is an execution profile, not a playbook; scaffold it with --playbook <id>@<version> --profile react@1 so the method owns the sequence and the profile carries the React constraints" >&2; exit 1 ;;
    'Execution playbook: id=feature version=1') PLAYBOOK_META=feature; PLAYBOOK_VERSION_META=1; EXPECTED_KINDS=strike ;;
    'Execution playbook: id=refactoring version=1') PLAYBOOK_META=refactoring; PLAYBOOK_VERSION_META=1; EXPECTED_KINDS=strike ;;
    'Execution playbook: id=prototype version=1') PLAYBOOK_META=prototype; PLAYBOOK_VERSION_META=1; EXPECTED_KINDS=recon ;;
    'Execution playbook: id=perf version=1') PLAYBOOK_META=perf; PLAYBOOK_VERSION_META=1; EXPECTED_KINDS=strike ;;
    'Execution playbook: id=hillclimb version=1') PLAYBOOK_META=hillclimb; PLAYBOOK_VERSION_META=1; EXPECTED_KINDS=strike ;;
    'Execution playbook: id=runtime-forensics version=1') PLAYBOOK_META=runtime-forensics; PLAYBOOK_VERSION_META=1; EXPECTED_KINDS=recon ;;
    'Execution playbook: id=trace-forensics version=1') PLAYBOOK_META='trace-forensics'; PLAYBOOK_VERSION_META=1; EXPECTED_KINDS=recon ;;
    'Execution playbook: id=visual-parity version=1') PLAYBOOK_META=visual-parity; PLAYBOOK_VERSION_META=1; EXPECTED_KINDS='recon strike' ;;
    'Execution playbook: id=multi-phase-plan version=1') PLAYBOOK_META=multi-phase-plan; PLAYBOOK_VERSION_META=1; EXPECTED_KINDS=recon ;;
    'Execution playbook: id=multi-phase-plan version=2') PLAYBOOK_META=multi-phase-plan; PLAYBOOK_VERSION_META=2; EXPECTED_KINDS=recon ;;
    'Execution playbook: id=eval version=1') PLAYBOOK_META='eval'; PLAYBOOK_VERSION_META=1; EXPECTED_KINDS=recon ;;
    'Execution playbook: id=plan-execute version=1') PLAYBOOK_META=plan-execute; PLAYBOOK_VERSION_META=1; EXPECTED_KINDS=strike ;;
    'Execution playbook: id=design-delivery version=1') PLAYBOOK_META=design-delivery; PLAYBOOK_VERSION_META=1; EXPECTED_KINDS=strike ;;
    *) echo "error: malformed or unsupported execution playbook identity in $BRIEF" >&2; exit 1 ;;
  esac
  case " $EXPECTED_KINDS " in
    *" $KIND "*) ;;
    *) echo "error: $PLAYBOOK_META@$PLAYBOOK_VERSION_META is compatible only with kind: ${EXPECTED_KINDS// / or }" >&2; exit 1 ;;
  esac
  # shellcheck disable=SC2016 # Backticks are literal brief syntax.
  grep -q "^# Execution playbook: \`$PLAYBOOK_META@$PLAYBOOK_VERSION_META\`$" "$BRIEF" || { echo "error: $PLAYBOOK_META@$PLAYBOOK_VERSION_META identity has no materialized contract" >&2; exit 1; }
  # A plan-execute brief carries the design as a materialized plan: the structural
  # gate refuses dispatch before any endpoint exists when that plan is incomplete.
  if [ "$PLAYBOOK_META" = plan-execute ]; then
    if ! plan_validate_out=$(SQUAD_BASE="$SQUAD_BASE" "$SCRIPT_DIR/sq-plan-validate.sh" "$ID" 2>&1); then
      printf '%s\n' "$plan_validate_out" >&2
      echo "error: $ID brief execution plan failed structural validation; materialize a complete plan before dispatch" >&2
      exit 1
    fi
  fi
fi

# An optional execution-profile identity attaches constraints to the playbook.
# Validate it here for the same reason as the playbook identity: a brief is
# edited after scaffolding, so a duplicated, unsupported, or truncated profile
# must never launch with Squad believing the constraints were applied.
PROFILE_LINES=$(grep -c '^Execution profile: ' "$BRIEF" 2>/dev/null || true)
if [ "$PROFILE_LINES" -gt 1 ]; then
  echo "error: brief $ID contains a duplicated execution profile identity" >&2
  exit 1
fi
if [ "$PROFILE_LINES" -eq 1 ]; then
  if [ "$PLAYBOOK_LINES" -eq 0 ]; then
    echo "error: brief $ID carries an execution profile without an execution playbook; add the playbook that owns the sequence, or regenerate with --playbook <id>@<version> --profile <id>@<version>" >&2
    exit 1
  fi
  PROFILE_LINE=$(grep '^Execution profile: ' "$BRIEF")
  case "$PROFILE_LINE" in
    'Execution profile: id=react version=1') PROFILE_META=react; PROFILE_VERSION_META=1; PROFILE_EXPECTED_KIND=strike ;;
    *) echo "error: malformed or unsupported execution profile identity in $BRIEF" >&2; exit 1 ;;
  esac
  [ "$KIND" = "$PROFILE_EXPECTED_KIND" ] || { echo "error: $PROFILE_META@$PROFILE_VERSION_META is compatible only with kind: $PROFILE_EXPECTED_KIND" >&2; exit 1; }
  # shellcheck disable=SC2016 # Backticks are literal brief syntax.
  grep -q "^# Execution profile: \`$PROFILE_META@$PROFILE_VERSION_META\`$" "$BRIEF" || { echo "error: $PROFILE_META@$PROFILE_VERSION_META identity has no materialized contract" >&2; exit 1; }
fi

delivery_rigor_rank() {  # <mode> -> 3 (most rigor) .. 1 (least); 0 = not a task mode
  case "$1" in
    drill) echo 3 ;;
    direct-PR) echo 2 ;;
    local-only) echo 1 ;;
    *) echo 0 ;;
  esac
}

# Brief/spawn delivery agreement, checked before any endpoint exists.
# sq-brief.sh records a ship brief's mode as a fixed "Delivery contract: mode=<mode>"
# line. A spawn that disagrees would launch a worker whose instructions and whose
# recorded task delivery differ, which is the exact drift this contract prevents.
if [ "$KIND" = strike ]; then
  PROJ_NAME=$(basename "$PROJ_ABS")
  BRIEF_MODE=$(sed -n 's/^Delivery contract: mode=\([^ ]*\).*$/\1/p' "$BRIEF" | head -n 1)
  if [ -z "$BRIEF_MODE" ]; then
    echo "warning: $BRIEF records no delivery contract line (scaffolded before ship briefs recorded one); launching on the explicit --mode $MODE - confirm its definition of done matches" >&2
  elif [ "$BRIEF_MODE" != "$MODE" ]; then
    echo "error: delivery mismatch for $ID: the brief says mode=$BRIEF_MODE but this spawn passed --mode $MODE; correct the flag or re-scaffold the brief so the worker's instructions and the task record agree" >&2
    exit 1
  fi
  # The registry holds the commander's standing posture, so dropping below it is
  # allowed (a current explicit commander instruction wins) but never silent. An
  # unregistered project resolves to the same drill standing default, which
  # is why the notice names the standing posture rather than the registry line. A
  # conditional policy is excluded: both of its legs are legitimate classifications.
  STANDING_MODE=$("$SQUAD_ROOT/bin/sq-project-mode.sh" --raw "$PROJ_NAME" 2>/dev/null | cut -d' ' -f1) || STANDING_MODE=
  if [ -n "$STANDING_MODE" ] && [ "$STANDING_MODE" != drill-prod-only ] \
     && [ "$(delivery_rigor_rank "$MODE")" -lt "$(delivery_rigor_rank "$STANDING_MODE")" ]; then
    echo "notice: $ID ships mode=$MODE while the standing posture for $PROJ_NAME is $STANDING_MODE - less rigor than the commander's standing posture; proceed only on a current explicit commander instruction or an intake judgment you can state" >&2
  fi
fi

BRIEF_DIR_REAL=$(cd "$(dirname "$BRIEF")" && pwd -P)
BRIEF_REAL="$BRIEF_DIR_REAL/$(basename "$BRIEF")"

# PROJ_ABS can still carry a symlinked path component (e.g. macOS's /tmp ->
# /private/tmp) when it came from the ship/recon branch's logical `pwd` above.
# Every backend's own current-path read (tmux's pane_current_path, herdr's
# foreground_cwd, zellij/cmux's active pwd probe against the live shell) can
# report the OS-level, physically-resolved cwd, so comparing it against a
# still-symlinked PROJ_ABS can misfire both ways: false-negative (the poll
# below never notices the pane left the project) or false-positive (the
# isolation guard refuses a spawn that never actually tangled). Canonicalize
# once here so every downstream comparison uses the same physical form
# (docs/herdr-backend.md "Known gaps").
PROJ_ABS_REAL=$(cd "$PROJ_ABS" 2>/dev/null && pwd -P) || PROJ_ABS_REAL="$PROJ_ABS"

real_path_or_raw() {  # <path>
  local path=$1 real
  if real=$(cd "$path" 2>/dev/null && pwd -P); then
    printf '%s\n' "$real"
  else
    printf '%s\n' "$path"
  fi
}

# Session-provider container-ensure + task creation. tmux stays exactly as P1
# left it (same session-name / new-window sequence, see bin/backends/tmux.sh);
# a herdr spawn goes through the version-gated, workspace-per-HOME,
# tab-per-task sequence in bin/backends/herdr.sh instead (D4/D5 as refined by
# docs/herdr-backend.md's "workspace-per-base" pass, AGENTS.md task
# herdr-sm-spaces-k4). Both branches converge on the same $T ("target") string
# that every downstream operation (send/capture/kill) already treats as opaque
# per-backend routing (fm_backend_resolve_selector).
validate_spawn_worktree() {  # <source> <inspect-target>
  local source=$1 inspect_target=$2 wt_real proj_real wt_top wt_top_real
  wt_real=
  if ! wt_real=$(cd "$WT" 2>/dev/null && pwd -P); then
    wt_real=
  fi
  proj_real=$PROJ_ABS_REAL
  wt_top=$(git -C "$WT" rev-parse --show-toplevel 2>/dev/null || true)
  wt_top_real=
  if ! wt_top_real=$(cd "$wt_top" 2>/dev/null && pwd -P); then
    wt_top_real=
  fi
  if [ -z "$wt_real" ] || [ -z "$wt_top_real" ] || [ "$wt_real" != "$wt_top_real" ] || [ "$wt_real" = "$proj_real" ]; then
    echo "error: $source did not yield an isolated worktree (resolved '$WT'; worktree root '${wt_top:-none}'; primary '$PROJ_ABS'); refusing to launch to avoid tangling the primary checkout. Inspect target $inspect_target" >&2
    exit 1
  fi
}

herdr_projection_meta_field_exact() {  # <meta> <key>
  local meta=$1 key=$2 count
  [ -f "$meta" ] && [ ! -L "$meta" ] || return 1
  count=$(grep -c "^${key}=" "$meta" 2>/dev/null || true)
  [ "$count" = 1 ] || return 1
  grep "^${key}=" "$meta" 2>/dev/null | cut -d= -f2-
}

# A stale presentation journal never grants launch authority.
# Under the session lock, authoritative metadata must identify one positively
# dead or agent-free endpoint before token inspection may allow flat fallback.
# Exact Herdr fields are retained for the narrower version 2 reclaim path.
herdr_projection_existing_meta_allows_flat() {  # <meta>
  local meta=$1 old_backend old_target old_session old_pane old_state target_session target_pane
  HERDR_RECOVERY_BACKEND=""
  HERDR_RECOVERY_WORKSPACE_ID=""
  HERDR_RECOVERY_TAB_ID=""
  HERDR_RECOVERY_PANE_ID=""
  old_backend=$(fm_backend_of_meta "$meta")
  old_target=$(fm_backend_target_of_meta "$meta")
  [ -n "$old_target" ] || {
    echo "error: existing metadata for $ID has no endpoint; refusing duplicate launch while its herdr presentation journal is quarantined" >&2
    return 1
  }
  HERDR_RECOVERY_BACKEND=$old_backend
  if [ "$old_backend" = herdr ]; then
    fm_backend_herdr_parse_target "$old_target" || {
      echo "error: existing herdr endpoint for $ID is malformed; refusing duplicate launch" >&2
      return 1
    }
    target_session=$SQUAD_BACKEND_HERDR_SESSION
    target_pane=$SQUAD_BACKEND_HERDR_PANE
    old_session=$(herdr_projection_meta_field_exact "$meta" herdr_session) || {
      echo "error: existing herdr metadata for $ID has an ambiguous session; refusing duplicate launch" >&2
      return 1
    }
    HERDR_RECOVERY_WORKSPACE_ID=$(herdr_projection_meta_field_exact "$meta" herdr_workspace_id) || {
      echo "error: existing herdr metadata for $ID has an ambiguous workspace; refusing duplicate launch" >&2
      return 1
    }
    HERDR_RECOVERY_TAB_ID=$(herdr_projection_meta_field_exact "$meta" herdr_tab_id) || {
      echo "error: existing herdr metadata for $ID has an ambiguous tab; refusing duplicate launch" >&2
      return 1
    }
    old_pane=$(herdr_projection_meta_field_exact "$meta" herdr_pane_id) || {
      echo "error: existing herdr metadata for $ID has an ambiguous pane; refusing duplicate launch" >&2
      return 1
    }
    [ "$target_session" = "$old_session" ] && [ "$target_pane" = "$old_pane" ] || {
      echo "error: existing herdr metadata for $ID has inconsistent endpoint identities; refusing duplicate launch" >&2
      return 1
    }
    HERDR_RECOVERY_PANE_ID=$old_pane
    fm_backend_herdr_server_ensure "$old_session" || {
      echo "error: existing herdr endpoint for $ID could not be inspected; refusing duplicate launch" >&2
      return 1
    }
    old_state=$(fm_backend_herdr_pane_agent_state "$old_session" "$old_pane")
    case "$old_state" in
      dead|no-agent) return 0 ;;
      live|unknown)
        echo "error: existing herdr endpoint for $ID is $old_state; refusing duplicate launch" >&2
        return 1
        ;;
    esac
  fi
  old_state=$(fm_backend_agent_alive "$old_backend" "$old_target")
  case "$old_state" in
    dead) return 0 ;;
    alive|unknown)
      echo "error: existing $old_backend endpoint for $ID is $old_state; refusing duplicate launch" >&2
      return 1
      ;;
  esac
}

# retire_previous_endpoint: retire the exact endpoint a relaunch replaces
# through the OLD recorded backend's own identity-checked close, before any new
# terminal exists. A task relaunched onto a different backend must not leave its
# previous terminal unmanaged on the old provider, so this runs wherever the
# relaunch resolved, not only when the replacement uses the same backend. An
# endpoint the old backend authoritatively no longer has, or one that now
# belongs to another task or base, is already retired and is left untouched.
retire_previous_endpoint() {  # <old-backend> <old-target>
  local backend=${1:-} target=${2:-}
  case "$backend" in
    herdr-core)
      fm_backend_source herdr-core || return 1
      fm_backend_herdr_core_retire_endpoint "$target" "sq-$ID"
      ;;
  esac
}

# Existing metadata is a relaunch only after the recorded endpoint is
# authoritatively gone or agent-free. Requeue an active execution sidecar before
# creating the replacement endpoint so claim starts a new attempt instead of
# mistaking a recovery launch for a duplicate. Ambiguous endpoint state is never
# enough to authorize a second agent.
prepare_relaunch_execution() {
  local meta="$STATE/$ID.meta" old_backend old_target endpoint_state previous
  RELAUNCH_EXISTING_META=
  RELAUNCH_PI_SESSION_ID=
  RELAUNCH_HARNESS=
  RELAUNCH_MODEL=
  RELAUNCH_WINDOW_REUSED=
  if [ ! -e "$meta" ] && [ ! -L "$meta" ]; then
    # A missing metadata record is the recovery signal used after a process
    # died between attempts. There is no recorded endpoint to probe, so reuse
    # the execution sidecar's recovery state and let normal spawn recreate it.
    previous=$("$SCRIPT_DIR/sq-exec-state.sh" get-recorded "$ID" 2>/dev/null || printf 'unclaimed\n')
    case "$previous" in
      claimed|running)
        "$SCRIPT_DIR/sq-exec-state.sh" retry "$ID" >/dev/null || {
          echo "error: could not requeue the abandoned execution for $ID" >&2
          return 1
        }
        ;;
      released)
        echo "error: task $ID is released; refusing relaunch" >&2
        return 1
        ;;
    esac
    return 0
  fi
  [ -f "$meta" ] && [ ! -L "$meta" ] || {
    echo "error: existing metadata for $ID is not a regular file; refusing relaunch" >&2
    return 1
  }
  RELAUNCH_EXISTING_META=1
  RELAUNCH_PI_SESSION_ID=$(fm_backend_meta_exact_value "$meta" pi_session_id 2>/dev/null) || RELAUNCH_PI_SESSION_ID=
  # The recorded value is only ever a pin this feature wrote: sq-<task-id>, lowercase
  # letters, digits and hyphens, ending in a letter or digit as pi's session-id grammar
  # requires. Anything else is refused whole, before any endpoint probe or retry.
  if [ -n "$RELAUNCH_PI_SESSION_ID" ] && ! pi_pin_id_valid "$RELAUNCH_PI_SESSION_ID"; then
    echo "error: recorded pi session id for $ID is not a pinned sq-<task-id> value; refusing relaunch" >&2
    return 1
  fi
  RELAUNCH_HARNESS=$(fm_backend_meta_exact_value "$meta" harness 2>/dev/null) || RELAUNCH_HARNESS=
  RELAUNCH_MODEL=$(fm_backend_meta_exact_value "$meta" model 2>/dev/null) || RELAUNCH_MODEL=
  old_backend=$(fm_backend_of_meta "$meta")
  old_target=$(fm_backend_target_of_meta "$meta")
  # A relaunch reads the OLD endpoint through the OLD backend but launches
  # through the CURRENTLY resolved one, so a task whose backend changed would
  # silently move to another provider with a new endpoint. Refuse unless that
  # backend was passed explicitly for this task.
  if [ "$old_backend" != "$BACKEND" ] && [ "$BACKEND_SET" -ne 1 ]; then
    echo "error: task $ID is recorded on backend=$old_backend but this spawn resolved backend=$BACKEND; pass --backend $old_backend (or --backend $BACKEND) explicitly to relaunch it" >&2
    return 1
  fi
  # Recorded daemon-boot evidence and worktree for a TUIOS relaunch (see the
  # TUIOS backend case). Empty for every other backend, and for a task spawned
  # before the boot marker existed: an empty boot id only rules out the
  # post-restart state=none shape, while the finished-and-agentless shape is
  # proven by the daemon's own report alone.
  RELAUNCH_TUIOS_BOOT_ID=
  RELAUNCH_WORKTREE=
  if [ "$old_backend" = tuios ]; then
    RELAUNCH_TUIOS_BOOT_ID=$(fm_backend_meta_exact_value "$meta" tuios_boot_id 2>/dev/null) || RELAUNCH_TUIOS_BOOT_ID=
    RELAUNCH_WORKTREE=$(fm_backend_meta_exact_value "$meta" worktree 2>/dev/null) || RELAUNCH_WORKTREE=
  fi
  [ -n "$old_target" ] || {
    echo "error: existing metadata for $ID has no endpoint; refusing relaunch" >&2
    return 1
  }
  endpoint_state=$(fm_backend_agent_state "$old_backend" "$old_target")
  case "$endpoint_state" in
    dead|missing) ;;
    alive)
      echo "error: existing $old_backend endpoint for $ID is alive; refusing duplicate launch" >&2
      return 1
      ;;
    *)
      # Orca relaunch is refused on purpose: the mission tab identity is not yet
      # verified for recommissioning, so relaunch needs its own design. Tracked
      # as a separate follow-up rather than bolted onto this spawn path.
      echo "error: existing $old_backend endpoint for $ID is $endpoint_state; refusing relaunch" >&2
      return 1
      ;;
  esac
  previous=$("$SCRIPT_DIR/sq-exec-state.sh" get-recorded "$ID" 2>/dev/null || printf 'unclaimed\n')
  case "$previous" in
    claimed|running)
      "$SCRIPT_DIR/sq-exec-state.sh" retry "$ID" >/dev/null || {
        echo "error: could not requeue the abandoned execution for $ID" >&2
        return 1
      }
      ;;
    released)
      echo "error: task $ID is released; refusing relaunch" >&2
      return 1
      ;;
  esac
  # Every refusal above leaves the recorded endpoint untouched. Only now, with
  # the endpoint accepted as replaced and the relaunch no longer refusable,
  # retire it through its own backend before the new arm creates anything. A
  # herdr-core endpoint that cannot be closed refuses the relaunch, because
  # creating a second terminal beside it would split the task or strand the old
  # one on the shared core.
  retire_previous_endpoint "$old_backend" "$old_target" || {
    echo "error: could not retire the previous $old_backend endpoint $old_target for $ID; refusing relaunch" >&2
    return 1
  }
}

# Harness resume contract (see the header): the argument that reopens a recorded
# conversation by its pinned id. pi and pi-signed share the Pi application and its session
# store; every other harness resumes through the backend's own verb or has no proven resume
# path here, so it relaunches fresh.
harness_resume_argument() {  # <harness>
  case "$1" in
    pi|pi-signed) printf '%s' '--session' ;;
    *) return 1 ;;
  esac
}

pi_pin_id_valid() {
  [[ "$1" =~ ^sq-[a-z0-9-]*[a-z0-9]$ ]]
}

# relaunch_resume_refusal: prints the one-line reason this relaunch must not resume the
# recorded conversation and returns 1; returns 0 only when every gate holds. The transcript
# path mirrors pi's store: the cwd without its leading slash, every /, \ and : replaced by -,
# wrapped in --.
pi_session_transcript() {
  local id=$1 key dir f found='' wt_real agent settings store=''
  wt_real=$(cd "$WT" 2>/dev/null && pwd -P) || wt_real=$WT
  key=${wt_real#/}
  key=${key//\//-}
  key=${key//\\/-}
  key=${key//:/-}
  # An unset HOME leaves pi's session store unlocatable: refuse (2) so no pin is made.
  if [ -n "${PI_CODING_AGENT_DIR:-}" ]; then agent=$PI_CODING_AGENT_DIR
  elif [ -n "${HOME:-}" ]; then agent=$HOME/.pi/agent
  else return 2
  fi
  if [ -n "${PI_CODING_AGENT_SESSION_DIR:-}" ]; then
    store=$PI_CODING_AGENT_SESSION_DIR
    case "$store" in /*) ;; *) store="$wt_real/$store" ;; esac
    set -- "$store" "$store/--$key--"
  else
    for settings in "$agent/settings.json" "$wt_real/.pi/settings.json"; do
      if [ -f "$settings" ] && grep -q '"sessionDir"' "$settings" 2>/dev/null; then return 2; fi
    done
    set -- "$agent/sessions/--$key--"
  fi
  for dir in "$@"; do
    for f in "$dir"/*_"$id".jsonl; do
      if [ -f "$f" ]; then found=$f; fi
    done
  done
  [ -n "$found" ] || return 1
  printf '%s\n' "$found"
}

relaunch_resume_refusal() {
  local max transcript='' size
  [ -n "${RELAUNCH_WINDOW_REUSED:-}" ] || { echo 'endpoint was not a recovered agentless window'; return 1; }
  harness_resume_argument "$HARNESS" >/dev/null || { echo 'harness has no resume contract'; return 1; }
  [ "$PI_TEMPLATE" = 1 ] || { echo 'raw launch command'; return 1; }
  [ -n "$RELAUNCH_PI_SESSION_ID" ] || { echo 'no recorded session id'; return 1; }
  [ "$RELAUNCH_HARNESS" = "$HARNESS" ] || { echo 'harness mismatch'; return 1; }
  [ "${RELAUNCH_MODEL:-default}" = "${MODEL:-default}" ] || { echo 'model mismatch'; return 1; }
  max=${SQUAD_RESUME_MAX_BYTES:-4194304}
  case "$max" in ''|*[!0-9]*) echo 'invalid SQUAD_RESUME_MAX_BYTES'; return 1 ;; esac
  transcript=$(pi_session_transcript "$RELAUNCH_PI_SESSION_ID") || transcript=
  if [ -z "$transcript" ] || [ ! -r "$transcript" ]; then echo 'missing or unreadable transcript'; return 1; fi
  size=$(wc -c < "$transcript" | tr -d '[:space:]')
  [ "$size" -le "$max" ] || { echo 'oversize transcript'; return 1; }
  return 0
}

prepare_relaunch_execution || exit 1

# Endpoint creation is the backend's own act, so this window is where a
# configured backend's refusal text is captured for the durable record.
spawn_backend_refusal_capture_begin
W="sq-$ID"
case "$BACKEND" in
  tmux)
    SES=$(fm_backend_tmux_container_ensure)
    T="$SES:$W"
    # #134 robustness (tmux): fm_backend_tmux_create_task captures a stable window
    # id and pins the window name (automatic-rename/allow-rename off) so a commander's
    # non-default tmux config cannot rename the window away from sq-<id> once
    # fob cd's into the worktree. WT_TARGET carries that stable id for the
    # rename-critical worktree-detection steps below; the persisted window= handle
    # stays $T (the name form), which is safe now that rename is disabled.
    WID=$(fm_backend_tmux_create_task "$SES" "$W" "$PROJ_ABS") || spawn_backend_create_failed $?
    WT_TARGET="$WID"
    ;;
  herdr)
    # fm_backend_herdr_workspace_label resolves the target workspace from
    # SQUAD_BASE. For every KIND except XO, this process's own SQUAD_BASE is
    # already the right base (the primary spawning its own operator/recon, or
    # an XO spawning ITS OWN operator/recon from its own process's
    # SQUAD_BASE - the latter needs no glue at all). A --xo spawn is the
    # one case that does: it is the PRIMARY's own sq-spawn.sh process
    # launching a DIFFERENT base (PROJ_ABS, already validated above as the
    # XO's base), so SQUAD_BASE here still names the primary. Shadow it
    # to PROJ_ABS for just these two calls (bash restores it automatically
    # after each prefixed simple-command call) so the XO's tab lands
    # in the XO's own workspace, not the primary's "Squad" one.
    #
    # Placement, separately from labeling: an operator/recon belongs in the
    # EXACT herdr workspace this launching process is itself running in, which
    # only its own herdr pane identity can name (a same-labeled sibling
    # workspace must never be adopted). A --xo launch is the exception -
    # it stands up a DIFFERENT base's own workspace by design - so it asks for
    # the per-base container instead of inheriting this launcher's.
    HERDR_LABEL_HOME=$SQUAD_BASE
    HERDR_LAUNCHER_RELATIONSHIP=launcher-home
    if [ "$KIND" = xo ]; then
      HERDR_LABEL_HOME=$PROJ_ABS
      HERDR_LAUNCHER_RELATIONSHIP=other-home
    fi
    HERDR_PRESENTATION_JOURNAL=$(fm_backend_herdr_projection_journal_path "$STATE" "$ID")
    HERDR_PROJECTED=0
    if [ "$KIND" != xo ] && fm_backend_herdr_presentation_enabled "$CONFIG" "$STATE"; then
      HERDR_SES=$(fm_backend_herdr_session)
      HERDR_PARENT_LABEL=$(SQUAD_BASE="$HERDR_LABEL_HOME" fm_backend_herdr_workspace_label)
      if [ -e "$HERDR_PRESENTATION_JOURNAL" ] || [ -L "$HERDR_PRESENTATION_JOURNAL" ]; then
        fm_backend_herdr_server_ensure "$HERDR_SES" || {
          rc=$?
          echo "error: herdr presentation recovery could not ensure its exact named session" >&2
          spawn_backend_refusal_class backend
          spawn_backend_adapter_failed "$rc"
        }
        spawn_herdr_presentation_order_lock_acquire "$HERDR_SES" || {
          echo "error: herdr presentation recovery could not acquire its session lock; refusing a concurrent resume" >&2
          spawn_backend_refusal_class task
          exit 1
        }
        if [ -e "$STATE/$ID.meta" ] || [ -L "$STATE/$ID.meta" ]; then
          herdr_projection_existing_meta_allows_flat "$STATE/$ID.meta" || { spawn_backend_refusal_class task; exit 1; }
        fi
        fm_backend_herdr_projection_recovery_allows_flat \
          "$HERDR_SES" "$HERDR_PRESENTATION_JOURNAL" "$ID" || { spawn_backend_refusal_class task; exit 1; }
        if [ "${HERDR_RECOVERY_BACKEND:-}" = herdr ]; then
          set +e
          SQUAD_BASE="$HERDR_LABEL_HOME" fm_backend_herdr_projection_reclaim_task \
            "$HERDR_SES" "$HERDR_PRESENTATION_JOURNAL" "$ID" "$HERDR_LABEL_HOME" \
            "$HERDR_RECOVERY_WORKSPACE_ID" "$HERDR_RECOVERY_TAB_ID" "$HERDR_RECOVERY_PANE_ID" \
            "$HERDR_PARENT_LABEL" "$W" "$PROJ_ABS"
          HERDR_RECLAIM_STATUS=$?
          set -e
          case "$HERDR_RECLAIM_STATUS" in
            0)
              HERDR_PROJECTED=1
              HERDR_WORKSPACE_ID=$HERDR_RECOVERY_WORKSPACE_ID
              HERDR_SEEDED_DEFAULT_TAB_ID=""
              HERDR_TAB_ID=$SQUAD_BACKEND_HERDR_PROJECTION_TAB_ID
              HERDR_PANE_ID=$SQUAD_BACKEND_HERDR_PROJECTION_PANE_ID
              HERDR_PROJECTION_ABORT_CLEANUP=1
              HERDR_PROJECTION_ABORT_SESSION=$HERDR_SES
              HERDR_PROJECTION_ABORT_TASK_PANE=$HERDR_PANE_ID
              HERDR_PROJECTION_ABORT_SEEDED_PANE=""
              ;;
            2)
              spawn_herdr_presentation_order_lock_release
              ;;
            *) spawn_backend_refusal_class task; exit 1 ;;
          esac
        else
          spawn_herdr_presentation_order_lock_release
        fi
      elif [ ! -e "$STATE/$ID.meta" ] && [ ! -L "$STATE/$ID.meta" ]; then
        # Session lock path resolution and exact parent binding both need a
        # live named-session socket before journal publication.
        if ! fm_backend_herdr_server_ensure "$HERDR_SES"; then
          echo "warning: herdr presentation could not ensure its session server; using the ordinary flat layout without projection" >&2
        elif [ "${SQUAD_BACKEND_HERDR_PRESENTATION_PREFERENCE:-default}" = default ] \
          && ! fm_backend_herdr_presentation_default_supported "$STATE" "$HERDR_SES"; then
          :
        elif spawn_herdr_presentation_order_lock_acquire "$HERDR_SES"; then
          # The projected child is placed and bound UNDER this launcher's exact
          # parent workspace. Its own herdr pane identity names that workspace
          # directly; the label lookup is only the fallback for a launcher with
          # no herdr ancestry at all. A claimed-but-broken identity refuses here
          # rather than projecting under a guessed parent.
          set +e
          fm_backend_herdr_launcher_identity "$HERDR_SES"
          HERDR_LAUNCHER_STATUS=$?
          set -e
          case "$HERDR_LAUNCHER_STATUS" in
            0) HERDR_PARENT_WORKSPACE_ID=$SQUAD_BACKEND_HERDR_LAUNCHER_WORKSPACE_ID ;;
            2) HERDR_PARENT_WORKSPACE_ID=$(fm_backend_herdr_projection_parent_workspace_exact \
                 "$HERDR_SES" "$HERDR_PARENT_LABEL" 2>/dev/null || true) ;;
            *) spawn_herdr_presentation_order_lock_release; spawn_backend_refusal_class task; exit 1 ;;
          esac
          if [ -z "$HERDR_PARENT_WORKSPACE_ID" ]; then
            echo "warning: herdr presentation parent is absent or ambiguous; using the ordinary flat layout without projection" >&2
            spawn_herdr_presentation_order_lock_release
          else
            HERDR_PROJECTION_ID=$(fm_backend_herdr_projection_journal_create "$STATE" "$ID") || { spawn_backend_refusal_class task; exit 1; }
            HERDR_PROJECTION_LABEL=$(fm_backend_herdr_projection_workspace_label "$ID" "$HERDR_PROJECTION_ID")
            if ! SQUAD_BASE="$HERDR_LABEL_HOME" fm_backend_herdr_projection_create_task \
              "$PROJ_ABS" "$HERDR_PROJECTION_LABEL" "$W"; then
              if [ "${SQUAD_BACKEND_HERDR_PROJECTION_CLEANUP_SAFE:-0}" = 1 ]; then
                HERDR_PROJECTION_ABORT_CLEANUP=1
                HERDR_PROJECTION_ABORT_SESSION=$SQUAD_BACKEND_HERDR_PROJECTION_SESSION
                HERDR_PROJECTION_ABORT_TASK_PANE=$SQUAD_BACKEND_HERDR_PROJECTION_PANE_ID
                HERDR_PROJECTION_ABORT_SEEDED_PANE=$SQUAD_BACKEND_HERDR_PROJECTION_SEEDED_PANE_ID
              fi
              spawn_backend_refusal_class task
              exit 1
            fi
            HERDR_PROJECTED=1
            HERDR_SES=$SQUAD_BACKEND_HERDR_PROJECTION_SESSION
            HERDR_WORKSPACE_ID=$SQUAD_BACKEND_HERDR_PROJECTION_WORKSPACE_ID
            HERDR_SEEDED_DEFAULT_TAB_ID=$SQUAD_BACKEND_HERDR_PROJECTION_SEEDED_TAB_ID
            HERDR_TAB_ID=$SQUAD_BACKEND_HERDR_PROJECTION_TAB_ID
            HERDR_PANE_ID=$SQUAD_BACKEND_HERDR_PROJECTION_PANE_ID
            HERDR_PROJECTION_ABORT_CLEANUP=1
            HERDR_PROJECTION_ABORT_SESSION=$HERDR_SES
            HERDR_PROJECTION_ABORT_TASK_PANE=$HERDR_PANE_ID
            HERDR_PROJECTION_ABORT_SEEDED_PANE=$SQUAD_BACKEND_HERDR_PROJECTION_SEEDED_PANE_ID
            fm_backend_herdr_projection_order_best_effort \
              "$HERDR_SES" "$HERDR_WORKSPACE_ID" "$HERDR_PARENT_LABEL" "$HERDR_PARENT_WORKSPACE_ID"
            HERDR_HOME_ID=$(fm_backend_herdr_projection_home_identity "$HERDR_LABEL_HOME" 2>/dev/null || true)
            if [ -n "$HERDR_HOME_ID" ] \
               && fm_backend_herdr_projection_live_binding_matches \
                 "$HERDR_SES" "$HERDR_PROJECTION_ID" "$HERDR_WORKSPACE_ID" \
                 "$HERDR_TAB_ID" "$HERDR_PANE_ID" "$HERDR_PARENT_WORKSPACE_ID" \
                 "$HERDR_PARENT_LABEL" "$HERDR_PROJECTION_LABEL" "$W" \
               && fm_backend_herdr_projection_journal_bind \
                 "$HERDR_PRESENTATION_JOURNAL" "$ID" "$HERDR_HOME_ID" "$HERDR_SES" \
                 "$HERDR_WORKSPACE_ID" "$HERDR_TAB_ID" "$HERDR_PANE_ID" \
                 "$HERDR_PARENT_WORKSPACE_ID" "$HERDR_PARENT_LABEL" "$HERDR_PROJECTION_LABEL" "$W"; then
              :
            else
              echo "warning: herdr presentation could not publish an exact restart binding; this task will use flat fallback after a restart" >&2
            fi
          fi
        else
          echo "warning: herdr presentation focus lock unavailable; using the ordinary flat layout without projection" >&2
        fi
      fi
    fi
    if [ "$HERDR_PROJECTED" -ne 1 ]; then
      HERDR_CONTAINER_RAW=$(SQUAD_BASE="$HERDR_LABEL_HOME" fm_backend_herdr_container_ensure "$PROJ_ABS" "$HERDR_LAUNCHER_RELATIONSHIP") || spawn_backend_adapter_failed $?
      # fm_backend_herdr_container_ensure echoes "<session>:<workspace_id>\t<seeded_default_tab_id>"
      # (the second field empty when this call ADOPTED a pre-existing workspace
      # rather than creating a fresh one). Split on the guaranteed single tab
      # character; the seeded tab id is threaded through to create_task
      # untouched, which is the only function permitted to prune it (never
      # re-derived from labels - see docs/herdr-backend.md "Default-tab prune").
      CONTAINER=${HERDR_CONTAINER_RAW%%$'\t'*}
      HERDR_SEEDED_DEFAULT_TAB_ID=${HERDR_CONTAINER_RAW#*$'\t'}
      HERDR_SES=${CONTAINER%%:*}
      HERDR_WORKSPACE_ID=${CONTAINER#*:}
      HERDR_TASK_IDS=$(SQUAD_BASE="$HERDR_LABEL_HOME" fm_backend_herdr_create_task "$CONTAINER" "$W" "$PROJ_ABS" "$HERDR_SEEDED_DEFAULT_TAB_ID") || spawn_backend_create_failed $?
      read -r HERDR_TAB_ID HERDR_PANE_ID <<EOF
$HERDR_TASK_IDS
EOF
    fi
    if [ -z "$HERDR_TAB_ID" ] || [ -z "$HERDR_PANE_ID" ]; then
      echo "error: herdr did not return a tab/pane id for $W" >&2
      exit 1
    fi
    T="$HERDR_SES:$HERDR_PANE_ID"
    ;;
  zellij)
    ZELLIJ_SES=$(fm_backend_zellij_container_ensure) || spawn_backend_adapter_failed $?
    ZELLIJ_TASK_IDS=$(fm_backend_zellij_create_task "$ZELLIJ_SES" "$W" "$PROJ_ABS") || spawn_backend_create_failed $?
    read -r ZELLIJ_TAB_ID ZELLIJ_PANE_ID <<EOF
$ZELLIJ_TASK_IDS
EOF
    if [ -z "$ZELLIJ_TAB_ID" ] || [ -z "$ZELLIJ_PANE_ID" ]; then
      echo "error: zellij did not return a tab/pane id for $W" >&2
      exit 1
    fi
    T="$ZELLIJ_SES:$ZELLIJ_PANE_ID"
    ;;
  tuios)
    TUIOS_SES=$(fm_backend_tuios_container_ensure "$PROJ_ABS") || spawn_backend_adapter_failed $?
    TUIOS_BOOT_ID=$(fm_backend_tuios_boot_id "$TUIOS_SES" 2>/dev/null) || TUIOS_BOOT_ID=
    TUIOS_WINDOW_ID=
    TUIOS_WORKSPACE_ID=
    # Relaunch of an agentless recorded window: a daemon restart restores every
    # session with its names and window ids but a fresh shell in every pane, and
    # a finished agent can exit leaving its window behind. Reuse the recorded
    # window only on a relaunch of existing metadata and the adapter's own
    # recovery-grade evidence - a finished, foreground-less report needs no
    # boot id, while a restored pane needs a changed boot id plus a confirmed
    # agentless pane - and otherwise keep the normal duplicate-label refusal.
    if [ -n "${RELAUNCH_EXISTING_META:-}" ]; then
      TUIOS_WINDOW_ID=$(fm_backend_tuios_reuse_restored_task "$TUIOS_SES" "$W" "${RELAUNCH_TUIOS_BOOT_ID:-}") || TUIOS_WINDOW_ID=
    fi
    if [ -n "$TUIOS_WINDOW_ID" ]; then
      echo "tuios: reusing the recorded agentless task window $TUIOS_SES:$TUIOS_WINDOW_ID" >&2
      RELAUNCH_WINDOW_REUSED=1
      TUIOS_WORKSPACE_ID=$(fm_backend_tuios_workspace_for_window "$TUIOS_SES" "$TUIOS_WINDOW_ID") || {
        rc=$?
        echo 'error: TUIOS task workspace provenance could not be read' >&2
        spawn_backend_refusal_class backend
        spawn_backend_adapter_failed "$rc"
      }
    else
      TUIOS_TASK_IDS=$(fm_backend_tuios_create_task "$TUIOS_SES" "$W" "$PROJ_ABS") || spawn_backend_create_failed $?
      TUIOS_ABORT_CLEANUP=1
      read -r TUIOS_WINDOW_ID TUIOS_WORKSPACE_ID <<EOF || true
$TUIOS_TASK_IDS
EOF
      if [ -z "$TUIOS_WINDOW_ID" ] || [ -z "$TUIOS_WORKSPACE_ID" ]; then
        echo "error: TUIOS did not return a window/workspace id for $W" >&2
        exit 1
      fi
    fi
    T="$TUIOS_SES:$TUIOS_WINDOW_ID"
    ;;
  herdr-core)
    # The session is validated and its protocol guarded BEFORE a terminal exists:
    # a narrower or older core, an unreachable one, or a different session must
    # refuse here, with no task endpoint created and no core started.
    HERDR_CORE_SESSION=$(fm_backend_herdr_core_container_ensure "$PROJ_ABS") || spawn_backend_adapter_failed $?
    HERDR_CORE_CORE_ID=$(fm_backend_herdr_core_core_id "$HERDR_CORE_SESSION") || {
      rc=$?
      echo 'error: herdr-core core identity is unreadable; refusing to create a task endpoint' >&2
      spawn_backend_adapter_failed "$rc"
    }
    HERDR_CORE_ADDRESS=$(fm_backend_herdr_core_create_task "$HERDR_CORE_SESSION" "$W" "$PROJ_ABS") || spawn_backend_adapter_failed $?
    HERDR_CORE_ABORT_CLEANUP=1
    if ! fm_backend_opaque_address_valid "$HERDR_CORE_ADDRESS"; then
      echo "error: herdr-core did not return a usable opaque address for $W" >&2
      exit 1
    fi
    T="$HERDR_CORE_SESSION:$HERDR_CORE_ADDRESS"
    ;;
  cmux)
    fm_backend_cmux_container_ensure || spawn_backend_adapter_failed $?
    CMUX_TASK_IDS=$(fm_backend_cmux_create_task "$W" "$PROJ_ABS") || spawn_backend_adapter_failed $?
    read -r CMUX_WORKSPACE_ID CMUX_SURFACE_ID <<EOF
$CMUX_TASK_IDS
EOF
    if [ -z "$CMUX_WORKSPACE_ID" ] || [ -z "$CMUX_SURFACE_ID" ]; then
      echo "error: cmux did not return a workspace/surface id for $W" >&2
      exit 1
    fi
    T="$CMUX_WORKSPACE_ID:$CMUX_SURFACE_ID"
    ;;
  orca)
    spawn_backend_refusal_class task
    set +e
    ORCA_WT_RAW=$(fm_backend_orca_worktree_create "$PROJ_ABS" "$W")
    ORCA_WT_STATUS=$?
    set -e
    if [ "$ORCA_WT_STATUS" -ne 0 ]; then
      if [ "$ORCA_WT_STATUS" -eq 2 ] && [ -n "$ORCA_WT_RAW" ]; then
        if parse_orca_worktree_result "$ORCA_WT_RAW" && [ -n "$ORCA_WORKTREE_ID" ]; then
          ORCA_ABORT_CLEANUP=1
        fi
      fi
      exit 1
    fi
    parse_orca_worktree_result "$ORCA_WT_RAW" || true
    ORCA_ABORT_CLEANUP=1
    if [ -z "$ORCA_WORKTREE_ID" ] || [ -z "$WT" ]; then
      echo "error: orca did not return a worktree id/path for $W" >&2
      exit 1
    fi
    validate_spawn_worktree "orca worktree create" "$W"
    # Worktree creation must not substitute its own terminal for the shared host
    # tab. Close only the exact returned endpoint before creating the mission tab.
    if [ -n "$ORCA_TERMINAL" ]; then
      fm_backend_orca_close "$ORCA_TERMINAL" || spawn_backend_adapter_failed $?
      ORCA_TERMINAL=
    fi
    spawn_backend_refusal_class backend
    ORCA_TERMINAL=$(fm_backend_orca_terminal_create "$ORCA_HOST_WORKSPACE_ID" "$W") || spawn_backend_adapter_failed $?
    ORCA_MISSION_TAB=$ORCA_TERMINAL
    T="$ORCA_TERMINAL"
    ;;
esac
spawn_backend_refusal_capture_end
if [ "$KIND" = xo ]; then
  SQUAD_INHERITABLE_CONFIG=trace-context \
    propagate_inheritable_config "$CONFIG" "$PROJ_ABS/config" \
    || echo "warning: XO $ID trace-context inheritance failed for $PROJ_ABS" >&2
fi
# #134 robustness: only tmux needs a worktree-detection target distinct from $T -
# its rename-safe stable window id, set as WT_TARGET=$WID in the tmux branch above.
# Every other backend addresses its pane/surface by the id already in $T, so default
# WT_TARGET to $T for them (and for any future backend) - the shared fob-get +
# worktree-detection steps below must never reference an unbound WT_TARGET under set -u.
: "${WT_TARGET:=$T}"
spawn_send_text_line() {  # <target> <text>
  case "$BACKEND" in
    tmux) fm_backend_tmux_send_text_line "$1" "$2" ;;
    herdr) fm_backend_herdr_send_text_line "$1" "$2" ;;
    zellij) fm_backend_zellij_send_text_line "$1" "$2" "$W" ;;
    orca) fm_backend_orca_send_text_line "$1" "$2" ;;
    cmux) fm_backend_cmux_send_text_line "$1" "$2" "$W" ;;
    tuios) fm_backend_tuios_send_text_line "$1" "$2" "$W" ;;
    herdr-core) fm_backend_herdr_core_send_text_line "$1" "$2" "$W" ;;
  esac
}
spawn_current_path() {  # <target>
  case "$BACKEND" in
    tmux) fm_backend_tmux_current_path "$1" ;;
    herdr) fm_backend_herdr_current_path "$1" ;;
    zellij) fm_backend_zellij_current_path "$1" "$W" ;;
    cmux) fm_backend_cmux_current_path "$1" "$W" ;;
    tuios) fm_backend_tuios_current_path "$1" ;;
    herdr-core) fm_backend_herdr_core_current_path "$1" ;;
  esac
}
spawn_send_literal() {  # <target> <text>
  case "$BACKEND" in
    tmux) fm_backend_tmux_send_literal "$1" "$2" ;;
    herdr) fm_backend_herdr_send_literal "$1" "$2" ;;
    zellij) fm_backend_zellij_send_literal "$1" "$2" "$W" ;;
    orca) fm_backend_orca_send_literal "$1" "$2" ;;
    cmux) fm_backend_cmux_send_literal "$1" "$2" "$W" ;;
    tuios) fm_backend_tuios_send_literal "$1" "$2" "$W" ;;
    herdr-core)
      # herdr-core has no type-without-submit primitive: its `send` pastes and
      # submits in one call. The launch path therefore submits the command
      # directly (see the launch section) instead of sending literals plus a
      # separate Enter, and nothing silently drops a literal send here.
      echo 'error: backend=herdr-core has no literal type-without-submit primitive' >&2
      return 1
      ;;
  esac
}
spawn_send_key() {  # <target> <key>
  case "$BACKEND" in
    tmux) fm_backend_tmux_send_key "$1" "$2" ;;
    herdr) fm_backend_herdr_send_key "$1" "$2" ;;
    zellij) fm_backend_zellij_send_key "$1" "$2" "$W" ;;
    orca) fm_backend_orca_send_key "$1" "$2" ;;
    cmux) fm_backend_cmux_send_key "$1" "$2" "$W" ;;
    tuios) fm_backend_tuios_send_key "$1" "$2" "$W" ;;
    herdr-core) fm_backend_herdr_core_send_key "$1" "$2" "$W" ;;
  esac
}

kimi_capture() {
  fm_backend_capture "$BACKEND" "$T" 120 "$W" 2>/dev/null || true
}

kimi_capture_has_empty_composer() {  # <plain-pane-capture>
  printf '%s\n' "$1" \
    | grep -Eq '^[[:space:]]*(│|┃|\|)[[:space:]]*>[[:space:]]*(│|┃|\|)[[:space:]]*$'
}

kimi_wait_for_ready() {
  local pane i=0 max=${SQUAD_KIMI_READY_POLLS:-60} interval=${SQUAD_KIMI_POLL_INTERVAL:-0.5}
  while [ "$i" -lt "$max" ]; do
    pane=$(kimi_capture)
    if printf '%s\n' "$pane" | grep -Fq 'Welcome to Kimi Code!' \
       || kimi_capture_has_empty_composer "$pane"; then
      return 0
    fi
    i=$((i + 1))
    [ "$i" -ge "$max" ] || sleep "$interval"
  done
  return 1
}

kimi_delivery_is_confirmed() {  # <plain-pane-capture>
  local pane=$1
  kimi_capture_has_empty_composer "$pane" || return 1
  if { printf '%s\n' "$pane" | grep -Fq '✨' \
       && printf '%s\n' "$pane" | grep -Fq 'Read the brief at'; } \
     || printf '%s\n' "$pane" \
       | grep -qiE 'context:[[:space:]]*(0\.[0-9]*[1-9][0-9]*|[1-9][0-9]*([.][0-9]+)?)[[:space:]]*%'; then
    return 0
  fi
  return 1
}

kimi_wait_for_delivery() {
  local pane i=0 max=${SQUAD_KIMI_DELIVERY_POLLS:-40} interval=${SQUAD_KIMI_POLL_INTERVAL:-0.5}
  while [ "$i" -lt "$max" ]; do
    pane=$(kimi_capture)
    kimi_delivery_is_confirmed "$pane" && return 0
    i=$((i + 1))
    [ "$i" -ge "$max" ] || sleep "$interval"
  done
  return 1
}

kimi_spawn_fail() {  # <detail>
  status_line_append "$STATE/$ID.status" "failed: $1"
  echo "error: $1; inspect window $T" >&2
}

# Worktree acquisition. Every session-provider backend except Orca acquires its
# own fob worktree through this one dispatcher, mirroring spawn_send_text_line
# above. tmux/herdr/zellij/cmux keep the historical `fob get` + cwd-poll
# sequence byte for byte; TUIOS cannot use it, see
# spawn_acquire_worktree_tuios.
spawn_acquire_worktree_fob() {  # (uses WT_TARGET)
  spawn_send_text_line "$WT_TARGET" 'fob get'

# Wait for the fob subshell: the pane's cwd moves from the project to the worktree.
# Target the stable window id, not the name: if the name is ever lost (e.g. an
# automatic-rename slips through), display-message -t <bad-name> falls back to the
# active client's window, which would misread Squad's OWN pane path as the
# worktree and tangle a hook into the primary checkout. The window id never lies.
# Compare against PROJ_ABS_REAL (physical), not PROJ_ABS: a symlinked project
# prefix would otherwise make the pane's OS-level cwd read differ from
# PROJ_ABS on the very first poll, before the pane has actually moved.
#
# A single read that already differs from PROJ_ABS_REAL is not proof the pane
# settled there: on some tmux/WSL setups a brand-new window's pane_current_path
# transiently reports an unrelated stale path (seen live as another real git
# checkout entirely) before the shell catches up with fob get's cd. That
# stale path still passes the PROJ_ABS_REAL comparison and validate_spawn_worktree
# below (it resolves to a real, distinct worktree top-level too), so accepting it
# on one read alone silently records the wrong worktree= in state/<id>.meta. Require
# two consecutive reads to agree on the same non-project path before accepting it;
# a mismatch just becomes the new candidate rather than resetting the wait, so a
# pane that is already settled by the first real read only costs the one existing
# inter-poll sleep as confirmation, not a whole extra cycle on top.
candidate=""
for _ in $(seq 1 60); do
  p=$(spawn_current_path "$WT_TARGET" || true)
  if [ -n "$p" ]; then
    p_real=$(real_path_or_raw "$p")
    if [ "$p_real" != "$PROJ_ABS_REAL" ]; then
      if [ -n "$candidate" ] && [ "$p_real" = "$candidate" ]; then
        WT="$p"
        break
      fi
      candidate="$p_real"
    else
      candidate=""
    fi
  else
    candidate=""
  fi
  sleep 1
done
if [ -z "$WT" ]; then
  echo "error: fob get did not enter a worktree within 60s; inspect window $T" >&2
  exit 1
fi

validate_spawn_worktree "fob get" "$T"
}

# A durable lease is not released when a window closes, so a failed TUIOS
# verification must return it rather than leaking it out of the pool.
tuios_release_lease() {  # <lease-path>
  local lease=$1
  SPAWN_TUIOS_LEASE=
  ( cd "$PROJ_ABS" && fob return --force "$lease" ) >/dev/null 2>&1 \
    || echo "warning: could not return the leased worktree $lease; return it manually" >&2
}

# TUIOS reports only its own top-level shell's cwd, so the nested subshell
# `fob get` opens is invisible to the worktree poll (docs/tuios-backend.md
# "Worktree acquisition"). Acquire the lease out of band with the
# non-interactive `fob get --lease` and `cd` the window's own shell into it, so
# the recorded worktree is verified against the lease path itself. A relaunch
# whose recorded worktree still exists resumes into that exact worktree: its
# durable lease is still held, so the pool cannot have handed it to another
# task, and re-leasing would split the task across two copies.
spawn_acquire_worktree_tuios() {  # <target>
  local target=$1 lease p lease_acquired=0
  if [ -n "${RELAUNCH_WORKTREE:-}" ] && [ -d "$RELAUNCH_WORKTREE" ]; then
    lease=$RELAUNCH_WORKTREE
  else
    lease=$( cd "$PROJ_ABS" && fob get --lease --lease-holder "$ID" ) || {
      echo "error: fob get --lease could not acquire a worktree for $ID" >&2
      exit 1
    }
    lease_acquired=1
    # Track the freshly acquired lease so any failure between here and a
    # verified worktree is returned by the EXIT trap instead of leaking out of
    # the pool.
    SPAWN_TUIOS_LEASE=$lease
  fi
  case "$lease" in
    /*) : ;;
    *) echo "error: TUIOS worktree path '$lease' is not absolute; refusing to launch" >&2; exit 1 ;;
  esac
  spawn_send_text_line "$target" "cd -- $(shell_quote "$lease")"
  for _ in $(seq 1 60); do
    p=$(spawn_current_path "$target" || true)
    if [ -n "$p" ] && [ "$(real_path_or_raw "$p")" = "$(real_path_or_raw "$lease")" ]; then
      WT=$lease
      break
    fi
    sleep 1
  done
  if [ -z "$WT" ]; then
    echo "error: TUIOS window did not enter the worktree $lease within 60s; window $T" >&2
    [ "$lease_acquired" = 0 ] || tuios_release_lease "$lease"
    exit 1
  fi
  if ! ( validate_spawn_worktree "fob get --lease" "$T" ); then
    [ "$lease_acquired" = 0 ] || tuios_release_lease "$lease"
    exit 1
  fi
}

spawn_acquire_worktree() {  # <target>
  case "$BACKEND" in
    tuios) spawn_acquire_worktree_tuios "$1" ;;
    *) spawn_acquire_worktree_fob "$1" ;;
  esac
}

if [ "$KIND" != xo ] && [ "$BACKEND" != orca ]; then
  spawn_acquire_worktree "$WT_TARGET"
fi

# Workspace preparation hook runs only for a newly-created task workspace.
# XO bases are persistent and therefore do not receive after_create on relaunch.
if [ "$KIND" != xo ]; then
  run_workspace_hook after_create || {
    echo "error: after_create hook failed; workspace preserved" >&2
    exit 1
  }
fi

# Per-task temp root: /tmp/sq-<id>/ with Go's build temp nested at gotmp/. Go won't
# create GOTMPDIR, so mkdir before it is used; sq-teardown removes the whole root.
# Nested (not a bare /tmp/sq-<id>/gotmp) so other per-task temp can live alongside
# later, and teardown cleans one deterministic path. GOTMPDIR (not TMPDIR) is the
# targeted knob: TMPDIR is too broad (affects every program's temp, not just Go's).
TASK_TMP="/tmp/sq-$ID"
# Only the Orca branch executes a generated launch script from this predictable
# path, so only Orca requires a private, user-owned task temp root. Every other
# backend deliberately keeps its previous temp-root handling unchanged.
if [ "$BACKEND" = orca ]; then
  if ! mkdir -p "$TASK_TMP" \
     || [ -L "$TASK_TMP" ] || [ ! -d "$TASK_TMP" ] || [ ! -O "$TASK_TMP" ] \
     || ! chmod 700 "$TASK_TMP" 2>/dev/null; then
    echo "error: task temp path $TASK_TMP is not a private directory owned by the current user; refusing to use it" >&2
    exit 1
  fi
  if ! mkdir -p "$TASK_TMP/gotmp"; then
    echo "error: could not create the task temp directory $TASK_TMP/gotmp" >&2
    exit 1
  fi
else
  mkdir -p "$TASK_TMP/gotmp"
fi

# Per-harness turn-end hook where enabled: a file that touches
# state/<id>.turn-ended when the agent finishes a turn. Worktree-resident hooks
# and token pointers stay out of git's view so they never block teardown's dirty
# check or leak into a commit.
mkdir -p "$STATE"
STATE_REAL=$(cd "$STATE" && pwd -P)
TURNEND="$STATE_REAL/$ID.turn-ended"
exclude_path() {
  local rel=$1 EXCL
  EXCL=$(git -C "$WT" rev-parse --git-path info/exclude 2>/dev/null || true)
  [ -n "$EXCL" ] || return 0
  mkdir -p "$(dirname "$EXCL")"
  grep -qxF "$rel" "$EXCL" 2>/dev/null || echo "$rel" >> "$EXCL"
}
if [ "$KIND" != xo ]; then
  # Arm the semantic busy-state contract (bin/sq-busy-lib.sh) for every
  # adapter with a verified semantic source. The launch brief sent below IS a
  # submitted turn, so the seed record is busy/sq-spawn. The minted gen is
  # embedded into each adapter's wiring so an event from a superseded
  # incarnation is rejected as stale. Grok stays on its isolated rendered-tail
  # fallback and standalone Kimi stays unknown until fm_busy_kimi_verified
  # opens, so neither is armed here.
  BUSY_GEN=
  case "$HARNESS" in
    codex*)
      if fm_busy_codex_semantic_source; then
        echo "error: codex semantic busy-state wiring is not implemented; extend the probe only together with verified wiring" >&2
        exit 1
      fi
      ;;
  esac
  case "$HARNESS" in
    claude*|opencode*|pi|pi-signed)
      BUSY_GEN=$("$SQUAD_ROOT/bin/sq-busy-event.sh" arm "$STATE_REAL" "$ID") || {
        echo "error: failed to arm the busy-state contract for $ID" >&2
        exit 1
      }
      ;;
    kimi*)
      # Standalone Kimi stays unknown until fm_busy_kimi_verified opens on a
      # live-verified installed version (bin/sq-busy-lib.sh owns the gate and
      # the required evidence). Arming without wiring would seed a busy record
      # nothing can ever clear, so the arm waits for the wiring.
      if fm_busy_kimi_verified; then
        echo "error: kimi semantic busy-state wiring is not implemented; open the gate only together with verified wiring" >&2
        exit 1
      fi
      ;;
  esac
  case "$HARNESS" in
    claude*)
      # Semantic busy-state hooks (bin/sq-busy-lib.sh): UserPromptSubmit opens
      # a turn; Stop (normal completion), StopFailure (API-error turn end),
      # and SessionEnd (process shutdown) all close it, so an abnormal end can
      # never leave a stale busy record. Claude fires no hook for a manual
      # interrupt, so the Squad-controlled interruption procedure
      # (harness-adapters) records idle/sq-interrupt itself. Stop keeps the
      # turn-ended NOTIFICATION touch for the sentry. Every hook command
      # tolerates a refused event (|| true) so a stale-gen writer can never
      # break Claude's own lifecycle.
      mkdir -p "$WT/.claude"
      busy_cmd_prefix="$(shell_quote "$SQUAD_ROOT/bin/sq-busy-event.sh") apply $(shell_quote "$STATE_REAL") $(shell_quote "$ID")"
      busy_suffix="--gen $(shell_quote "$BUSY_GEN") --source claude-hook"
      j_submit=$(json_escape "$busy_cmd_prefix busy $busy_suffix --event user-prompt-submit 2>/dev/null || true")
      j_stop=$(json_escape "touch $(shell_quote "$TURNEND"); $busy_cmd_prefix idle $busy_suffix --event stop 2>/dev/null || true")
      j_stopfail=$(json_escape "$busy_cmd_prefix idle $busy_suffix --event stop-failure 2>/dev/null || true")
      j_sessionend=$(json_escape "$busy_cmd_prefix idle $busy_suffix --event session-end 2>/dev/null || true")
      cat > "$WT/.claude/settings.local.json" <<EOF
{"hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"$j_submit"}]}],"Stop":[{"hooks":[{"type":"command","command":"$j_stop"}]}],"StopFailure":[{"hooks":[{"type":"command","command":"$j_stopfail"}]}],"SessionEnd":[{"hooks":[{"type":"command","command":"$j_sessionend"}]}]}}
EOF
      exclude_path '.claude/settings.local.json'
      ;;
    opencode*)
      mkdir -p "$WT/.opencode/plugins"
      cat > "$WT/.opencode/plugins/sq-busy-state.js" <<EOF
// Squad semantic busy-state events + turn-end notification; written by
// sq-spawn under the contract owned by bin/sq-busy-lib.sh.
// Semantic state comes from OpenCode's session.status events: busy and retry
// are active, idle is inactive. Scoping latches the first session that
// reports activity (the worker's main session - a subagent child session can
// only start while the main session is already busy) and ignores other
// sessions' status until the latched session settles, so a child's idle can
// never clear the worker's busy state. The session.idle touch stays the
// sentry's wake NOTIFICATION, never current-state truth.
import { execFile } from "node:child_process";
const busyEvent = (state, event) =>
  new Promise((resolve) => {
    execFile("$SQUAD_ROOT/bin/sq-busy-event.sh", [
      "apply", "$STATE_REAL", "$ID", state,
      "--gen", "$BUSY_GEN", "--source", "opencode-plugin", "--event", event,
    ], () => resolve());
  });
export const FmBusyState = async () => {
  let activeSession = null;
  return {
    event: async ({ event }) => {
      if (event.type === "session.status") {
        const sessionID = event.properties.sessionID;
        const statusType = event.properties.status && event.properties.status.type;
        if (statusType === "busy" || statusType === "retry") {
          if (activeSession === null) activeSession = sessionID;
          if (sessionID === activeSession) await busyEvent("busy", "session-" + statusType);
          return;
        }
        if (statusType === "idle" && sessionID === activeSession) {
          activeSession = null;
          await busyEvent("idle", "session-status-idle");
        }
        return;
      }
      if (event.type === "session.idle") {
        if (event.properties.sessionID === activeSession) {
          activeSession = null;
          await busyEvent("idle", "session-idle");
        }
        await new Promise((resolve) => {
          execFile("touch", ["$TURNEND"], () => resolve());
        });
      }
    },
  };
};
EOF
      exclude_path '.opencode/plugins/sq-busy-state.js'
      ;;
    pi|pi-signed)
      # Written OUTSIDE the worktree: pi's project-trust gate fires on any extension
      # loaded from inside the project (verified live), but an explicit -e path
      # elsewhere loads without a dialog. Lives in state/, cleaned by teardown.
      cat > "$STATE/$ID.pi-ext.ts" <<EOF
// Squad semantic busy-state events + turn-end notification; written by
// sq-spawn under the contract owned by bin/sq-busy-lib.sh.
// Semantic state: "agent_start" -> busy when a low-level agent run begins;
// "agent_settled" -> idle when ctx.isIdle() confirms Pi will not continue
// automatically - auto-retries, auto-compaction retries, tool loops, and
// queued continuations all keep the run un-settled, and a settle that raced
// another extension's fresh run keeps state busy via isIdle(). A stale ctx
// (session replacement or reload) throws on use and is treated as settled.
// "turn_end" fires at every inner turn boundary (one LLM response plus its
// tool calls) and stays a wake NOTIFICATION touch for the sentry, never
// current-state truth.
// "session_before_compact" -> busy event=compaction, once per compaction
// (never per inner turn boundary) and only for an automatic (threshold or
// overflow) compaction - a manual /compact is skipped because it never runs
// while a turn is in flight, so writing busy for it would misreport an idle
// pane. An overflow/length compaction that WILL retry (event.willRetry) also
// suppresses the retry's immediate agent_start write until the run settles,
// so the compaction event survives the retry rather than being overwritten
// the instant recovery starts; "session_compact_failed" clears that
// suppression if the expected retry never arrives. See
// bin/sq-classify-lib.sh's compaction-without-status absorb override.
// The private delivery dropbox lets sq-send reach a parked Pi session through
// sendUserMessage instead of typing into a composer that may swallow Enter.
import { execFile, execFileSync } from "node:child_process";
import {
  appendFileSync,
  existsSync,
  mkdirSync,
  readFileSync,
  readdirSync,
  renameSync,
  unlinkSync,
  watch,
  writeFileSync,
} from "node:fs";
const busyEvent = (state: string, event: string) =>
  new Promise<void>((resolve) => {
    execFile("$SQUAD_ROOT/bin/sq-busy-event.sh", [
      "apply", "$STATE_REAL", "$ID", state,
      "--gen", "$BUSY_GEN", "--source", "pi-ext", "--event", event,
    ], () => resolve());
  });
const deliveryDir = "$STATE_REAL/.pi-delivery";
const deliveryTaskDir = deliveryDir + "/$ID";
const deliveryReady = deliveryTaskDir + "/ready";
const deliveryReadyTemp = deliveryReady + ".tmp";
let deliveryWatcher: ReturnType<typeof watch> | undefined;
let deliveryScanTimer: ReturnType<typeof setInterval> | undefined;
let deliveryWatcherRetryTimer: ReturnType<typeof setTimeout> | undefined;
let deliveryStopped = false;
let piAgentRunning = false;
let compactedSinceLastSettle = false;
const pendingSquadFollowUps = new Map<string, string>();

const deliveryPollMs = 250;

function scheduleDeliveryWatcherRetry(pi: any): void {
  if (deliveryStopped || deliveryWatcherRetryTimer) return;
  deliveryWatcherRetryTimer = setTimeout(() => {
    deliveryWatcherRetryTimer = undefined;
    armDeliveryWatcher(pi);
    scanDeliveryRequests(pi);
  }, deliveryPollMs);
}

function armDeliveryWatcher(pi: any): void {
  if (deliveryStopped || deliveryWatcher) return;
  let watcher: ReturnType<typeof watch>;
  try {
    watcher = watch(deliveryTaskDir, () => scanDeliveryRequests(pi));
  } catch {
    scheduleDeliveryWatcherRetry(pi);
    return;
  }
  deliveryWatcher = watcher;
  try {
    writeDeliveryReady();
  } catch {}
  const rearm = () => {
    if (deliveryWatcher !== watcher) return;
    deliveryWatcher = undefined;
    try {
      watcher.close();
    } catch {}
    scheduleDeliveryWatcherRetry(pi);
  };
  watcher.on("error", rearm);
  watcher.on("close", rearm);
}

function scanDeliveryTick(pi: any): void {
  if (!existsSync(deliveryReady)) {
    if (deliveryWatcher) {
      const watcher = deliveryWatcher;
      deliveryWatcher = undefined;
      try {
        watcher.close();
      } catch {}
    }
    armDeliveryWatcher(pi);
  }
  scanDeliveryRequests(pi);
}

function writeDeliveryResponse(requestId: string, status: string): void {
  const responsePath = deliveryTaskDir + "/" + requestId + ".response";
  const responseTemp = responsePath + ".tmp";
  writeFileSync(responseTemp, status + String.fromCharCode(10));
  renameSync(responseTemp, responsePath);
}

function stopDelivery(): void {
  deliveryStopped = true;
  if (deliveryScanTimer) {
    clearInterval(deliveryScanTimer);
    deliveryScanTimer = undefined;
  }
  if (deliveryWatcherRetryTimer) {
    clearTimeout(deliveryWatcherRetryTimer);
    deliveryWatcherRetryTimer = undefined;
  }
  if (deliveryWatcher) {
    const watcher = deliveryWatcher;
    deliveryWatcher = undefined;
    watcher.close();
  }
  try {
    unlinkSync(deliveryReady);
  } catch {
    // Cleanup may already have retired the marker.
  }
  try {
    unlinkSync(deliveryReadyTemp);
  } catch {}
}

function deliveryProcessIdentity(pid: number): string | undefined {
  try {
    const processStat = readFileSync("/proc/" + pid + "/stat", "utf8");
    const processFields = processStat.slice(processStat.lastIndexOf(") ") + 2).trim().split(/\s+/);
    const processStart = processFields[19];
    if (processStart && /^[0-9]+$/.test(processStart)) return "proc-starttime=" + processStart;
  } catch {}
  try {
    const output = execFileSync("ps", ["-p", String(pid), "-o", "lstart="], {
      encoding: "utf8",
      env: { ...process.env, LC_ALL: "C" },
    }).trim();
    return output ? "ps-lstart=" + output : undefined;
  } catch {
    return undefined;
  }
}

function writeDeliveryReady(): void {
  const processIdentity = deliveryProcessIdentity(process.pid);
  if (!processIdentity) throw new Error("process identity unavailable");
  writeFileSync(
    deliveryReadyTemp,
    String(process.pid) + String.fromCharCode(10) + processIdentity + String.fromCharCode(10),
  );
  renameSync(deliveryReadyTemp, deliveryReady);
}

function startDelivery(pi: any): void {
  if (deliveryScanTimer) return;
  deliveryStopped = false;
  try {
    mkdirSync(deliveryTaskDir, { recursive: true });
    writeDeliveryReady();
    armDeliveryWatcher(pi);
    deliveryScanTimer = setInterval(() => scanDeliveryTick(pi), deliveryPollMs);
    scanDeliveryRequests(pi);
  } catch {
    stopDelivery();
  }
}

async function processDeliveryRequest(requestPath: string, pi: any): Promise<void> {
  const processingPath = requestPath + ".processing";
  const requestName = requestPath.slice((deliveryTaskDir + "/").length);
  const expectedRequestId = requestName.slice(0, -".request".length);
  let requestId = "";
  let claimed = false;
  try {
    renameSync(requestPath, processingPath);
    claimed = true;
    const raw = readFileSync(processingPath, "utf8");
    const separator = raw.indexOf(String.fromCharCode(10));
    if (separator < 0) throw new Error("malformed request");
    const requestIdCandidate = raw.slice(0, separator);
    if (requestIdCandidate !== expectedRequestId) throw new Error("request identity mismatch");
    requestId = requestIdCandidate;
    const message = raw.slice(separator + 1).replace(new RegExp(String.fromCharCode(10) + "$"), "");
    if (typeof pi.sendUserMessage !== "function") throw new Error("sendUserMessage unavailable");
    const queuedDuringRun = piAgentRunning;
    await pi.sendUserMessage(message, { deliverAs: "followUp" });
    if (queuedDuringRun) pendingSquadFollowUps.set(requestId, message);
    // sendUserMessage resolves when Pi accepts the message, not when the agent
    // consumes it; distinguish an active-turn queue from an idle acceptance.
    writeDeliveryResponse(requestId, queuedDuringRun ? "queued" : "accepted");
  } catch {
    if (requestId) writeDeliveryResponse(requestId, "unavailable");
  } finally {
    if (claimed) {
      try {
        unlinkSync(processingPath);
      } catch {}
    }
  }
}

function scanDeliveryRequests(pi: any): void {
  let names: string[];
  try {
    names = readdirSync(deliveryTaskDir);
  } catch {
    return;
  }
  for (const name of names) {
    if (!name.endsWith(".request")) continue;
    void processDeliveryRequest(deliveryTaskDir + "/" + name, pi);
  }
}

export default function (pi: any) {
  pi.on("session_start", () => {
    pi.appendEntry("squad-task-attribution", { taskId: "$ID" });
    piAgentRunning = false;
    pendingSquadFollowUps.clear();
    startDelivery(pi);
  });
  pi.on("session_shutdown", () => {
    piAgentRunning = false;
    pendingSquadFollowUps.clear();
    stopDelivery();
  });
  pi.on("agent_start", () => {
    piAgentRunning = true;
    if (compactedSinceLastSettle) return;
    return busyEvent("busy", "agent-start");
  });
  pi.on("agent_end", (event: any, ctx: any) => {
    const messages = Array.isArray(event?.messages) ? event.messages : [];
    const userTexts = messages
      .filter((message: any) => message?.role === "user")
      .map((message: any) => typeof message.content === "string"
        ? message.content
        : Array.isArray(message.content)
          ? message.content.filter((part: any) => part?.type === "text").map((part: any) => part.text).join("\\n")
          : "");
    for (const [requestId, text] of pendingSquadFollowUps) {
      if (userTexts.includes(text)) pendingSquadFollowUps.delete(requestId);
    }
    const lastMessage = messages[messages.length - 1];
    if (lastMessage?.stopReason !== "aborted" || pendingSquadFollowUps.size === 0) return;
    const pending = [...pendingSquadFollowUps.entries()];
    pendingSquadFollowUps.clear();
    let editor = "";
    try {
      if (ctx?.mode === "tui" && typeof ctx.ui?.getEditorText === "function") editor = ctx.ui.getEditorText();
    } catch {}
    let resolution = "uncertain";
    if (pending.length === 1 && typeof editor === "string") {
      const [requestId, text] = pending[0];
      if (editor === text || editor.startsWith(text + "\\n")) {
        const remainder = editor === text ? "" : editor.slice(text.length + 1);
        try {
          ctx.ui.setEditorText(remainder);
          resolution = "cancelled";
          writeFileSync(deliveryTaskDir + "/" + requestId + ".cancelled", "cancelled\\n");
        } catch {}
      }
    }
    const statusPath = "$STATE_REAL/$ID.status";
    const notice = resolution === "cancelled"
      ? "signal: a queued Squad instruction was interrupted before consumption; the exact restored text was removed from the editor"
      : "blocked: an interrupted queued Squad instruction could not be safely separated from the editor; inspect before continuing";
    try { appendFileSync(statusPath, notice + "\\n"); } catch {}
  });
  pi.on("agent_settled", (_event: any, ctx: any) => {
    try {
      if (ctx && typeof ctx.isIdle === "function" && !ctx.isIdle()) return;
    } catch {
      // A stale ctx (session replacement or reload) throws on use; the settle
      // event still fired, so treat it as settled instead of crashing the run.
    }
    piAgentRunning = false;
    compactedSinceLastSettle = false;
    return busyEvent("idle", "agent-settled");
  });
  // A compaction is otherwise invisible to supervision: the pane stays busy
  // (state unchanged) through the turn_end touches it produces, which is
  // exactly the churn a healthy busy run also produces. Recording the event
  // on the SAME busy-state record (never a parallel store) one time per
  // compaction, not per inner turn boundary, lets bin/sq-classify-lib.sh's
  // compaction-without-status override see it without a new poller.
  // A manual /compact never runs while a turn is in flight (there is no
  // streaming response to interrupt), so it is skipped here rather than
  // falsely marking an idle pane busy with nothing left to ever clear it.
  // Only the overflow/length path that WILL retry (event.willRetry) needs
  // the event held past its own instant: that retry's agent_start fires
  // immediately after, so compactedSinceLastSettle suppresses that one write
  // until the run truly settles. session_compact_failed resets the flag if
  // the compaction that set it never actually got its expected retry.
  pi.on("session_before_compact", (event: any) => {
    if (event?.reason === "manual") return;
    const written = busyEvent("busy", "compaction");
    compactedSinceLastSettle = event?.willRetry === true;
    return written;
  });
  pi.on("session_compact_failed", () => {
    compactedSinceLastSettle = false;
  });
  pi.on("turn_end", () => execFile("touch", ["$TURNEND"]));
}
EOF
      ;;
    codex*)
      # Semantic busy-state source negotiation (bin/sq-busy-lib.sh owns the
      # probes and the evidence). Neither Codex path is usable on the
      # installed binary: a pane worker's turns are not observable through
      # the app-server protocol, and its lifecycle hooks did not fire for a
      # Squad-launched worker. Codex therefore classifies unknown with
      # an explicit reason rather than falling back to idle, and no busy
      # wiring is installed. The turn-end NOTIFICATION marker still rides
      # the launch command via -c notify=[...] and __TURNEND__.
      ;;
    grok*)
      # grok fires a Stop hook at every turn boundary (verified, grok 0.2.73), the
      # clean equivalent of codex's notify= and pi's turn_end. But grok only loads
      # PROJECT hooks (<worktree>/.grok/hooks/, <worktree>/.claude/settings.local.json)
      # after the folder is granted hook-trust, which is not automatic and which
      # Squad cannot establish at launch without editing grok's own managed
      # trust store (a high-blast-radius write). GLOBAL hooks in ~/.grok/hooks/ are
      # always trusted and load on first launch with no gate. So the turn-end hook
      # lives OUTSIDE the worktree as a single Squad-owned global hook that is a
      # guarded no-op for every non-Squad grok session: it fires only when the
      # current workspace holds a .sq-grok-turnend token pointer that matches the
      # Squad-owned hook registry. Squad then drops that per-task pointer
      # (gitignored, like the other harnesses' worktree hook files).
      # Result: the hook is outside the worktree, needs no trust grant, and never
      # touches grok's managed config - only Squad-owned files.
      GROK_HOOKS_DIR="${GROK_HOME:-$HOME/.grok}/hooks"
      GROK_AUTH_DIR="$GROK_HOOKS_DIR/sq-turn-end.d"
      mkdir -p "$GROK_AUTH_DIR"
      old_umask=$(umask)
      umask 077
      auth_file=$(mktemp "$GROK_AUTH_DIR/fm.XXXXXXXXXXXX")
      umask "$old_umask"
      printf '%s\n' "$TURNEND" > "$auth_file"
      printf '%s\n' "${auth_file##*/}" > "$STATE/$ID.grok-turnend-token"
      sq_grok_auth_dir=$(shell_quote "$GROK_AUTH_DIR")
      cat > "$GROK_HOOKS_DIR/sq-turn-end.sh" <<EOF
#!/usr/bin/env bash
set -u
auth_dir=$sq_grok_auth_dir
workspace=\${GROK_WORKSPACE_ROOT:-}
[ -n "\$workspace" ] || exit 0
p="\$workspace/.sq-grok-turnend"
[ -f "\$p" ] || exit 0
first=
IFS= read -r -n 256 first < "\$p" 2>/dev/null || [ -n "\$first" ] || exit 0
case "\$first" in token=*) token=\${first#token=} ;; *) exit 0 ;; esac
case "\$token" in fm.????????????) : ;; *) exit 0 ;; esac
case "\$token" in *[!A-Za-z0-9._-]*) exit 0 ;; esac
t=\$(cat "\$auth_dir/\$token" 2>/dev/null) || exit 0
case "\$t" in /*.turn-ended) : ;; *) exit 0 ;; esac
touch "\$t" 2>/dev/null || true
exit 0
EOF
      chmod +x "$GROK_HOOKS_DIR/sq-turn-end.sh"
      hook_command=$(json_escape "bash $(shell_quote "$GROK_HOOKS_DIR/sq-turn-end.sh")")
      printf '{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"%s"}]}]}}\n' "$hook_command" > "$GROK_HOOKS_DIR/sq-turn-end.json"
      printf 'token=%s\n' "${auth_file##*/}" > "$WT/.sq-grok-turnend"
      exclude_path '.sq-grok-turnend'
      ;;
    muse*)
      # muse's turn lifecycle is neither a hook nor a launch flag: its plugin
      # engine (the only hook surface) is disabled in the default build, so
      # Squad reads muse's own durable session event log instead
      # (bin/sq-busy-lib.sh owns the fold). That is a PULL
      # source with no writer, so nothing is armed and no record is seeded -
      # exactly the reason standalone Kimi is not armed either.
      # This sidecar is the whole binding: it pins the sessions root, the
      # workspace root that muse records in each log's metadata, this pane's
      # binding identity, and every matching main log that predates this pane.
      # The classifier then accepts only one new matching log, so it never
      # guesses between pane incarnations. Recording the resolved root here
      # also means a later change to XDG_DATA_HOME cannot silently re-point an
      # already-running task at a different log tree.
      MUSE_SESSIONS_ROOT="${MUSE_DATA_HOME:-${XDG_DATA_HOME:-$HOME/.local/share}}/muse/sessions"
      MUSE_BINDING_ID="$$.$RANDOM.$(date +%s)"
      rm -f "$STATE/$ID.muse-session-current"
      {
        printf 'sessions_root=%s\n' "$MUSE_SESSIONS_ROOT"
        printf 'workspace_root=%s\n' "$WT"
        printf 'binding_id=%s\n' "$MUSE_BINDING_ID"
        while IFS= read -r MUSE_PRIOR_LOG; do
          [ -n "$MUSE_PRIOR_LOG" ] && printf 'prior_log=%s\n' "$MUSE_PRIOR_LOG"
        done <<EOF
$(fm_busy_muse_matching_logs "$MUSE_SESSIONS_ROOT" "$WT" || true)
EOF
      } > "$STATE/$ID.muse-session"
      ;;
    kimi*)
      # Kimi's Stop hook is global, but it is inert unless cwd contains this
      # task's token pointer and the token resolves through Squad's private
      # registry. The installer above owns the format-preserving config edit and
      # the always-zero, silent hook script.
      KIMI_AUTH_DIR="$HOME/.kimi-code/sq-turn-end.d"
      old_umask=$(umask)
      umask 077
      auth_file=$(mktemp "$KIMI_AUTH_DIR/fm.XXXXXXXXXXXX")
      umask "$old_umask"
      printf '%s\n' "$TURNEND" > "$auth_file"
      printf '%s\n' "${auth_file##*/}" > "$STATE/$ID.kimi-turnend-token"
      printf 'token=%s\n' "${auth_file##*/}" > "$WT/.sq-kimi-turnend"
      exclude_path '.sq-kimi-turnend'
      ;;
  esac
fi

# Delivery posture recorded in meta so sq-teardown's safety check and the
# validate/merge stages can branch on it. A strike task carries the explicit
# per-task decision validated above; an XO's posture is fixed; a recon
# records none at all, because its deliverable is a report rather than a merge
# (sq-teardown.sh defaults an absent mode to drill, and sq-promote.sh
# requires an explicit mode when a recon is promoted to a strike task).
if [ "$KIND" = xo ]; then
  MODE=XO
  YOLO=off
  : "${XO_PROJECTS:=}"
elif [ "$KIND" = recon ]; then
  MODE=
  YOLO=
fi

# Resolve the optional default-off W3C trace context (bin/sq-trace-context-lib.sh,
# docs/configuration.md): the one carrier both recorded in meta and injected into
# the pane, so an observer reads exactly what the child receives. Empty only when
# disabled or on entropy/validation failure. Reuses this task's already-recorded
# value on relaunch; any other spawn roots a fresh trace, never adopting this
# process's own ambient TRACEPARENT, so each routed task is its own trace
# boundary even under a persistent supervisor. Never aborts the spawn and adds
# only the cost of reading a few bytes of entropy.
#
# The session-start path owns input resolution. Spawn consumes only the frozen
# base-session state and reuses it for the carrier and XO launch prefix.
#
# A remote XO launch is the one case where this process is not the base
# that owns the task's identity: the parent base resolved and will record the
# carrier, and this host only delivers it. The validated --traceparent value
# then IS the decision, so the enablement snapshot handed to the new XO
# agrees with the carrier it receives exactly as on the local path.
if [ "$TRACEPARENT_SET" -eq 1 ]; then
  SPAWN_TRACE_EFFECTIVE=on
  SPAWN_TRACEPARENT=$TRACEPARENT_ARG
else
  SPAWN_TRACE_EFFECTIVE=$(fm_trace_context_session_effective "$STATE/.trace-context-effective")
  if [ "$SPAWN_TRACE_EFFECTIVE" = on ]; then
    SPAWN_TRACEPARENT=$(SQUAD_TRACE_CONTEXT=on fm_trace_context_resolve "$CONFIG" "$STATE/$ID.meta" || true)
  else
    SPAWN_TRACEPARENT=
  fi
fi

# Pi conversation decision (see the header), taken before the meta is published so the
# recorded pi_session_id matches the launch that happens. PI_TEMPLATE marks a pi operator
# launch from the template; a raw launch command carries no template and no pin.
PI_TEMPLATE=0
PI_SESSION_ID=
case "$HARNESS" in
  pi|pi-signed)
    case "$ARG3" in
      *' '*) ;;
      *) if [ "$KIND" != xo ]; then PI_TEMPLATE=1; PI_SESSION_ID=sq-$ID; fi ;;
    esac
    ;;
esac
if [ -n "$PI_SESSION_ID" ] && ! pi_pin_id_valid "$PI_SESSION_ID"; then
  PI_SESSION_ID=
fi
if [ -n "$PI_SESSION_ID" ] && [ -z "${RELAUNCH_EXISTING_META:-}" ]; then
  pi_transcript_rc=0
  pi_session_transcript "$PI_SESSION_ID" >/dev/null || pi_transcript_rc=$?
  [ "$pi_transcript_rc" -eq 1 ] || PI_SESSION_ID=
fi
RESUME_SESSION_ID=
RESUME_NOTE=
RELAUNCH_REASON=
if [ -n "${RELAUNCH_EXISTING_META:-}" ]; then
  if RELAUNCH_REASON=$(relaunch_resume_refusal); then
    RESUME_SESSION_ID=$RELAUNCH_PI_SESSION_ID
    PI_SESSION_ID=$RELAUNCH_PI_SESSION_ID
    RESUME_NOTE="Resumed after the agent of this task died (machine or daemon restart): this is the same conversation, not a fresh start. Read your own status record and the worktree diff before editing. The full brief stays authoritative at $BRIEF_REAL and is not re-sent."
  else
    PI_SESSION_ID=
  fi
fi

if [ "$BACKEND" = herdr-core ]; then
  # The guarded core id is recorded with the task and every later write refuses
  # when it no longer matches, so a core that restarted while this spawn ran must
  # be caught before the record names the wrong core. The terminal this spawn
  # created is still covered by the armed abort cleanup on this exit.
  HERDR_CORE_LIVE_CORE_ID=$(fm_backend_herdr_core_read_core_id "$HERDR_CORE_SESSION" 2>/dev/null) || HERDR_CORE_LIVE_CORE_ID=
  if [ -z "$HERDR_CORE_LIVE_CORE_ID" ] || [ "$HERDR_CORE_LIVE_CORE_ID" != "$HERDR_CORE_CORE_ID" ]; then
    echo "error: the herdr-core core for session '$HERDR_CORE_SESSION' changed while $ID was being created (guarded ${HERDR_CORE_CORE_ID:-unreadable}, live ${HERDR_CORE_LIVE_CORE_ID:-unreadable}); refusing to record a terminal that may belong to another core" >&2
    exit 1
  fi
fi
META_WINDOW=$T
[ "$BACKEND" = orca ] && META_WINDOW=$W
{
  echo "window=$META_WINDOW"
  echo "endpoint_task_id=$ID"
  echo "worktree=$WT"
  echo "project=$PROJ_ABS"
  echo "harness=$HARNESS"
  echo "kind=$KIND"
  [ -z "$PLAYBOOK_META" ] || echo "playbook=$PLAYBOOK_META"
  [ -z "$PLAYBOOK_VERSION_META" ] || echo "playbook_version=$PLAYBOOK_VERSION_META"
  [ -z "$MODE" ] || echo "mode=$MODE"
  [ -z "$YOLO" ] || echo "yolo=$YOLO"
  echo "tasktmp=$TASK_TMP"
  echo "model=${MODEL:-default}"
  echo "effort=${EFFORT:-default}"
  # Absent account= means the ambient/default Claude account, exactly like
  # backend= staying absent means tmux: the default path's meta stays
  # byte-identical to before this axis existed.
  [ "$ACCOUNT_SET" -eq 0 ] || echo "account=$ACCOUNT_ARG"
  [ -z "${BUSY_GEN:-}" ] || echo "busy_gen=$BUSY_GEN"
  [ -z "$PI_SESSION_ID" ] || echo "pi_session_id=$PI_SESSION_ID"
  # Default-off writes no traceparent= line (meta stays byte-identical).
  # backend= is written only for a non-default (non-tmux) backend, so the
  # default path's meta stays byte-identical (absent backend= means tmux;
  # data/sq-backend-design-d7's P1 compatibility contract).
  [ "$BACKEND" = tmux ] || echo "backend=$BACKEND"
  # Written only for a per-task --backend that diverges from the configured
  # backend, so the divergence is visible in the task's own durable record.
  [ -z "$BACKEND_DIVERGED_FROM" ] || echo "backend_diverged_from=$BACKEND_DIVERGED_FROM"
  if [ "$BACKEND" = tuios ]; then
    echo "tuios_session=$TUIOS_SES"
    echo "tuios_window_id=$TUIOS_WINDOW_ID"
    echo "tuios_workspace_id=$TUIOS_WORKSPACE_ID"
    # Recorded so a later relaunch can tell a genuine daemon restart (every pane
    # restored as a fresh shell) from an agent that died on its own.
    [ -z "${TUIOS_BOOT_ID:-}" ] || echo "tuios_boot_id=$TUIOS_BOOT_ID"
  fi
  if [ -n "$WORKFLOW_PATH" ]; then
    echo "workflow=$WORKFLOW_PATH"
    printf 'workflow_config=%s\n' "$(printf '%s' "$WORKFLOW_JSON" | base64 | tr -d '\n')"
    echo "workflow_version=$WORKFLOW_VERSION"
  fi
  if [ "$BACKEND" = herdr ]; then
    echo "herdr_session=$HERDR_SES"
    echo "herdr_workspace_id=$HERDR_WORKSPACE_ID"
    echo "herdr_tab_id=$HERDR_TAB_ID"
    echo "herdr_pane_id=$HERDR_PANE_ID"
  fi
  if [ "$BACKEND" = zellij ]; then
    echo "zellij_session=$ZELLIJ_SES"
    echo "zellij_tab_id=$ZELLIJ_TAB_ID"
    echo "zellij_pane_id=$ZELLIJ_PANE_ID"
  fi
  if [ "$BACKEND" = orca ]; then
    echo "orca_worktree_id=$ORCA_WORKTREE_ID"
    echo "orca_host_workspace_id=$ORCA_HOST_WORKSPACE_ID"
    echo "terminal=$ORCA_TERMINAL"
  fi
  if [ "$BACKEND" = cmux ]; then
    echo "cmux_workspace_id=$CMUX_WORKSPACE_ID"
    echo "cmux_surface_id=$CMUX_SURFACE_ID"
  fi
  if [ "$BACKEND" = herdr-core ]; then
    echo "hc_session=${HERDR_CORE_SESSION:-default}"
    echo "hc_address=$HERDR_CORE_ADDRESS"
    echo "hc_core_id=$HERDR_CORE_CORE_ID"
  fi
  if [ "$KIND" = xo ]; then
    echo "home=$PROJ_ABS"
    echo "projects=$XO_PROJECTS"
  fi
} > "$STATE/$ID.meta"
TUIOS_ABORT_CLEANUP=0
# The herdr-core terminal is created and recorded before the launch is delivered,
# so its abort cleanup stays armed until that delivery is confirmed: a refused or
# uncertain launch must close the exact address it created instead of leaving a
# live labelled terminal behind a published record.
SPAWN_TUIOS_LEASE=
# Claim the per-attempt sidecar only after all dispatch validation and metadata
# publication have succeeded, so a competing dispatch cannot launch this task.
"$SCRIPT_DIR/sq-exec-state.sh" claim "$ID" >/dev/null
EXEC_ATTEMPT=$(grep '^exec_attempt=' "$STATE/$ID.exec" | cut -d= -f2-)
EXEC_STATE=claimed
if ! run_workspace_hook before_run; then
  "$SCRIPT_DIR/sq-exec-state.sh" retry "$ID" >/dev/null 2>&1 || true
  echo "error: before_run hook failed; attempt queued for retry" >&2
  exit 1
fi
[ "$BACKEND" = orca ] && ORCA_ABORT_CLEANUP=0

# A react@1 task adopts the Squad-authoritative filesystem-route lint rule: copy
# the plugin, its colocated check, its rule-only oxlint config, and its verification
# command into the task worktree after workspace preparation, so the mandatory
# verification command runs the real rule over project sources and the branch
# carries it into the project. A react@1 spawn never launches without it.
if [ "$KIND" = strike ] && [ "${PROFILE_META:-}" = react ]; then
  "$SCRIPT_DIR/sq-playbook-rule.sh" install "$WT" || {
    "$SCRIPT_DIR/sq-exec-state.sh" retry "$ID" >/dev/null 2>&1 || true
    echo "error: could not install the react@1 filesystem-route rule into $WT" >&2
    exit 1
  }
fi

sq_brief=$(shell_quote "$BRIEF")
sq_turnend=$(shell_quote "$TURNEND")
sq_piext=$(shell_quote "$STATE/$ID.pi-ext.ts")
sq_piturnend=$(shell_quote "$PROJ_ABS/.pi/extensions/sq-primary-turnend-guard.ts")
sq_piwatch=$(shell_quote "$PROJ_ABS/.pi/extensions/sq-primary-pi-watch.ts")
sq_opinput=$(shell_quote "$SQUAD_ROOT/bin/sq-operational-input.sh")
MODELFLAG=$(model_flag_for_harness "$HARNESS" "$MODEL")
EFFORTFLAG=$(effort_flag_for_harness "$HARNESS" "$EFFORT")
LAUNCH=${LAUNCH//__MODELFLAG__/$MODELFLAG}
LAUNCH=${LAUNCH//__EFFORTFLAG__/$EFFORTFLAG}
LAUNCH=${LAUNCH//__BRIEF__/$sq_brief}
LAUNCH=${LAUNCH//__TURNEND__/$sq_turnend}
LAUNCH=${LAUNCH//__PIEXT__/$sq_piext}
LAUNCH=${LAUNCH//__PITURNEND__/$sq_piturnend}
LAUNCH=${LAUNCH//__PIWATCH__/$sq_piwatch}
if [ "$PI_TEMPLATE" = 1 ]; then
  # A fresh conversation takes the full brief; a resumed one takes only the continuation
  # note, and the brief stays on disk as the authority.
  if [ -n "$RESUME_SESSION_ID" ]; then
    pi_session_arg="--session $(shell_quote "$RESUME_SESSION_ID") "
    pi_prompt="\"\$(printf '%s' $(shell_quote "$RESUME_NOTE") | $sq_opinput encode launch-brief)\""
  else
    pi_session_arg=
    [ -z "$PI_SESSION_ID" ] || pi_session_arg="--session-id $(shell_quote "$PI_SESSION_ID") "
    pi_prompt="\"\$($sq_opinput encode launch-brief < $sq_brief)\""
  fi
  LAUNCH=${LAUNCH//__PISESSION__/$pi_session_arg}
  LAUNCH=${LAUNCH//__PIPROMPT__/$pi_prompt}
fi
if [ "$BACKEND" = orca ] && { [ "$HARNESS" = pi ] || [ "$HARNESS" = pi-signed ]; }; then
  orca_status_extension=${ORCA_OMP_STATUS_EXTENSION:-${HOME:-}/.config/orca/omp-managed-status-extension/orca-agent-status.ts}
  if [ -f "$orca_status_extension" ]; then
    sq_orca_status_extension=$(shell_quote "$orca_status_extension")
    LAUNCH=${LAUNCH//__ORCASTATUS__/-e $sq_orca_status_extension }
  fi
fi
LAUNCH=${LAUNCH//__ORCASTATUS__/}
LAUNCH=${LAUNCH//__OPINPUT__/$sq_opinput}
# Operator panes are created by a long-lived tmux/herdr daemon that does not
# inherit Squad's current environment, so a bare `claude` in the pane falls
# back to the default ~/.claude store even when Squad itself runs under a
# different CLAUDE_CONFIG_DIR (for example a work-vs-personal subscription split).
# An explicit --account (verified above, SPAWN_CLAUDE_CONFIG_DIR) always wins;
# otherwise forward Squad's own resolved store onto the claude launch so the
# operator uses the same credential/config Squad is authenticated with. Only
# when one or the other is set; the fully-absent case is the single-store
# default and needs no prefix.
if [ "$HARNESS" = claude ]; then
  claude_config_dir=${SPAWN_CLAUDE_CONFIG_DIR:-${CLAUDE_CONFIG_DIR:-}}
  if [ -n "$claude_config_dir" ]; then
    LAUNCH="CLAUDE_CONFIG_DIR=$(shell_quote "$claude_config_dir") $LAUNCH"
  fi
fi
if [ "$KIND" = xo ]; then
  sq_home=$(shell_quote "$PROJ_ABS")
  case "$HARNESS" in
    claude) supervision_model=autoarm ;;
    *) supervision_model=persistent ;;
  esac
  # Deliver the primary's EFFECTIVE trace-context decision as a normalized on/off
  # literal (never the raw SQUAD_TRACE_CONTEXT string) so a SQUAD_TRACE_CONTEXT override
  # on the primary reaches the XO's OWN workers, not just the copied
  # config/trace-context file: otherwise off would not disable them and on would
  # not enable them across the launch boundary (bin/sq-trace-context-lib.sh header).
  # Reuse the single frozen decision from the carrier resolution above so the
  # injected carrier and this on/off snapshot are guaranteed to agree.
  LAUNCH="SQUAD_ROOT_OVERRIDE= SQUAD_STATE_OVERRIDE= SQUAD_DATA_OVERRIDE= SQUAD_PROJECTS_OVERRIDE= SQUAD_CONFIG_OVERRIDE= SQUAD_BASE=$sq_home SQUAD_HOME=$sq_home SQUAD_TRACE_CONTEXT=$SPAWN_TRACE_EFFECTIVE SQUAD_SUPERVISION_MODEL=$supervision_model $LAUNCH"
fi
# Pin git's commit-message and sequence editors in the operator's pane only.
# `true` accepts the existing message without blocking for input; sequence
# editor pinning also prevents interactive rebase todo editing.
spawn_send_text_line "$T" "export GIT_EDITOR=true GIT_SEQUENCE_EDITOR=true"
# Export GOTMPDIR into the operator's pane shell so the agent and every child
# process (go build, go test, ...) inherit it. Sent before the launch command so
# the env is set when the agent starts; the brief sleep lets the export land.
spawn_send_text_line "$T" "export GOTMPDIR=$TASK_TMP/gotmp"
# Send through the exact channel that already ships GOTMPDIR, so every backend
# and harness - ship, recon, and XO - gets it before launch. Skipped
# entirely when trace context is off.
if [ -n "$SPAWN_TRACEPARENT" ]; then
  if spawn_send_text_line "$T" "export TRACEPARENT=$SPAWN_TRACEPARENT"; then
    if ! echo "traceparent=$SPAWN_TRACEPARENT" >> "$STATE/$ID.meta"; then
      LAUNCH="unset TRACEPARENT; $LAUNCH"
    fi
  else
    TRACE_SEND_STATUS=$?
    if [ "$TRACE_SEND_STATUS" -eq 2 ]; then
      echo "error: trace-context input could not be cleared for $W; refusing to append the launch command" >&2
      exit 1
    fi
  fi
fi
if [ "$BACKEND" = orca ]; then
  # The tab belongs to the base workspace; execution belongs only to the isolated
  # mission directory. A failed cd/assertion must never launch in the host copy,
  # and it must say so in the tab instead of looking like a running mission.
  ORCA_GUARD_FAILURE="sq: launch guard failed for $ID; the mission worktree $WT was not entered, so the agent was not started."
  # The guard cannot travel inline: a long quoted one-liner with a brace group is
  # fragile once it reaches the interactive shell through the terminal-create path,
  # and a parse failure there leaves a tab with no agent. Write the guarded launch
  # to a script and hand the terminal one short command instead.
  ORCA_LAUNCH_SCRIPT="$TASK_TMP/launch.sh"
  # Remove a leftover entry without following it, then create the script with
  # noclobber so a path swapped in after the check cannot redirect the write
  # elsewhere. A write that cannot be proven is a failed spawn, never a launch
  # from the hosting workspace.
  rm -f "$ORCA_LAUNCH_SCRIPT" 2>/dev/null || true
  if ! (
    set -C
    {
      printf '#!/bin/sh\n'
      printf 'if ! cd -- %s; then printf "\\n%%s\\n\\n" %s; exit 1; fi\n' \
        "$(shell_quote "$WT")" "$(shell_quote "$ORCA_GUARD_FAILURE")"
      # Expand pwd only when the generated script runs in the terminal.
      # shellcheck disable=SC2016
      printf 'if [ "$(pwd -P)" != %s ]; then printf "\\n%%s\\n\\n" %s; exit 1; fi\n' \
        "$(shell_quote "$(cd "$WT" && pwd -P)")" "$(shell_quote "$ORCA_GUARD_FAILURE")"
      printf '%s\n' "$LAUNCH"
    } > "$ORCA_LAUNCH_SCRIPT"
  ) || ! chmod 700 "$ORCA_LAUNCH_SCRIPT" 2>/dev/null; then
    "$SCRIPT_DIR/sq-exec-state.sh" retry "$ID" >/dev/null 2>&1 || true
    echo "error: could not write the Orca launch script for $ID" >&2
    exit 1
  fi
  LAUNCH="sh $(shell_quote "$ORCA_LAUNCH_SCRIPT")"
fi
sleep 0.3
if [ "$BACKEND" = herdr-core ]; then
  # One delivery, one submit: `hc send` pastes the command and presses Enter
  # itself, and it owns its own quiet/draft settling. Nothing is retyped. The
  # abort cleanup stays armed through this call and is disarmed only once the
  # launch is confirmed, so a refused or uncertain delivery closes exactly the
  # terminal this spawn created.
  spawn_send_text_line "$T" "$LAUNCH" || exit 1
  HERDR_CORE_ABORT_CLEANUP=0
else
  spawn_send_literal "$T" "$LAUNCH"
  sleep 0.3
fi
if [ "${HERDR_PROJECTED:-0}" -eq 1 ]; then
  HERDR_PROJECTION_ABORT_CLEANUP=0
  spawn_herdr_presentation_order_lock_release
fi
[ "$BACKEND" = herdr-core ] || spawn_send_key "$T" Enter
"$SCRIPT_DIR/sq-exec-state.sh" running "$ID" >/dev/null
if [ -n "${RELAUNCH_EXISTING_META:-}" ] && [ "$PI_TEMPLATE" = 1 ]; then
  if [ -n "$RESUME_SESSION_ID" ]; then
    relaunch_status="resumed: same conversation (session $RESUME_SESSION_ID)"
  else
    relaunch_status="relaunched: fresh brief ($RELAUNCH_REASON)"
  fi
  status_line_append "$STATE/$ID.status" "$relaunch_status" || echo "warning: could not record the relaunch of $ID in its status file" >&2
fi
if [ "$HARNESS" = kimi ]; then
  if ! kimi_wait_for_ready; then
    kimi_spawn_fail "kimi did not show a verified ready signal before brief delivery"
    exit 1
  fi
  KIMI_POINTER="Read the brief at $BRIEF_REAL and follow it exactly."
  KIMI_SUBMIT_RETRIES=${SQUAD_KIMI_SUBMIT_RETRIES:-3}
  KIMI_SUBMIT_SLEEP=${SQUAD_KIMI_SUBMIT_SLEEP:-${SQUAD_KIMI_POLL_INTERVAL:-0.5}}
  KIMI_SUBMIT_SETTLE=${SQUAD_KIMI_SUBMIT_SETTLE:-0}
  KIMI_SUBMIT_VERDICT=$(fm_backend_send_text_submit \
    "$BACKEND" "$T" "$KIMI_POINTER" "$KIMI_SUBMIT_RETRIES" \
    "$KIMI_SUBMIT_SLEEP" "$KIMI_SUBMIT_SETTLE" "$W") || {
    kimi_spawn_fail "kimi brief pointer could not be submitted"
    exit 1
  }
  if [ "$KIMI_SUBMIT_VERDICT" = send-failed ]; then
    kimi_spawn_fail "kimi brief pointer could not be submitted"
    exit 1
  fi
  if ! kimi_wait_for_delivery; then
    kimi_spawn_fail "kimi brief pointer delivery was not confirmed"
    exit 1
  fi
fi
if [ "$KIND" = xo ] && [ "${SQUAD_SKIP_XO_INHERIT:-0}" != 1 ]; then
  if ! fm_config_reread_discard_pending "$PROJ_ABS" "$ID" "$SQUAD_BASE"; then
    if fm_config_reread_quarantine_pending "$PROJ_ABS" "$ID" "$SQUAD_BASE"; then
      echo "CONFIG_REREAD: XO $ID: quarantined pre-relaunch generations after cleanup failure (destination=$PROJ_ABS/state/.sq-inherited-config-reread-quarantine source=$SQUAD_BASE/state/.sq-inherited-config-reread-quarantine)" >&2
    else
      echo "CONFIG_REREAD: XO $ID: cleanup failed; pre-relaunch generations were force-cleared where possible (destination=$PROJ_ABS source=$SQUAD_BASE)" >&2
    fi
  fi
fi

SQUAD_DATA_OVERRIDE="$DATA" "$SCRIPT_DIR/sq-dispatch-log.sh" "$ID" spawn \
  --harness "$HARNESS" --model "${MODEL:-default}" --effort "${EFFORT:-default}" || true

SPAWN_DELIVERY=
[ -z "$MODE" ] || SPAWN_DELIVERY=" mode=$MODE yolo=$YOLO"
echo "spawned $ID harness=$HARNESS kind=$KIND$SPAWN_DELIVERY window=$META_WINDOW worktree=$WT"
