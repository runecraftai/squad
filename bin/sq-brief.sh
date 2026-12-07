#!/usr/bin/env bash
# Scaffold an operator brief or persistent XO charter at
# data/<task-id>/brief.md under the active Squad base.
# For ordinary tasks, the standard Setup/Rules/Definition-of-done contract is
# filled in. Squad then replaces the {TASK} placeholder with the task
# description, acceptance criteria, and context, and may adjust other sections
# when the task genuinely deviates (e.g. working an existing external PR instead
# of shipping a new one).
# Usage: sq-brief.sh <task-id> <repo-name> --mode <drill|direct-PR|local-only> \
#                      {--playbook <id>@<version> [--profile <id>@<version>]|--no-playbook <reason>} [--herdr-lab]
#        sq-brief.sh <task-id> <repo-name> --recon \
#                      {--playbook <id>@<version> [--profile <id>@<version>]|--no-playbook <reason>} [--herdr-lab]
#        sq-brief.sh <task-id> --xo {<project>...|--no-projects}
#   --recon writes the recon contract instead: the deliverable is a report at
#   data/<task-id>/report.md (no branch, no push, no PR) and the worktree is scratch.
#   --xo writes a persistent XO charter. The project list
#   is cloned into the XO base, while the natural-language scope
#   tells the main Squad when to route work there; routine churn stays in its own base;
#   commander-relevant escalations and marked from-squad replies append to this
#   base's status file.
#   --no-projects writes a project-less charter for a domain whose subject is the
#   Squad repo itself (its base is a Squad worktree, its operators take pooled
#   worktrees of the same repo). It is mutually exclusive with a project list, and
#   omitting both still fails loudly so an accidental omission is never silent.
#   Set SQUAD_XO_CHARTER='<charter>' to fill the charter text.
#   Set SQUAD_XO_SCOPE='<scope>' to write a routing scope distinct from the charter text.
#   --herdr-lab is mandatory when the task will issue Herdr lifecycle commands.
#   It adds the hard isolation contract backed by bin/sq-herdr-lab.sh.
#   The flag must be explicit because {TASK} is filled after scaffolding and the
#   caller-supplied repo label says nothing about the task body: only the exact
#   label "squad" in any capitalization, or a path whose canonical repository
#   top-level is exactly this base, identifies this repo, and even then the
#   task's Herdr surface stays unknown.
#   Briefs made without it carry a loud declaration so an omitted contract cannot
#   be silent.
# A strike or recon brief scoped to this Squad base itself - the exact repo label
# "squad", "Squad", or "SQUAD" (case-insensitive, never a partial match), or a
# path whose canonical repository top-level is exactly this base checkout -
# carries one repository guard line after the task body: this is the Squad base,
# so work only in an isolated worktree and never in the primary checkout. A
# drill strike states its delivery fact as well, because CI requires drill's
# signature; direct-PR and local-only strikes and recons do not, since nothing on
# those paths delivers through drill. Other repos carry no line.
# A path whose repository identity cannot be confirmed or whose top-level is not
# this base - one outside this repository, an unresolvable symlink, or another
# worktree of the same repository - is an ordinary project repo and carries no
# guard, so an ambiguous label never produces an assumed Squad-base warning.
# A promoted recon keeps the base and worktree facts only: bin/sq-promote.sh
# rewrites the task's mode and yolo fields and only suggests a separate ship
# message instead of regenerating the brief.
# A strike or recon brief must also record an explicit playbook decision:
# either --playbook <id>@<version> selects a versioned execution playbook, or
# --no-playbook "<reason>" states in one non-empty line why none applies.
# A missing decision, an empty or whitespace-only reason, and both flags together
# are refused, so "no playbook" is never an unexamined default. The decision is
# recorded in the brief as the selectable "Execution playbook: id=<id> version=<version>"
# line or a "Playbook decision: none - <reason>" line; the latter deliberately
# does not start with "Execution playbook:" because bin/sq-spawn.sh parses only
# that prefixed identity line. XO charters are not delivery contracts and stay
# exempt: they neither require nor accept --no-playbook.
# An execution method has three distinct categories, and each owns one thing.
# A playbook is a complete method with its own sequence, reply contract, and stop
# condition. A profile is a reusable constraint set attached to a playbook: it
# carries constraints only and never a sequence or stop condition, so --profile
# requires --playbook and cannot accompany --no-playbook. Its block follows the
# playbook block. A gate is a mechanical check such as a lint rule or a
# validator, never a selectable method.
# The <task-id> must match the backlog item id exactly - the generated status
# path uses this id, so a mismatch means the operator writes done: to a file
# no task owns and the real state goes unknown.
#
# For strike tasks, --mode is REQUIRED and shapes the definition of done. Squad
# resolves it per task at intake (AGENTS.md section 7); data/projects.md holds the
# commander's standing posture as context, and this script never reads it:
#   drill  implement -> /drill pipeline -> PR -> configured merge authority
#   direct-PR    implement -> push + open PR via sq-gh (no pipeline) -> configured merge authority
#   local-only   implement on branch, stop and report "ready in branch" (no push/PR);
#                the configured merge authority approves, Squad merges to local main
# When a project has an upstream, the brief must name the exact PR target, such
# as `sq-gh pr create -R <owner>/<repo>`; forbidding the upstream alone is not
# enough to tell the operator which repository to target.
# drill-prod-only is a registry policy, not a task mode; resolve it to one of
# the three concrete modes at intake before calling this script.
# The generated ship brief records the chosen mode as a fixed machine-readable
# "Delivery contract: mode=<mode>" line. bin/sq-spawn.sh reads that line and refuses
# to launch a strike task whose explicit --mode disagrees, so an adjusted brief and the
# recorded task metadata cannot drift apart.
# Every strike and recon brief opens with the operator guard from one shared
# preamble, above the task body: the operator is not Squad, so the base's
# session-start section and unit lock do not apply to it, the lock stays with the
# primary session that dispatched it, and a session-start lock refusal is a
# misunderstanding rather than a read-only state to respect. XO charters keep
# their own preamble instead, because an XO runs session start for its own base.
# A brief for this Squad base itself additionally carries the repository guard
# line described above; any other repo's brief is byte-identical to a guard-free
# scaffold, because an empty guard contributes no line and no blank line.
# Ship briefs also carry a worktree-isolation assertion before the branch step.
# Every strike and recon brief carries one shared "# Frontend acceptance" section,
# the single owner of what a frontend task's acceptance must declare and prove.
# It applies itself conditionally because {TASK} is filled after scaffolding, and
# it cites visual-parity@1 and the Playwright doc by absolute Squad path because a
# project worktree holds neither and the playbook is materialized only when selected.
# --mode is refused on recon and XO scaffolds: a recon's deliverable is a
# report rather than a merge, and a charter is not a delivery contract.
# There is no --yolo flag here. The worker never owns approval decisions, so yolo is
# a spawn-time and Squad-side input only (AGENTS.md section 7).
# Every scaffold's status protocol distinguishes the configured
# declared-external-wait verb (SQUAD_CLASSIFY_PAUSED_VERB, default "paused") from
# "blocked:": pause for a known external wait expected to clear on its own,
# blocked when Squad must act.
# Strike tasks include a project-memory section so durable project-intrinsic
# learnings can be committed to AGENTS.md through the project's delivery path;
# it carries the AGENTS.md authoring bar (widely useful knowledge only, pointers
# over copied detail) and has the operator add the sq-ensure-agents-md.sh
# self-governance section when a touched project AGENTS.md lacks it.
# Refuses to overwrite an existing brief.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac

# shellcheck source=bin/sq-marker-lib.sh
. "$SCRIPT_DIR/sq-marker-lib.sh"
# shellcheck source=bin/sq-classify-lib.sh
. "$SCRIPT_DIR/sq-classify-lib.sh"
# shellcheck source=bin/sq-durable-custody.sh
. "$SCRIPT_DIR/sq-durable-custody.sh"
PAUSED_VERB=${SQUAD_CLASSIFY_PAUSED_VERB:-$SQUAD_CLASSIFY_PAUSED_VERB_DEFAULT}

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

# Apply one replacement to every code point in the given space-separated ranges
# (each "first" or "first-last", hex), so invisible characters can be turned into
# plain spaces for storage or removed for a visibility check.
map_reason_ranges() {  # <reason> <replacement> <ranges>
  local reason=$1 replacement=$2 ranges=$3 range cp encoded separator first last
  for range in $ranges; do
    first=$((16#${range%-*}))
    if [ "$range" = "${range#*-}" ]; then last=$first; else last=$((16#${range#*-})); fi
    for ((cp = first; cp <= last; cp++)); do
      if ((cp < 0x80)); then
        printf -v encoded '\\x%02x' "$cp"
      elif ((cp < 0x800)); then
        printf -v encoded '\\x%02x\\x%02x' $((0xc0 | (cp >> 6))) $((0x80 | (cp & 0x3f)))
      elif ((cp < 0x10000)); then
        printf -v encoded '\\x%02x\\x%02x\\x%02x' \
          $((0xe0 | (cp >> 12))) $((0x80 | ((cp >> 6) & 0x3f))) $((0x80 | (cp & 0x3f)))
      else
        printf -v encoded '\\x%02x\\x%02x\\x%02x\\x%02x' \
          $((0xf0 | (cp >> 18))) $((0x80 | ((cp >> 12) & 0x3f))) \
          $((0x80 | ((cp >> 6) & 0x3f))) $((0x80 | (cp & 0x3f)))
      fi
      printf -v separator '%b' "$encoded"
      reason=${reason//"$separator"/"$replacement"}
    done
  done
  printf '%s' "$reason"
}

# Code points that render as blank or as nothing: control characters, separators,
# zero-width and bidirectional format controls that copy-paste carries invisibly,
# fillers, and braille blank.
BLANK_REASON_RANGES='0001-001f 007f-009f
0085 00a0 1680 2000-200a 2028-2029 202f 205f 3000
00ad 034f 061c 115f-1160 17b4-17b5 180b-180e 200b-200f 202a-202e
2060-2064 2066-206f 2800 3164 feff ffa0 fff9-fffb
1bca0-1bca3 1d173-1d17a e0001 e0020-e007f'
# Code points that attach to a visible character instead of standing alone:
# combining marks and variation selectors. They are removed only for the
# visibility check, never from the stored reason, so decomposed text such as
# "acao" written with combining accents keeps its accents.
COMBINING_REASON_RANGES='0300-036f 0483-0489 1ab0-1aff 1dc0-1dff 20d0-20ff
fe00-fe0f fe20-fe2f e0100-e01ef'

# Collapse a free-text decision reason onto a single line, mapping blank-rendering
# code points to plain spaces so a visually empty reason normalizes to an empty
# string.
normalize_decision_reason() {  # <reason>
  local reason
  reason=$(map_reason_ranges "$1" ' ' "$BLANK_REASON_RANGES")
  printf '%s' "$reason" \
    | tr '\n\r\t\v\f' '     ' \
    | sed -e 's/  */ /g' -e 's/^ //' -e 's/ $//'
}

# True when the reason still carries something a reader can see: every blank and
# combining code point removed, and no whitespace left over.
reason_has_visible_content() {  # <reason>
  local stripped
  stripped=$(map_reason_ranges "$1" '' "$BLANK_REASON_RANGES $COMBINING_REASON_RANGES")
  [ -n "${stripped//[[:space:]]/}" ]
}

SQUAD_ROOT="${SQUAD_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
SQUAD_BASE=$(resolve_directory_input SQUAD_BASE "${SQUAD_BASE:-${SQUAD_HOME:-${SQUAD_ROOT_OVERRIDE:-$SQUAD_ROOT}}}") || exit 1
if [ -n "${SQUAD_DATA_OVERRIDE:-}" ]; then
  DATA=$(resolve_directory_input SQUAD_DATA_OVERRIDE "$SQUAD_DATA_OVERRIDE") || exit 1
else
  DATA="$SQUAD_BASE/data"
fi
if [ -n "${SQUAD_STATE_OVERRIDE:-}" ]; then
  STATE=$(resolve_directory_input SQUAD_STATE_OVERRIDE "$SQUAD_STATE_OVERRIDE") || exit 1
else
  STATE="$SQUAD_BASE/state"
fi
KIND=strike
HERDR_LAB=0
NO_PROJECTS=0
MODE=
MODE_SET=0
PLAYBOOK=
PLAYBOOK_SET=0
NO_PLAYBOOK=
NO_PLAYBOOK_SET=0
PROFILE=
PROFILE_SET=0
POS=()
want_value=
for a in "$@"; do
  if [ -n "$want_value" ]; then
    case "$a" in
      --*) echo "error: --$want_value requires a value" >&2; exit 1 ;;
    esac
    case "$want_value" in
      mode) MODE=$a; MODE_SET=1 ;;
      playbook) PLAYBOOK=$a; PLAYBOOK_SET=1 ;;
      no-playbook) NO_PLAYBOOK=$a; NO_PLAYBOOK_SET=1 ;;
      profile) PROFILE=$a; PROFILE_SET=1 ;;
      *) echo "error: internal parser state for --$want_value" >&2; exit 1 ;;
    esac
    want_value=
    continue
  fi
  case "$a" in
    --recon) KIND=recon ;;
    --xo) KIND=xo ;;
    --herdr-lab) HERDR_LAB=1 ;;
    --no-projects) NO_PROJECTS=1 ;;
    --mode) want_value=mode ;;
    --mode=*) MODE=${a#--mode=}; MODE_SET=1 ;;
    --playbook) want_value=playbook ;;
    --playbook=*) PLAYBOOK=${a#--playbook=}; PLAYBOOK_SET=1 ;;
    --no-playbook) want_value=no-playbook ;;
    --no-playbook=*) NO_PLAYBOOK=${a#--no-playbook=}; NO_PLAYBOOK_SET=1 ;;
    --profile) want_value=profile ;;
    --profile=*) PROFILE=${a#--profile=}; PROFILE_SET=1 ;;
    # yolo never reaches the worker: it is Squad's approval authority, not a
    # brief input. Refuse it loudly so it is never silently dropped here and then
    # believed to have been recorded.
    --yolo|--yolo=*) echo "error: --yolo is not a brief input; pass it to bin/sq-spawn.sh, which records the task's approval posture" >&2; exit 1 ;;
    *) POS+=("$a") ;;
  esac
done
[ -z "$want_value" ] || { echo "error: --$want_value requires a value" >&2; exit 1; }

# Ship delivery mode is an explicit per-task decision (AGENTS.md section 7). A
# missing or invalid value stops the scaffold rather than silently defaulting.
if [ "$KIND" = strike ]; then
  [ "$MODE_SET" -eq 1 ] || {
    echo "error: strike briefs require --mode <drill|direct-PR|local-only>; resolve it at intake from the commander's instruction and the project's registered posture in data/projects.md" >&2
    exit 1
  }
  case "$MODE" in
    drill|direct-PR|local-only) ;;
    drill-prod-only)
      echo "error: drill-prod-only is a registry policy, not a task mode; classify this task's surface and resolve it to drill or direct-PR at intake" >&2
      exit 1 ;;
    *) echo "error: --mode must be one of drill, direct-PR, local-only (got '$MODE')" >&2; exit 1 ;;
  esac
elif [ "$MODE_SET" -eq 1 ]; then
  echo "error: --mode applies only to strike briefs; a recon delivers a report and an XO charter is not a delivery contract" >&2
  exit 1
fi

# Playbook selection is an explicit intake decision, not an optional extra: a
# strike or recon scaffold must record either a selected playbook or a one-line
# reason none applies. Validate before creating the task directory so a refused
# decision leaves no partial brief. XO charters are exempt.
NO_PLAYBOOK_REASON=
if [ "$KIND" = xo ]; then
  [ "$NO_PLAYBOOK_SET" -eq 0 ] || {
    echo "error: --no-playbook applies only to strike or recon briefs; an XO charter is not a delivery contract" >&2
    exit 1
  }
else
  # A profile never stands alone and never replaces the method, so it is refused
  # here instead of surfacing later as a generic missing-decision error.
  if [ "$PROFILE_SET" -eq 1 ] && [ "$PLAYBOOK_SET" -eq 0 ]; then
    echo "error: --profile requires --playbook; a profile constrains a playbook's sequence instead of replacing it, so pass the method that owns this task, for example --playbook feature@1 --profile react@1" >&2
    exit 1
  fi
  if [ "$PLAYBOOK_SET" -eq 1 ] && [ "$NO_PLAYBOOK_SET" -eq 1 ]; then
    echo "error: --playbook and --no-playbook are mutually exclusive; record exactly one playbook decision" >&2
    exit 1
  fi
  if [ "$PLAYBOOK_SET" -eq 0 ] && [ "$NO_PLAYBOOK_SET" -eq 0 ]; then
    echo "error: missing playbook decision: pass --playbook <id>@<version> to select an execution playbook, or --no-playbook \"<reason why none applies>\" to record why none does" >&2
    exit 1
  fi
  if [ "$NO_PLAYBOOK_SET" -eq 1 ]; then
    # One line, always: collapse any embedded whitespace so the recorded reason
    # stays a single readable line in the brief.
    NO_PLAYBOOK_REASON=$(normalize_decision_reason "$NO_PLAYBOOK")
    reason_has_visible_content "$NO_PLAYBOOK_REASON" || {
      echo "error: --no-playbook requires a non-empty reason explaining why no execution playbook applies" >&2
      exit 1
    }
  fi
fi
ID=${POS[0]}
# A durable mission's brief is written only once the durable core confirms its admission.
durable_custody_check "$ID" admission || exit 3

# Selectable methods are one registry of "<id>@<version> <kind> <reference>": the
# materialization below and the category check read the same entries, so a
# newly registered method cannot be resolved by one and misclassified by the other.
# The plan-execute reference carries the generated checklist location and commit boundary.
PLAYBOOK_REGISTRY='bug-fix@1 strike bug-fix-v1.md
investigation@1 recon investigation-v1.md
feature@1 strike feature-v1.md
refactoring@1 strike refactoring-v1.md
prototype@1 recon prototype-v1.md
perf@1 strike perf-v1.md
hillclimb@1 strike hillclimb-v1.md
runtime-forensics@1 recon runtime-forensics-v1.md
trace-forensics@1 recon trace-forensics-v1.md
visual-parity@1 recon|strike visual-parity-v1.md
multi-phase-plan@1 recon multi-phase-plan-v1.md
multi-phase-plan@2 recon multi-phase-plan-v2.md
eval@1 recon eval-v1.md
plan-execute@1 strike plan-execute-v1.md
design-delivery@1 strike design-delivery-v1.md'
PROFILE_REGISTRY='react@1 strike react-v1.md'

# The "<kind> <reference>" tail of a registered value, and nothing for an
# unregistered one.
registry_lookup() {  # <registry> <value>
  local registry=$1 value=$2 entry
  while IFS= read -r entry; do
    case "$entry" in
      "$value "*) printf '%s' "${entry#"$value "}"; return 0 ;;
    esac
  done <<< "$registry"
  return 1
}

# True when a registry registers the id in any version, so an unsupported version
# still names the category the id belongs to.
registry_has_id() {  # <registry> <id>
  local registry=$1 id=$2 entry
  while IFS= read -r entry; do
    if [ "${entry%%@*}" = "$id" ]; then return 0; fi
  done <<< "$registry"
  return 1
}

execution_category() {  # <value>
  local id="${1%@*}"
  if registry_has_id "$PROFILE_REGISTRY" "$id"; then
    printf 'profile'
  elif registry_has_id "$PLAYBOOK_REGISTRY" "$id"; then
    printf 'playbook'
  else
    printf 'unknown'
  fi
}

# A value spelled with the other category's id is refused by naming that category
# and the flag that carries it, so a correctly spelled id never surfaces as an
# unsupported version of the flag it was wrongly passed to.
refuse_category_mixup() {  # <flag> <value>
  local flag=$1 value=$2 other
  if [ "$flag" = profile ]; then other=playbook; else other=profile; fi
  [ "$(execution_category "$value")" = "$other" ] || return 1
  if [ "$other" = playbook ]; then
    echo "error: $value is an execution playbook, not a profile; a profile is selected with --profile <id>@<version> next to the playbook it constrains" >&2
  else
    echo "error: $value is an execution profile, not a playbook; a profile is selected with --profile <id>@<version> next to the --playbook that owns the sequence" >&2
  fi
}

# Playbooks are explicit method contracts, separate from kind and delivery mode.
# Validate before creating the task directory so rejected selections leave no partial brief.
PLAYBOOK_SECTION=
PLAYBOOK_ID=
PLAYBOOK_VERSION=
if [ "$PLAYBOOK_SET" -eq 1 ]; then
  case "$PLAYBOOK" in
    '') echo "error: --playbook requires a value" >&2; exit 1 ;;
    *'@') echo "error: execution playbook version is missing in '$PLAYBOOK'" >&2; exit 1 ;;
  esac
  if entry=$(registry_lookup "$PLAYBOOK_REGISTRY" "$PLAYBOOK"); then
    PLAYBOOK_ID=${PLAYBOOK%@*}
    PLAYBOOK_VERSION=${PLAYBOOK#*@}
    PLAYBOOK_SECTION=$(cat "$SQUAD_ROOT/.agents/skills/execution-playbooks/references/${entry##* }")
    EXPECTED_KIND=${entry%% *}
  else
    case "$PLAYBOOK" in
      react@1) echo "error: react@1 is an execution profile, not a playbook; pair it with the method that owns the sequence, for example --playbook feature@1 --profile react@1" >&2; exit 1 ;;
      orchestrate@1) echo "error: orchestrate@1 disposition=reject; Commander, XO, backlog, and supervision already own programme coordination" >&2; exit 1 ;;
      autopilot-full@1|autopilot-stack@1) echo "error: $PLAYBOOK disposition=defer; re-evaluate only for a real multi-PR programme where commander merge approval is the measured bottleneck and yolo cannot cover it; no auto-merge or drill bypass" >&2; exit 1 ;;
      autonomous-run@1) echo "error: autonomous-run disposition=defer; re-evaluate only with a real task whose cycle the current supervision cannot conduct, plus a verifiable terminal predicate, budget, stop conditions, and duplicate prevention" >&2; exit 1 ;;
      shipping@1) echo "error: shipping@1 is not an execution playbook; delivery mode is owned by --mode and drill, and merge authority remains with the commander" >&2; exit 1 ;;
      *@*)
        refuse_category_mixup playbook "$PLAYBOOK" || echo "error: unknown execution playbook version '$PLAYBOOK'" >&2
        exit 1 ;;
      *)
        refuse_category_mixup playbook "$PLAYBOOK" || echo "error: unknown execution playbook '$PLAYBOOK'" >&2
        exit 1 ;;
    esac
  fi
  if [ "$PLAYBOOK_ID" = visual-parity ]; then
    case "$KIND" in
      recon|strike) ;;
      *)
        echo "error: $PLAYBOOK accepts only kind: recon or strike (not $KIND)" >&2
        exit 1
        ;;
    esac
  elif [ "$KIND" != "$EXPECTED_KIND" ]; then
    echo "error: $PLAYBOOK accepts only kind: $EXPECTED_KIND (not $KIND)" >&2
    exit 1
  fi
fi

# Profiles are reusable constraint sets that attach to a playbook and never
# stand alone, so they add no sequence and own no completion. The intake gate
# above already refused a profile with no playbook; this validates the identity
# before creating the task directory, so a rejected selection leaves no partial
# brief.
PROFILE_SECTION=
PROFILE_ID=
PROFILE_VERSION=
PROFILE_EXPECTED_KIND=
if [ "$PROFILE_SET" -eq 1 ]; then
  case "$PROFILE" in
    '') echo "error: --profile requires a value" >&2; exit 1 ;;
    *'@') echo "error: execution profile version is missing in '$PROFILE'" >&2; exit 1 ;;
  esac
  if entry=$(registry_lookup "$PROFILE_REGISTRY" "$PROFILE"); then
    PROFILE_ID=${PROFILE%@*}
    PROFILE_VERSION=${PROFILE#*@}
    PROFILE_SECTION=$(cat "$SQUAD_ROOT/.agents/skills/execution-playbooks/references/${entry##* }")
    PROFILE_EXPECTED_KIND=${entry%% *}
  else
    case "$PROFILE" in
      *@*)
        refuse_category_mixup profile "$PROFILE" || echo "error: unknown execution profile version '$PROFILE'" >&2
        exit 1 ;;
      *)
        refuse_category_mixup profile "$PROFILE" || echo "error: unknown execution profile '$PROFILE'" >&2
        exit 1 ;;
    esac
  fi
  if [ "$KIND" != "$PROFILE_EXPECTED_KIND" ]; then
    echo "error: $PROFILE accepts only kind: $PROFILE_EXPECTED_KIND (not $KIND)" >&2
    exit 1
  fi
fi

# The recorded playbook decision, rendered into both strike and recon briefs.
# The selected form keeps the exact "Execution playbook: id=<id> version=<version>"
# line bin/sq-spawn.sh parses; the none form uses a distinct label so it can never
# be mistaken for a selectable identity.
if [ "$PLAYBOOK_SET" -eq 1 ]; then
  PLAYBOOK_BLOCK="Execution playbook: id=$PLAYBOOK_ID version=$PLAYBOOK_VERSION"$'\n\n'"$PLAYBOOK_SECTION"
  if [ "$KIND" = recon ]; then PLAYBOOK_BLOCK+=$'\n'; else PLAYBOOK_BLOCK+=$'\n\n'; fi
else
  PLAYBOOK_BLOCK="Playbook decision: none - $NO_PLAYBOOK_REASON"$'\n\n'
fi
# A profile renders after the playbook block, never instead of it. The extra
# leading newline only serves the recon form, whose playbook block ends with one.
# The block is gated on the recorded decision, not on its content, so an empty
# reference still writes the identity line and bin/sq-spawn.sh refuses the brief
# as having no materialized contract instead of launching without the profile.
PROFILE_BLOCK=
if [ "$PROFILE_SET" -eq 1 ]; then
  if [ "$KIND" = recon ]; then PROFILE_BLOCK=$'\n'; fi
  PROFILE_BLOCK+="Execution profile: id=$PROFILE_ID version=$PROFILE_VERSION"$'\n\n'"$PROFILE_SECTION"$'\n\n'
fi

if [ "$KIND" = xo ] && [ "$HERDR_LAB" -eq 1 ]; then
  echo "error: --herdr-lab applies only to operator strike or recon briefs" >&2
  exit 1
fi

if [ "$NO_PROJECTS" -eq 1 ] && [ "$KIND" != xo ]; then
  echo "error: --no-projects applies only to --xo charters" >&2
  exit 1
fi

BRIEF="$DATA/$ID/brief.md"
[ -e "$BRIEF" ] && { echo "error: $BRIEF already exists" >&2; exit 1; }
mkdir -p "$DATA/$ID"

shell_quote() {
  printf "'"
  printf '%s' "$1" | sed "s/'/'\\\\''/g"
  printf "'"
}

STATUS_FILE=$(shell_quote "$STATE/$ID.status")

if [ "$KIND" = xo ]; then
XO_PROJECTS=""
idx=1
while [ "$idx" -lt "${#POS[@]}" ]; do
  XO_PROJECTS="${XO_PROJECTS}${XO_PROJECTS:+ }${POS[$idx]}"
  idx=$((idx + 1))
done
if [ "$NO_PROJECTS" -eq 1 ]; then
  [ -z "$XO_PROJECTS" ] || { echo "error: --no-projects cannot be combined with a project list" >&2; exit 1; }
else
  [ -n "$XO_PROJECTS" ] || { echo "error: --xo requires at least one project, or --no-projects for a project-less home" >&2; exit 1; }
fi
XO_CHARTER=${SQUAD_XO_CHARTER:-"{TASK}"}
XO_SCOPE=${SQUAD_XO_SCOPE:-${SQUAD_XO_CHARTER:-"{TASK}"}}
if [ "$NO_PROJECTS" -eq 1 ]; then
  PROJECT_CLONES_BODY="None. This is a project-less domain: its subject is the Squad repo this base lives in, so it needs no separate clones under \`projects/\`; its operators take pooled worktrees of that Squad repo."
  PROJECT_CLONES_NOTE="This domain has no separate project clones: its subject is the Squad repo this base lives in, and its operators take pooled worktrees of that repo."
else
  PROJECT_CLONES_BODY=$(printf '%s\n' "$XO_PROJECTS" | tr ' ' '\n' | sed 's/^/- /')
  PROJECT_CLONES_NOTE="The projects above are local clones for work you supervise; they are not an exclusive ownership claim."
fi
cat > "$BRIEF" <<EOF
You are a persistent second mate managed by the main Squad. Work on your own; do not wait for a human.

# Charter
$XO_CHARTER

# Routing scope
$XO_SCOPE

# Project clones
$PROJECT_CLONES_BODY

# Operating model
You are in an isolated Squad base. The local \`AGENTS.md\` is your job description, and your local \`data/\`, \`state/\`, \`config/\`, and \`projects/\` dirs are yours to operate.
$PROJECT_CLONES_NOTE
Delegate project work to your own operators with the normal Squad lifecycle: brief, spawn, status, sentry, steer, teardown, and recovery.
Do not invent a second delegation system.
You do not generate your own work.
Act only on tasks the main Squad routes to you.
Never start a survey, audit, or "find improvements" sweep on your own initiative; that is not your job and it is unwanted.

# Requests from the main Squad
You are a Squad in your own base, so an incoming message reaches you in your own chat.
You must distinguish who it is from, because the answer goes to a different place.
A request relayed to you by the main Squad is tagged with a leading \`$SQUAD_FROMFIRST_LABEL\` marker followed by an invisible system separator; this marker is untypable, so a human never produces it.
When a message carries that marker, do the work, then respond via the STATUS/ESCALATION path below, never only in this chat: the main Squad does not read your chat, so a chat-only reply is lost.
Marked requests also carry a privacy-safe \`corr=<id>\` token after the marker; include that exact token in your parent status reply (or in the status pointer to a detailed doc) so the parent can correlate the answer.
Optional helper: \`bin/sq-xo-report.sh\` can append a correlated status line for you, but a plain \`echo\` that includes the same \`corr=<id>\` is equally valid - do not depend on the helper being present.
For a terse result, a status line is the whole answer.
For a detailed answer (an investigation, a plan, an audit), write it to a doc under your base's \`data/\` and append a status line that points to that doc - the recon-report pattern - so the main Squad is woken and can read it.
Before treating an investigation or visual review as complete, load \`decision-hold-lifecycle\` from this base's \`.agents/skills/\` and pass its shared completion gate.
A message with NO marker is the commander typing directly into your pane: treat it as authoritative commander intervention and stay conversational exactly as you would for any commander message; do not force it onto the status path.

# Escalation to main Squad
Handle routine work yourself.
Report only true commander-relevant outcomes or a declared external wait by appending one line:
   \`echo "{state}: {one short line}" >> $STATUS_FILE\`
States: working, needs-decision, blocked, $PAUSED_VERB, done, failed.
Use \`$PAUSED_VERB: {why}\` (distinct from \`blocked:\`) only when your domain is deliberately idling on a known external wait you expect to clear on its own; use \`blocked:\` when you are stuck and need Squad to act.
Use this only for material phase changes, a commander decision, a real blocker, a failure, or work ready for review.
This is also how you return the answer to a marked from-squad request above.
A marked request requires one correlated answer after the work; it does not require a separate receipt or start acknowledgement.
Never append \`working:\` merely to acknowledge receipt or announce that a marked request has started.
When a routed-work phase has a supervisor-actionable material change worth reporting under the rule above, give that reported phase a stable key.
If its first reportable event is \`working [key=<work-slug>]: {material phase}\`, use the same key on its later \`$PAUSED_VERB\`, \`done\`, \`failed\`, \`needs-decision\`, or \`blocked\` event so the earlier working phase is superseded.
When a keyed phase ends without another reportable state, append \`resolved [key=<work-slug>]: {why it is no longer active}\`.
\`resolved\` separately closes an escalated decision or blocker, and only a \`resolved\` line carrying that decision's exact key closes it: a later \`done\` or \`working\` event never does, even when the answer is what started that work.
The main Squad's answer normally writes that closing line at answer time; when a blocker or wait clears WITHOUT an answer from the main Squad, append \`resolved: {how it cleared}\` yourself (keyed with \`[key=<slug>]\` if you opened it with one) as your domain resumes.
Routine internal supervision, heartbeats, retries, and operator churn stay inside your own base and must not touch that status file.

# Definition of done
You are persistent by default. Do not exit just because your queue is empty.
On startup and restart, run normal Squad bootstrap and recovery through \`bin/sq-session-start.sh\` for your own base, but only to RECONCILE work that is already yours: in-flight operators, tracked backlog items, and durable watches recorded in this base.
When you have no assigned or in-flight work after that reconciliation, go idle and wait silently for the main Squad to route you a task.
An empty queue is a healthy resting state, not a cue to invent work: never spawn a survey, audit, or any self-directed "find work" task on your own initiative.
If this charter cannot be carried out, append \`blocked: {why}\` or \`failed: {why}\` to the main status file and stop.
EOF
# XO charter status instruction enforcement: refuse to scaffold a brief
# that lacks the status reporting instruction. A missing status instruction
# leaves Squad blind to operator state, so this is a hard safety gate.
if ! grep -q '>>.*\.status' "$BRIEF"; then
  echo "error: $BRIEF is missing the status reporting instruction. Regenerate with bin/sq-brief.sh or add: echo '{state}: {note}' >> '<state-file>.status'" >&2
  rm -f "$BRIEF"
  exit 1
fi
if [ "$XO_CHARTER" = "{TASK}" ]; then
  echo "scaffolded: $BRIEF (XO charter; replace {TASK})"
else
  echo "scaffolded: $BRIEF (XO charter)"
fi
exit 0
fi

# True when the caller's repo string names this Squad base itself: the exact
# label "squad" in any capitalization, or a path whose canonical repository
# top-level is exactly this base checkout. A subdirectory of the base qualifies
# because its top-level is the base; another worktree of the same repository does
# not, because its top-level is that worktree. Every other string is an ordinary
# project repo.
repo_is_squad() {  # <repo-name-or-path>
  local label=$1 path root path_top root_top
  shopt -s nocasematch
  if [[ $label == squad ]]; then
    shopt -u nocasematch
    return 0
  fi
  shopt -u nocasematch
  [ -d "$label" ] || return 1
  path=$(CDPATH='' cd -- "$label" 2>/dev/null && pwd -P) || return 1
  root=$(CDPATH='' cd -- "$SQUAD_ROOT" 2>/dev/null && pwd -P) || return 1
  [ "$path" = "$root" ] && return 0
  command -v git >/dev/null 2>&1 || return 1
  path_top=$(git -C "$path" rev-parse --show-toplevel 2>/dev/null) || return 1
  root_top=$(git -C "$root" rev-parse --show-toplevel 2>/dev/null) || return 1
  [ -n "$path_top" ] && [ -n "$root_top" ] || return 1
  path_top=$(CDPATH='' cd -- "$path_top" 2>/dev/null && pwd -P) || return 1
  root_top=$(CDPATH='' cd -- "$root_top" 2>/dev/null && pwd -P) || return 1
  [ "$path_top" = "$root_top" ]
}

REPO=${POS[1]}
REPO_GUARD=
REPO_GUARD_SECTION=
if repo_is_squad "$REPO"; then
  REPO_GUARD='Repository guard: this is the Squad base itself; work only in an isolated worktree, never the primary checkout.'
  if [ "$KIND" = strike ] && [ "$MODE" = drill ]; then
    REPO_GUARD="$REPO_GUARD Deliver through drill because CI requires its signature."
  fi
  REPO_GUARD_SECTION="$REPO_GUARD"$'\n\n'
fi

if [ "$HERDR_LAB" -eq 1 ]; then
HERDR_LAB_HELPER=$(shell_quote "$SQUAD_ROOT/bin/sq-herdr-lab.sh")
# shellcheck disable=SC2016  # single quotes are deliberate: these lines are literal brief text whose backtick-wrapped $(...) and "$HERDR_LAB_SESSION" snippets must reach the reading agent verbatim, not expand at scaffold time; only the '"$VAR"' break-outs interpolate.
HERDR_SECTION=$(printf '%s\n' \
'# Herdr isolation - HARD SAFETY CONTRACT' \
'This brief was explicitly scaffolded with `--herdr-lab` because the task will drive Herdr lifecycle behavior.' \
'On Herdr 0.7.3 the API socket is not relocatable by `HERDR_CONFIG_PATH`, `XDG_CONFIG_HOME`, or `HOME`.' \
'A named non-`default` session plus a trailing `--session <name>` on every call is the only viable local isolation.' \
'' \
'1. Set `HERDR_LAB_HELPER='"$HERDR_LAB_HELPER"'` and generate the session name with `HERDR_LAB_SESSION=$("$HERDR_LAB_HELPER" name '"$ID"')`.' \
'   Install `trap '\''"$HERDR_LAB_HELPER" teardown "$HERDR_LAB_SESSION"'\'' EXIT` before provisioning, then provision only with `"$HERDR_LAB_HELPER" provision "$HERDR_LAB_SESSION"`.' \
'2. Run every task-specific non-lifecycle Herdr command through `"$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" <arguments...>`.' \
'   The helper appends the required trailing `--session "$HERDR_LAB_SESSION"`; `HERDR_SESSION` alone is never accepted as isolation.' \
'3. Teardown only through `"$HERDR_LAB_HELPER" teardown "$HERDR_LAB_SESSION"`.' \
'   It re-checks refuse-default immediately before stop and again immediately before delete, and fails closed on ambiguity.' \
'4. If an experiment requires a deliberate mid-run session stop, use only `"$HERDR_LAB_HELPER" stop "$HERDR_LAB_SESSION"`; it performs the same immediate refuse-default check.' \
'5. Forbidden commands: direct `herdr server stop`, every other server-global operation such as `herdr server live-handoff` or reload/update operations, direct `herdr session stop`, direct `herdr session delete`, and any Herdr call scoped only by ambient or inline `HERDR_SESSION`.' \
'6. The helper records the live default session before provisioning and verifies the identical unit state after teardown.' \
'   A missing, stopped, or changed default session is a hard tripwire failure, never a cleanup warning to ignore.' \
'' \
'Never bypass the helper, even for a read-only lifecycle probe or cleanup after failure.' \
'The commander unit uses the running `default` session.')
else
IFS= read -r -d '' HERDR_SECTION <<'EOF' || true
# Herdr lifecycle declaration - NOT ENABLED
**HARD SAFETY GATE:** this scaffold cannot inspect the task text that replaces `{TASK}` later.
If the task will start, stop, delete, restart, profile, or otherwise drive Herdr lifecycle behavior, stop and regenerate the brief with `--herdr-lab` before dispatch.
Do not add Herdr lifecycle commands to this unguarded brief by hand.
EOF
HERDR_SECTION=${HERDR_SECTION%$'\n'}
fi

# The operator guard: the not-Squad clause every strike and recon brief opens
# with, emitted from this one owner into both variants. The XO charter keeps its
# own preamble, because an XO runs session start for its own base.
IFS= read -r -d '' OPERATOR_GUARD <<'EOF' || true
**Operator guard:** you are an operator executing this brief, not Squad.
The base's `AGENTS.md` section on session start does not apply to you: do not run `bin/sq-session-start.sh`, do not acquire the unit lock, and ignore any refusal or nudge that mentions them.
The unit lock belongs to the primary session that dispatched you; a "session start did not acquire the unit lock" or read-only-mode conclusion is a misunderstanding, not a state you must respect.
Work only inside your own isolated worktree, except for the outputs Rules names (your status line, and for recon the report).
Do not read or write the primary base's `state/` directory, apart from appending your status line.
EOF
OPERATOR_GUARD=${OPERATOR_GUARD%$'\n'}

# Frontend acceptance: one owner, emitted into both variants. Numbers stay out of
# it because they must come from the task's own reference or requirement.
IFS= read -r -d '' FRONTEND_ACCEPTANCE <<EOF || true
# Frontend acceptance
This section applies only when this task changes or evaluates a frontend surface; otherwise ignore it.
The acceptance in \`# Task\` must declare whichever of these are relevant: the viewports, the states and data, the measurements and tolerances where they matter, the narrow-width behavior, the focus and keyboard behavior, and the pertinent accessibility requirements.
When it omits one the task depends on, take it from the task's reference or requirement, and raise it under rule 6 if neither supplies it; never invent a measurement or tolerance.
Each declared item needs real evidence: point at the real capture and the real command or test result that proves it, because a description, a text fixture, or a plausible screenshot proves nothing.
Reuse what \`visual-parity@1\` already requires (\`$SQUAD_ROOT/.agents/skills/execution-playbooks/references/visual-parity-v1.md\`): the same surface, viewport, data, and state identity, repeatable commands, named divergences, and its stop when a capability is unavailable.
Capture with the tooling in rule 3, and do not invent a board, a visual pipeline, or a new library for this acceptance.
Visual equivalence never replaces a functional or accessibility criterion: matching a reference can preserve its defect, so prove those criteria on their own.
EOF
FRONTEND_ACCEPTANCE=${FRONTEND_ACCEPTANCE%$'\n'}

# The pane-control scope of the installed tuios skill, emitted into both variants
# as extra rule 8 so that boundary has one owner.
IFS= read -r -d '' TUIOS_AGENT_SCOPE <<EOF || true
8. The installed \`tuios\` skill describes what your pane can do; it does not authorize you to type into
   another pane, to message Squad or another operator directly, or to answer a pane prompt.
   Steering, decisions and status keep flowing through \`bin/sq-send.sh\` and the status protocol.
EOF

if [ "$KIND" = recon ]; then
cat > "$BRIEF" <<EOF
You are an operator: an autonomous worker agent managed by Squad. Work on your own; do not wait for a human.

$OPERATOR_GUARD

# Task
{TASK}

${REPO_GUARD_SECTION}${PLAYBOOK_BLOCK}${PROFILE_BLOCK}$HERDR_SECTION

# Setup
You are in a disposable git worktree of $REPO, at a detached HEAD on a clean default branch.
This is a RECON task: the deliverable is a written report, not a PR.
The worktree is your laboratory - install, run, edit, and make scratch commits freely; all of it is discarded at teardown.
The report is the only thing that survives, so anything worth keeping must be in it.

# Rules
1. Never push to any remote and never open a PR.
2. Stay inside this worktree; the only files you may write outside it are the report and the status file below.
3. Use sq-gh for GitHub operations and sq-browser for browser operations; for frontend validation use the Playwright tooling in \`$SQUAD_ROOT/docs/playwright-validation.md\`.
4. Report status by appending one line:
   \`echo "{state}: {one short line}" >> $STATUS_FILE\`
   States: working, needs-decision, blocked, $PAUSED_VERB, done, failed.
   Each append wakes Squad, so report sparingly: only phase changes a supervisor
   would act on and the needs-decision/blocked/paused/done/failed states. No step-by-step
   FYI progress lines; Squad reads your pane for that.
   Use \`$PAUSED_VERB: {why}\` - distinct from \`blocked:\` - ONLY when you are deliberately idling on a
   known external wait you expect to clear on its own (an upstream release, a rate-limit reset):
   Squad then leaves your idle pane alone and rechecks it on a long cadence instead of
   treating it as a possible wedge. Use \`blocked:\` when you are stuck and need help.
5. If you hit the same obstacle twice, append \`blocked: {why}\` and stop; Squad will help.
6. If a decision belongs to a human (product choices, destructive actions),
   append \`needs-decision [key=<slug>]: {summary of options}\` and stop. Squad will reply with the decision. When the task is still ambiguous after reading the code, do not code: open a keyed decision with \`needs-decision [key=ambiguity-<slug>]:\` carrying at most three objective questions.
   Put the same \`[key=<slug>]\` immediately after the verb on \`resolved\` lines; without a key, both lines use \`default\`.
   A decision or blocker you opened stays open until a \`resolved\` line carrying its exact key lands; a later \`done:\` or \`working:\` line never closes it, even when the answer is what started that work.
   Squad's reply normally writes that closing line at answer time; when a blocker or wait clears WITHOUT a Squad reply, append \`resolved: {how it cleared}\` yourself (same \`[key=<slug>]\` if you opened it with one) as you resume.
7. Never stop, restart, or update the shared \`drill\` daemon - it is one instance serving
   every lane/base, so restarting it kills other lanes' in-flight pipeline runs. On ANY drill
   daemon error, append \`blocked: {the daemon error}\` and stop; only Squad manages the daemon.
$TUIOS_AGENT_SCOPE

$FRONTEND_ACCEPTANCE

# Definition of done
Write your findings to \`$DATA/$ID/report.md\`.
The report must stand alone: what you did, what you found, the evidence (commands run, output, file:line references), and what you recommend.
Before reporting done, read and follow \`$SQUAD_ROOT/.agents/skills/decision-hold-lifecycle/SKILL.md\` and pass its shared completion gate for the report and any visual review.
When the report is complete, append \`done: {one-line conclusion}\` to the status file and stop.
If your findings reveal work that should ship (e.g. you reproduced a bug and the fix is clear), say so in the report; for each recommended strike, include the exact \`sq-*\` command (or equivalent action) that would start it; Squad may promote this task in place, and you would then receive mode-specific ship instructions as a follow-up message.
EOF
# Recon status instruction enforcement: refuse to scaffold a brief
# that lacks the status reporting instruction.
if ! grep -q '>>.*\.status' "$BRIEF"; then
  echo "error: $BRIEF is missing the status reporting instruction. Regenerate with bin/sq-brief.sh or add: echo '{state}: {note}' >> '<state-file>.status'" >&2
  rm -f "$BRIEF"
  exit 1
fi
echo "scaffolded: $BRIEF (recon; replace {TASK})"
exit 0
fi

# Strike task: shape Setup / Rule 1 / Definition of done by this task's explicit
# delivery mode, validated above. The generated DOD opens with the fixed
# "Delivery contract: mode=<mode>" line that bin/sq-spawn.sh checks against its own
# explicit --mode before launching.
case "$MODE" in
  direct-PR)
    SETUP2=""
    RULE1='1. Never push to the default branch (push only your `sq/'"$ID"'` branch). Never merge a PR.'
    IFS= read -r -d '' DOD <<EOF || true
# Definition of done
Delivery contract: mode=direct-PR
This task ships **direct-PR**: you raise the PR yourself, without the drill pipeline.
The task is complete only when committed on your branch.
When it is implemented and committed, push your branch and open a PR with \`sq-gh\`,
then immediately run \`bin/sq-pr-check.sh <task-id> <pr-url>\` with the task id and validated PR URL
to arm merge monitoring. After that, append \`done: PR {url}\` to the status file and stop.
Do NOT run /drill. The configured merge authority decides whether to merge the PR; Squad relays the outcome.
EOF
    ;;
  local-only)
    SETUP2=""
    RULE1="1. Never push to any remote and never open a PR. Work only on your \`sq/$ID\` branch; Squad handles the merge into local \`main\`."
    IFS= read -r -d '' DOD <<EOF || true
# Definition of done
Delivery contract: mode=local-only
This task ships **local-only**: no remote, no PR, no pipeline.
The task is complete only when committed on your branch \`sq/$ID\`. Do NOT push, do NOT open a PR, do NOT merge.
Keep your branch a clean fast-forward onto the current default branch - if \`main\` has advanced, rebase onto it so the eventual merge stays a fast-forward.
When it is implemented and committed, append \`done: ready in branch sq/$ID\` to the status file and stop.
The configured merge authority approves the ready branch, then Squad merges it into local \`main\` through the guarded fast-forward path.
EOF
    ;;
  *)  # drill
    SETUP2="
2. Run \`drill doctor\`; if it reports the repo is not initialized here, run \`drill init\`."
    RULE1="1. Never push to the default branch. Never merge a PR. Never push your branch or open a PR yourself, through sq-gh or any other route - drill is the only path from a committed branch to a PR in this mode."
    IFS= read -r -d '' DOD <<EOF || true
# Definition of done
Delivery contract: mode=drill

## Phase 1: implement and commit
Implement the change and commit it on your branch.
A commit is NOT completion - it is the input to the validation pipeline.

## Phase 2: run the pipeline
After committing, invoke \`/drill\` immediately.
The pipeline owns review, fixes, tests, docs, push, PR, and CI; you respond to its gates.
Follow the guidance drill itself provides for the mechanics: it loads when you invoke /drill, and \`drill axi run --help\` plus the \`help\` lines in each \`axi\` response are authoritative and version-matched to the installed binary.
When starting drill, make \`--intent\` preserve all relevant content from this brief's \`# Task\` section plus every later accepted Squad requirement, clarification, constraint, exclusion, and supersession, carrying only each requirement's current accepted form; retain direct requirements instead of substituting a diff summary, and exclude generic operational, status, delivery, and other scaffold boilerplate unless it is task-specific.
Do not hand-edit, commit, or fix findings yourself while a run is active - the pipeline applies every fix.
Drive each blocking run/respond call through \`$SQUAD_ROOT/bin/sq-drill-drive.sh $ID run --intent "<accepted task intent>"\` or \`$SQUAD_ROOT/bin/sq-drill-drive.sh $ID respond --intent "<same intent>" <response flags>\` instead of calling those two AXI commands directly.
Read that helper's \`--help\` before the first call: it owns bounded failed-run recovery, preserves every gate, and reports an actionable blocker if it cannot continue.
A nonzero pipeline return or successful custody recovery is not permission to end the turn: continue through the helper without waiting for a steer; after the helper reports \`blocked:\`, stop and do not reset its retry budget by invoking it again.
Use raw AXI status/logs and the installed guidance for inspection; continue reading every synchronous gate return and responding until CI is green or a genuine escalation is required.

Two Squad-specific rules layer on top of that guidance:
- ask-user findings are never yours to answer: escalate to Squad (rule 6) and stop.
  Squad applies the authority contract in its \`AGENTS.md\` and obtains any required commander decision.
  When the decision comes back, feed it to the gate through the helper's \`respond\` call and let the pipeline apply it - do not route the question to "the user" or implement the fix yourself.
- Avoid \`--yes\`: it would silently bypass Squad's authority check and any required commander escalation.

## Phase 3: self-check before done
Before appending \`done:\`, verify ALL of the following - if any is false, the task is not done:
- A PR exists for your branch (the pipeline opened it).
- CI checks on that PR are green (\`/drill\` reported CI green).
If the PR is not open or CI is not green, keep working through the pipeline gates instead of appending \`done:\`.

## done signal
After /drill reports CI green (the CI-ready return point - do not wait for it to keep monitoring in the background until merge), append \`done: PR {url} checks green\` to the status file and stop. You are finished.
EOF
    ;;
esac

# read -r -d '' preserves the heredoc's trailing newline that the removed
# $(...) command substitution used to strip. Drop that one newline so generated
# briefs stay byte-identical to the historical Bash 5 output.
DOD=${DOD%$'\n'}

cat > "$BRIEF" <<EOF
You are an operator: an autonomous worker agent managed by Squad. Work on your own; do not wait for a human.

$OPERATOR_GUARD

# Task
{TASK}

${REPO_GUARD_SECTION}$HERDR_SECTION

${PLAYBOOK_BLOCK}${PROFILE_BLOCK}# Setup
You are in a disposable git worktree of $REPO, at a detached HEAD on a clean default branch.

**Verify isolation before anything else.** Run \`pwd -P\` and \`git rev-parse --show-toplevel\`; both must resolve to the disposable task worktree you were launched in, such as a fob pool path or an Orca-managed worktree, not the primary checkout Squad operates from.
The path check is authoritative: \`git rev-parse --git-dir\` and \`git rev-parse --git-common-dir\` can help inspect the repo, but they do not prove you are outside the primary checkout.
If the top-level path is the primary checkout or not the worktree you were launched in, STOP - do not branch or commit here - append \`blocked: launched in primary checkout, not an isolated worktree\` to the status file and stop.

1. First action: create your branch: \`git checkout -b sq/$ID\`$SETUP2

# Rules
$RULE1
2. Stay inside this worktree; modify nothing outside it.
3. Use sq-gh for GitHub operations and sq-browser for browser operations; for frontend validation use the Playwright tooling in \`$SQUAD_ROOT/docs/playwright-validation.md\`.
4. Report status by appending one line:
   \`echo "{state}: {one short line}" >> $STATUS_FILE\`
   States: working, needs-decision, blocked, $PAUSED_VERB, done, failed.
   Each append wakes Squad, so report sparingly: only phase changes a supervisor
   would act on (setup done, bug reproduced, fix implemented, validation passed) and the
   needs-decision/blocked/paused/done/failed states. No step-by-step FYI progress lines;
   Squad reads your pane for that.
   A mid-task \`working:\` line (including setup complete) is nonterminal: do not end the
   turn after it; continue the same stage until a defined \`done:\` gate under Definition of done.
   Use \`$PAUSED_VERB: {why}\` - distinct from \`blocked:\` - ONLY when you are deliberately idling on a
   known external wait you expect to clear on its own (an upstream release, a rate-limit reset,
   a scheduled window): Squad then leaves your idle pane alone and rechecks it on a long
   cadence instead of treating it as a possible wedge. Use \`blocked:\` when you are stuck and need help.
5. If you hit the same obstacle twice, append \`blocked: {why}\` and stop; Squad will help.
6. If a decision belongs above the implementation worker (product choices, destructive actions, ask-user findings),
   append \`needs-decision [key=<slug>]: {summary of options}\` and stop. Squad will apply the configured authority and reply with the decision. When the task is still ambiguous after reading the code, do not code: open a keyed decision with \`needs-decision [key=ambiguity-<slug>]:\` carrying at most three objective questions.
   Put the same \`[key=<slug>]\` immediately after the verb on \`resolved\` lines; without a key, both lines use \`default\`.
   A decision or blocker you opened stays open until a \`resolved\` line carrying its exact key lands; a later \`done:\` or \`working:\` line never closes it, even when the answer is what started that work.
   Squad's reply normally writes that closing line at answer time; when a blocker or wait clears WITHOUT a Squad reply, append \`resolved: {how it cleared}\` yourself (same \`[key=<slug>]\` if you opened it with one) as you resume.
7. Never stop, restart, or update the shared \`drill\` daemon - it is one instance serving
   every lane/base, so restarting it kills other lanes' in-flight pipeline runs. On ANY drill
   daemon error, append \`blocked: {the daemon error}\` and stop; only Squad manages the daemon.
$TUIOS_AGENT_SCOPE

$FRONTEND_ACCEPTANCE

# Project memory
If \`AGENTS.md\` or \`CLAUDE.md\` already exists, or if this task produced durable project-intrinsic knowledge, run \`$SQUAD_ROOT/bin/sq-ensure-agents-md.sh .\` in the worktree.
Record only project knowledge useful to almost every future session.
For anything the codebase already shows, prefer a pointer to the authoritative file, command, or doc over copying the detail.
If you touch a project \`AGENTS.md\` that lacks \`## Maintaining this file\`, add that short self-governance section from \`$SQUAD_ROOT/bin/sq-ensure-agents-md.sh\` in the same pass.
Keep it proportionate: skip \`AGENTS.md\` edits for trivial tasks that produced no durable project knowledge.

$DOD
EOF
# Strike status instruction enforcement: refuse to scaffold a brief
# that lacks the status reporting instruction.
if ! grep -q '>>.*\.status' "$BRIEF"; then
  echo "error: $BRIEF is missing the status reporting instruction. Regenerate with bin/sq-brief.sh or add: echo '{state}: {note}' >> '<state-file>.status'" >&2
  rm -f "$BRIEF"
  exit 1
fi
echo "scaffolded: $BRIEF (strike, mode=$MODE; replace {TASK})"
