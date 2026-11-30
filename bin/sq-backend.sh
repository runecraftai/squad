#!/usr/bin/env bash
# sq-backend.sh - runtime-backend selection, meta helpers, selector resolution,
# and dispatch for Squad's session-provider abstraction.
#
# Design: data/sq-backend-design-d7/report.md ("Backend Interface") and
# data/sq-backend-design-d7/herdr-addendum.md ("Events as the core
# abstraction"). P1 extracted the tmux command sequences that sq-send.sh,
# sq-peek.sh, sq-sentry.sh, sq-spawn.sh, and sq-teardown.sh already ran inline
# into bin/backends/tmux.sh, with those SAME command sequences, so the default
# (tmux) path stays byte-identical. P2 adds bin/backends/herdr.sh, an
# EXPERIMENTAL spawn-capable backend behind `--backend herdr`/`SQUAD_BACKEND=herdr`/
# `config/backend`, and behind runtime auto-detection when Squad itself is
# running inside herdr with no explicit backend setting; see herdr-addendum.md and
# data/sq-backend-design-d7/herdr-verification-p2.md for its empirical basis.
# P3 adds bin/backends/zellij.sh, also EXPERIMENTAL and spawn-capable, behind
# `--backend zellij`/`SQUAD_BACKEND=zellij`/`config/backend` - NOT behind runtime
# auto-detection (report.md's Open Question #2: start with a dedicated
# background session for predictability, unlike tmux's/herdr's ambient-session
# reuse); see report.md's "Zellij Backend" section and docs/zellij-backend.md
# for its empirical basis. P4 makes Orca spawn-capable: Orca owns both the
# task worktree and the terminal endpoint. P5 adds bin/backends/cmux.sh, also
# EXPERIMENTAL and spawn-capable, behind `--backend cmux`/`SQUAD_BACKEND=cmux`/
# `config/backend`, and behind runtime auto-detection when Squad itself is
# running inside a cmux-spawned terminal (primary CMUX_WORKSPACE_ID marker, or
# the documented macOS fallback signals when cmux's claude wrapper strips that
# marker) with no explicit backend setting - unlike Orca, which stays
# never-auto-detected because it also owns the task worktree; see
# docs/cmux-backend.md for its empirical basis.
# Codex App is intentionally not in the known set yet.
# docs/codex-app-backend.md owns that blocked backend contract.
#
# Compatibility contract: a task's meta may omit `backend=`; every reader here
# treats that as `tmux` (fm_backend_of_meta), and sq-spawn.sh does not write
# `backend=tmux` for a default-backend task, so existing and newly spawned
# default-path metas stay byte-identical. Only a task spawned on a non-tmux
# spawn-capable backend, currently experimental herdr, zellij, orca, cmux, or TUIOS,
# carries an explicit `backend=` line.
#
# A refused configured backend is terminal and never a substitute: the refusal
# record helpers below make that refusal durable, so a later dispatch cannot
# quietly take the refused backend's place.
#
# Event-source framing (herdr-addendum "Events as the core abstraction"): a
# backend's supervision surface is conceptually an EVENT SOURCE - it produces
# task events (status-changed, went-stale, exited) that map onto Squad's
# existing signal/stale/check/heartbeat wake vocabulary. The tmux adapter has
# no native event push, so sq-sentry.sh's poll loop over the pull primitives
# below (capture, list-live, busy-state via regex) IS the default event-source
# implementation that synthesizes those events; P1 only names that seam, it
# does not change the loop's behavior. The pull primitives also stay available
# on their own for on-demand reads (sq-peek.sh, sq-crew-state.sh).

SQUAD_BACKEND_SCRIPT=${BASH_SOURCE[0]:-$0}
SQUAD_BACKEND_LIB_DIR="$(cd "$(dirname "$SQUAD_BACKEND_SCRIPT")" && pwd)"
unset SQUAD_BACKEND_SCRIPT
SQUAD_BACKEND_DEFAULT_ROOT="$(cd "$SQUAD_BACKEND_LIB_DIR/.." && pwd)"
SQUAD_ROOT="${SQUAD_ROOT_OVERRIDE:-${SQUAD_ROOT:-$SQUAD_BACKEND_DEFAULT_ROOT}}"
SQUAD_BASE="${SQUAD_BASE:-${SQUAD_HOME:-${SQUAD_ROOT_OVERRIDE:-$SQUAD_ROOT}}}"
SQUAD_BACKEND_CONFIG_DIR="${SQUAD_CONFIG_OVERRIDE:-$SQUAD_BASE/config}"
# shellcheck disable=SC2034
# Sourced backend adapters consume this derived state path for durable leases.
SQUAD_BACKEND_STATE_DIR="${SQUAD_STATE_OVERRIDE:-$SQUAD_BASE/state}"

# Verified backend adapters. Extend only after a backend gets its own
# bin/backends/<name>.sh and empirical verification, mirroring AGENTS.md
# section 4's harness-verification discipline. herdr is EXPERIMENTAL (P2;
# data/sq-backend-design-d7/herdr-addendum.md) - verified against the real
# v0.7.1/protocol-14 binary (data/sq-backend-design-d7/herdr-verification-p2.md)
# but newer than tmux's long-proven default path. zellij is EXPERIMENTAL (P3;
# data/sq-backend-design-d7/report.md "Zellij Backend") - verified against the
# real 0.44.0 binary (docs/zellij-backend.md). orca is EXPERIMENTAL and
# spawn-capable; unlike tmux/herdr/zellij it is also the worktree provider.
# cmux is EXPERIMENTAL and spawn-capable, session-provider-only like
# herdr/zellij - verified against the real 0.64.17 binary (docs/cmux-backend.md).
# tuios is EXPERIMENTAL (P6) and spawn-capable, session-provider-only like
# herdr/zellij/cmux; it binds to an explicitly configured existing session and
# permits no auto-detection or session creation (docs/tuios-backend.md).
# herdr-core is EXPERIMENTAL (S1 of the approved herdr-core plan) and
# spawn-capable, session-provider-only like herdr/zellij/cmux. It drives the
# commander's already-running herdr-core (`hc`) daemon over one opaque address
# per task, never starts a core, and is never auto-detected: an `hc`-managed
# terminal carries no marker this layer may trust, and a core started by a Squad
# call would inherit this process's environment (docs/herdr-core-backend.md;
# data/squad-herdr-core-adapter-recon/report.md).
# codex-app remains deliberately absent; see docs/codex-app-backend.md.
SQUAD_BACKEND_KNOWN="tmux herdr zellij orca cmux tuios herdr-core"
SQUAD_BACKEND_SPAWN="tmux herdr zellij orca cmux tuios herdr-core"

# fm_backend_list_contains: whitespace-delimited membership without relying on
# shell word splitting. sq-backend.sh is normally sourced by bash scripts, but
# zsh diagnostics can source it too, so backend-name matching must stay portable.
fm_backend_list_contains() {  # <list> <name>
  local list=$1 name=$2
  case "$name" in
    *[[:space:]]*) return 1 ;;
  esac
  case " $list " in
    *" $name "*) return 0 ;;
  esac
  return 1
}

fm_backend_is_known() {  # <name>
  fm_backend_list_contains "$SQUAD_BACKEND_KNOWN" "$1"
}

# fm_backend_detect: detect the runtime Squad itself is CURRENTLY executing
# inside, from verified environment markers (mirrors bin/sq-harness.sh's
# env-marker detection layer for harnesses). Prints the detected backend name
# and returns 0, or returns 1 when nothing is detected. Nesting resolves
# INNERMOST-first: tmux sets $TMUX in every process running inside it, even a
# tmux started inside a herdr pane, so $TMUX is checked first and wins over
# HERDR_ENV=1 in that nested case. herdr injects HERDR_ENV=1 (plus
# HERDR_SOCKET_PATH/HERDR_PANE_ID) into every process it manages a pane for;
# HERDR_ENV=1 alone (no $TMUX) selects herdr. cmux injects CMUX_WORKSPACE_ID
# (plus CMUX_SURFACE_ID/CMUX_SOCKET_PATH and the legacy CMUX_TAB_ID/
# CMUX_PANEL_ID aliases) into every terminal surface it spawns - verified from
# the shipped source (`TerminalSurface+StartupEnvironment.swift`'s
# `applyManagedCmuxContextEnvironment`, which marks all five keys
# `protectedKeys`, i.e. non-overridable) and corroborated by cmux's own CLI
# (`cmux_open.swift`) reading `CMUX_WORKSPACE_ID`/`CMUX_SURFACE_ID` as its own
# ambient-target fallback, exactly how `$TMUX` and `HERDR_ENV` work for their
# backends. CMUX_WORKSPACE_ID, not CMUX_SOCKET_PATH, is the chosen marker:
# CMUX_SOCKET_PATH is independently documented as a user-settable override for
# pointing the CLI at a non-default socket, so its mere presence would not
# reliably mean "running inside a cmux-spawned terminal" the way
# CMUX_WORKSPACE_ID does. cmux is checked LAST because it is a terminal
# application (the outermost layer, like iTerm2/Terminal.app), not a session
# multiplexer - both tmux and herdr can run nested inside a cmux-provided
# shell, but cmux cannot run nested inside either of them, so a tmux or herdr
# marker set alongside CMUX_WORKSPACE_ID always means that multiplexer is the
# innermost, currently-executing layer and must win.
#
# cmux FALLBACK signals (docs/cmux-backend.md "Runtime auto-detection" owns
# the empirical record): cmux's bundled `claude` PATH shim routes through
# cmux-claude-wrapper, whose passthrough path unsets every CMUX_* variable
# before exec'ing the real binary - so a claude-harness Squad launched in
# a cmux tab can have NO CMUX_WORKSPACE_ID at all. When that primary marker is
# absent (and only then), two macOS-only fallback signals are consulted:
#   1. __CFBundleIdentifier == com.cmuxterm.app - LaunchServices' app-identity
#      env var, inherited by every process a cmux tab spawns and NOT stripped
#      by the wrapper (it only unsets CMUX_*, TERMINFO, and CLAUDECODE).
#      Authoritative in the common wrapper-strip case, but also inherited into
#      every pane of a tmux server started from a cmux tab - the $TMUX check
#      winning FIRST is what keeps that false positive absorbed.
#   2. Process ancestry reaching the running cmux app (resolved by bundle id
#      via lsappinfo, plus a bundle-shaped `ps` comm match so the install
#      location is never hardcoded). Authoritative when the environment was
#      scrubbed entirely (no bundle id to inherit); NOT usable from inside
#      tmux, where the tmux server reparents to launchd and the chain never
#      reaches cmux - which is fine, because $TMUX already won there.
# Callers needing the winning signal read SQUAD_BACKEND_DETECT_SIGNAL (set to
# TMUX, HERDR_ENV, CMUX_WORKSPACE_ID, bundle-id, or ancestry) and
# SQUAD_BACKEND_DETECTED after a direct (non-command-substitution) call.
SQUAD_BACKEND_CMUX_BUNDLE_ID="com.cmuxterm.app"

fm_backend_detect() {
  SQUAD_BACKEND_DETECTED=""
  SQUAD_BACKEND_DETECT_SIGNAL=""
  if [ -n "${TMUX:-}" ]; then
    SQUAD_BACKEND_DETECTED=tmux
    SQUAD_BACKEND_DETECT_SIGNAL=TMUX
    printf 'tmux'
    return 0
  fi
  if [ "${HERDR_ENV:-}" = "1" ]; then
    SQUAD_BACKEND_DETECTED=herdr
    SQUAD_BACKEND_DETECT_SIGNAL=HERDR_ENV
    printf 'herdr'
    return 0
  fi
  if [ -n "${CMUX_WORKSPACE_ID:-}" ]; then
    SQUAD_BACKEND_DETECTED=cmux
    SQUAD_BACKEND_DETECT_SIGNAL=CMUX_WORKSPACE_ID
    printf 'cmux'
    return 0
  fi
  if fm_backend_detect_cmux_fallback; then
    SQUAD_BACKEND_DETECTED=cmux
    printf 'cmux'
    return 0
  fi
  return 1
}

# fm_backend_detect_cmux_fallback: the two macOS-only cmux fallback signals
# (see fm_backend_detect's header comment). Sets SQUAD_BACKEND_DETECT_SIGNAL to
# bundle-id or ancestry on success. Cheap-first: the bundle-id check is a pure
# env read; the ancestry walk (subprocess-per-hop) runs only when it misses.
fm_backend_detect_cmux_fallback() {
  [ "$(uname 2>/dev/null)" = Darwin ] || return 1
  if [ "${__CFBundleIdentifier:-}" = "$SQUAD_BACKEND_CMUX_BUNDLE_ID" ]; then
    SQUAD_BACKEND_DETECT_SIGNAL=bundle-id
    return 0
  fi
  if fm_backend_detect_cmux_app_is_ancestor; then
    SQUAD_BACKEND_DETECT_SIGNAL=ancestry
    return 0
  fi
  return 1
}

# fm_backend_detect_cmux_app_pid: the running cmux app's pid, resolved by
# bundle id via lsappinfo (`"pid"=<n>`), or failure when lsappinfo is missing,
# errors, or the app is not running (lsappinfo prints nothing, exit 0).
fm_backend_detect_cmux_app_pid() {
  command -v lsappinfo >/dev/null 2>&1 || return 1
  local out pid
  out=$(lsappinfo info -only pid -app "$SQUAD_BACKEND_CMUX_BUNDLE_ID" 2>/dev/null) || return 1
  pid=${out##*=}
  pid=$(printf '%s' "$pid" | tr -d '[:space:]"')
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' "$pid"
}

# fm_backend_detect_cmux_app_is_ancestor: walk this process's parent chain and
# report whether it reaches the cmux app - matching either the lsappinfo-
# resolved pid (bundle id, no path assumption) or a bundle-shaped comm path
# (`*/cmux.app/Contents/MacOS/cmux`, any install location) when lsappinfo
# could not resolve one. Stops at launchd (ppid 1), where a tmux server that
# was started from a cmux tab has already reparented - ancestry can never
# false-positive from inside tmux.
fm_backend_detect_cmux_app_is_ancestor() {
  local cmux_pid pid ppid comm hops=0
  cmux_pid=$(fm_backend_detect_cmux_app_pid) || cmux_pid=""
  pid=$$
  while [ "$hops" -lt 32 ]; do
    if [ -n "$cmux_pid" ] && [ "$pid" = "$cmux_pid" ]; then
      return 0
    fi
    comm=$(ps -o comm= -p "$pid" 2>/dev/null) || comm=""
    comm="${comm#"${comm%%[![:space:]]*}"}"
    comm="${comm%"${comm##*[![:space:]]}"}"
    [ -n "$comm" ] || return 1
    case "$comm" in
      */cmux.app/Contents/MacOS/cmux) return 0 ;;
    esac
    ppid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d '[:space:]')
    case "$ppid" in ''|*[!0-9]*) return 1 ;; esac
    [ "$ppid" -gt 1 ] || return 1
    pid=$ppid
    hops=$((hops + 1))
  done
  return 1
}

# fm_backend_configured: the backend a NEW spawn resolves to when nothing is passed
# per task - SQUAD_BACKEND, then the first non-empty line of config/backend, or
# empty when neither is set. Runtime auto-detection and the tmux default are
# resolution, never configuration, so they are absent here. fm_backend_name builds
# on it. Nothing else reads it for policy: the divergence baseline is
# fm_backend_selected (config/backend first, then SQUAD_BACKEND), and the refusal
# record is owned by fm_backend_refusal_source, which accepts either selection and
# stamps where it came from. The refusal's clear rule reads only
# fm_backend_base_configured, so an environment value never ends a refusal.
fm_backend_configured() {
  if [ -n "${SQUAD_BACKEND:-}" ]; then
    printf '%s' "$SQUAD_BACKEND"
    return 0
  fi
  fm_backend_base_configured
}

# fm_backend_base_configured: the base's own config/backend selection, ignoring
# the SQUAD_BACKEND override.
fm_backend_base_configured() {
  local line v
  if [ -f "$SQUAD_BACKEND_CONFIG_DIR/backend" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      v=$(printf '%s' "$line" | tr -d '[:space:]')
      if [ -n "$v" ]; then
        printf '%s' "$v"
        return 0
      fi
    done < "$SQUAD_BACKEND_CONFIG_DIR/backend"
  fi
  printf ''
}

# fm_backend_selected: which backend this base selects - config/backend when the
# base sets it, else the SQUAD_BACKEND override, else empty. The divergence
# baseline reads it.
fm_backend_selected() {
  local v
  v=$(fm_backend_base_configured)
  if [ -n "$v" ]; then
    printf '%s' "$v"
    return 0
  fi
  printf '%s' "${SQUAD_BACKEND:-}"
}

# fm_backend_name: resolve the ACTIVE backend for a NEW spawn, absent an
# explicit per-task override. Precedence: SQUAD_BACKEND env, then config/backend
# (a single word on its first non-empty line, mirroring config/crew-harness),
# then runtime auto-detection (fm_backend_detect), then default tmux. A
# per-task `--backend` flag is parsed by the caller (sq-spawn.sh) and takes
# precedence over this resolution entirely; it is not read here. Auto-detect
# fires only when nothing was explicitly configured, so an explicit setting
# always wins. Selecting herdr or cmux via auto-detect prints one loud stderr
# notice (both are experimental); auto-detecting tmux stays silent - it is
# today's default-path behavior and callers must see zero change. The cmux
# notice names the winning signal, so a fallback-detected cmux (bundle id or
# ancestry, after the claude wrapper stripped CMUX_WORKSPACE_ID) is visibly
# distinct from the primary-marker case.
fm_backend_name() {
  local v detected marker
  v=$(fm_backend_configured)
  if [ -n "$v" ]; then
    printf '%s' "$v"
    return 0
  fi
  # Called directly (not in a command substitution) so the detect signal
  # globals survive into the notice below.
  if fm_backend_detect >/dev/null; then
    detected=$SQUAD_BACKEND_DETECTED
    if [ "$detected" = herdr ]; then
      echo "NOTICE: auto-detected herdr runtime (HERDR_ENV=1) - spawning into the EXPERIMENTAL herdr backend. Set config/backend or pass --backend tmux to opt out." >&2
    fi
    if [ "$detected" = cmux ]; then
      case "$SQUAD_BACKEND_DETECT_SIGNAL" in
        bundle-id) marker="FALLBACK signal __CFBundleIdentifier=$SQUAD_BACKEND_CMUX_BUNDLE_ID; CMUX_WORKSPACE_ID absent, stripped by cmux's bundled claude wrapper" ;;
        ancestry) marker="FALLBACK signal process-ancestry reaching the running cmux app; CMUX_WORKSPACE_ID absent, stripped by cmux's bundled claude wrapper" ;;
        *) marker="CMUX_WORKSPACE_ID" ;;
      esac
      echo "NOTICE: auto-detected cmux runtime ($marker) - spawning into the EXPERIMENTAL cmux backend. Set config/backend or pass --backend tmux to opt out." >&2
    fi
    printf '%s' "$detected"
    return 0
  fi
  printf 'tmux'
}

# --- configured-backend refusal record --------------------------------------
#
# A backend refusal is a blocker, never a substitute (AGENTS.md section 4): the
# refused backend stays the backend of record and no other backend may take the
# mission instead. This record is that refusal made durable, so the refusal
# survives the dispatch's own process and the unit's state shows it.
#
# It is written by the refused spawn (bin/sq-spawn.sh), read by every later
# dispatch of the same base, and stamped with where the base's selection of the
# refused backend came from: `config` when config/backend named it, `env` when
# only SQUAD_BACKEND did. It also keeps the config/backend in force at the
# refusal, so a later config change is detected as a change rather than as a
# state the record was already written under. A record ends in one of two ways.
# A successful spawn on the recorded backend always clears it. A configuration
# change clears it: config/backend set to a known backend that differs from both
# the recorded backend and the config in force at the refusal, or removed while
# the record was stamped `config`. An `env` record also clears when SQUAD_BACKEND
# is withdrawn while config/backend names a known backend other than the recorded
# one. A bare SQUAD_BACKEND change never clears it, because an override changing
# is exactly the bypass this record exists to stop. There is deliberately no separate override knob - a
# commander who wants a different backend changes config/backend, and that change
# is itself the auditable act.
#
# Layout is the ordinary `key=value` line format every Squad record uses:
#   backend=<name that refused>
#   source=<config|env: where the base selected it>
#   config=<config/backend in force at the refusal, empty when unset>
#   at=<UTC timestamp of the refusal>
#   reason=<one line of the refusal, repeatable>
#   next_action=<what clears it>

fm_backend_refusal_path() {
  printf '%s/.backend-refusal' "$SQUAD_BACKEND_STATE_DIR"
}

fm_backend_refusal_source() {  # <backend> -> config|env when the base selects it, else empty
  local backend=$1
  [ -n "$backend" ] || return 0
  if [ "$backend" = "$(fm_backend_base_configured)" ]; then
    fm_backend_validate_spawn "$backend" 2>/dev/null && printf 'config'
  elif [ "$backend" = "${SQUAD_BACKEND:-}" ] && fm_backend_validate_spawn "$backend" 2>/dev/null; then
    printf 'env'
  fi
}

fm_backend_refusal_field() {  # <key> -> last recorded value, or empty
  fm_meta_get "$(fm_backend_refusal_path)" "$1"
}

fm_backend_refusal_reasons() {  # -> every recorded refusal line, joined by ' | '
  local path line out=
  path=$(fm_backend_refusal_path)
  [ -f "$path" ] || return 0
  while IFS= read -r line; do
    case "$line" in
      reason=*) out="${out}${out:+ | }${line#reason=}" ;;
    esac
  done < "$path"
  printf '%s' "$out"
}

fm_backend_refusal_next_action() {  # <backend>
  case "$1" in
    tuios)
      printf '%s' 'free a TUIOS workspace and re-run the dispatch: merge and tear down a delivered task holding one, or add an empty workspace to the configured session; a different backend is never a substitute'
      ;;
    *)
      printf '%s' "clear the $1 refusal named above, then re-run the dispatch; a different backend is never a substitute"
      ;;
  esac
}

fm_backend_refusal_write() {  # <backend> <reason, one or more lines>
  local backend=$1 reason=$2 path tmp line stamp
  path=$(fm_backend_refusal_path)
  stamp=$(fm_backend_refusal_source "$backend")
  mkdir -p "$(dirname "$path")" || return 1
  tmp="$path.tmp.$$"
  {
    printf 'backend=%s\n' "$backend"
    printf 'source=%s\n' "$stamp"
    printf 'config=%s\n' "$(fm_backend_base_configured)"
    printf 'at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      printf 'reason=%s\n' "$line"
    done <<EOF
$reason
EOF
    printf 'next_action=%s\n' "$(fm_backend_refusal_next_action "$backend")"
  } > "$tmp" || { rm -f "$tmp"; return 1; }
  mv "$tmp" "$path" || { rm -f "$tmp"; return 1; }
}

fm_backend_refusal_clear() {
  rm -f "$(fm_backend_refusal_path)"
}

# fm_backend_validate: refuse an unknown backend LOUDLY. Silent on success.
fm_backend_validate() {  # <name>
  local name=$1
  if ! fm_backend_is_known "$name"; then
    echo "error: unknown backend '$name' (known: $SQUAD_BACKEND_KNOWN)" >&2
    return 1
  fi
  return 0
}

fm_backend_validate_spawn() {  # <name>
  local name=$1
  fm_backend_validate "$name" || return 1
  fm_backend_list_contains "$SQUAD_BACKEND_SPAWN" "$name" && return 0
  echo "error: backend '$name' does not support task spawning yet (spawn-supported: $SQUAD_BACKEND_SPAWN)" >&2
  return 1
}

# fm_backend_required_tools: the backend-SPECIFIC CLI tools a Squad base on
# <backend> genuinely requires, beyond Squad's universal toolchain (owned by
# docs/configuration.md "Toolchain" and bootstrap's COMMON list). This is the
# single owner of the per-backend dependency delta, so bootstrap follows the
# RESOLVED backend instead of demanding an inactive backend's tools. Each set is:
#   - the session-provider CLI itself (tmux/herdr/zellij/orca/cmux/tuios);
#   - jq, for the JSON-emitting experimental adapters (herdr, zellij, cmux, tuios) whose
#     spawn/liveness paths parse the backend's JSON output (see each adapter's
#     tool check, e.g. fm_backend_herdr_tool_check);
#   - flock, for TUIOS's kernel-managed per-session workspace allocation lock;
#   - the fob worktree provider for every session-provider-only backend
#     (tmux, herdr, zellij, cmux, tuios); orca owns its own task worktree and terminal,
#     so it drops both fob and any other backend's session CLI.
# Prints a single space-separated line and returns 0 for a known backend; returns
# 1 and prints nothing for an unknown backend.
fm_backend_required_tools() {  # <backend>
  case "$1" in
    tmux)   printf '%s' 'tmux fob' ;;
    herdr)  printf '%s' 'herdr jq fob' ;;
    zellij) printf '%s' 'zellij jq fob' ;;
    cmux)   printf '%s' 'cmux jq fob' ;;
    tuios)  printf '%s' 'tuios jq fob flock' ;;
    herdr-core) printf '%s' 'hc jq fob' ;;
    orca)   printf '%s' 'orca' ;;
    *) return 1 ;;
  esac
}

fm_backend_required_tool_available() {  # <backend> <tool>
  local backend=$1 tool=$2 required
  required=$(fm_backend_required_tools "$backend") || return 1
  fm_backend_list_contains "$required" "$tool" || return 1
  case "$backend:$tool" in
    tuios:tuios)
      fm_backend_source tuios >/dev/null 2>&1 || return 1
      fm_backend_tuios_cli_check
      ;;
    cmux:cmux)
      fm_backend_source cmux >/dev/null 2>&1 || return 1
      fm_backend_cmux_bin >/dev/null 2>&1
      ;;
    herdr-core:hc)
      fm_backend_source herdr-core >/dev/null 2>&1 || return 1
      command -v "$(fm_backend_herdr_core_bin)" >/dev/null 2>&1
      ;;
    *) command -v "$tool" >/dev/null 2>&1 ;;
  esac
}

# fm_meta_get: the LAST value of `key=` in <meta-file>, or empty (never
# errors) if the file or key is absent. Mirrors the ad hoc `grep '^key=' |
# tail -1 | cut -d= -f2-` snippet every sq-*.sh script used to repeat inline.
fm_meta_get() {  # <meta-file> <key>
  local meta=$1 key=$2
  [ -f "$meta" ] || return 0
  grep "^$key=" "$meta" 2>/dev/null | tail -1 | cut -d= -f2- || true
}

# fm_backend_of_meta: the backend recorded in <meta-file>, defaulting to
# `tmux` when the field is absent - the P1 compatibility contract.
fm_backend_of_meta() {  # <meta-file>
  local v
  v=$(fm_meta_get "$1" backend)
  printf '%s' "${v:-tmux}"
}

fm_backend_target_of_meta() {  # <meta-file>
  local meta=$1 backend terminal window
  backend=$(fm_backend_of_meta "$meta")
  if [ "$backend" = orca ]; then
    terminal=$(fm_meta_get "$meta" terminal)
    [ -n "$terminal" ] && { printf '%s' "$terminal"; return 0; }
  fi
  window=$(fm_meta_get "$meta" window)
  [ -n "$window" ] && printf '%s' "$window"
}

# fm_backend_transition_window: the supervised window name a normalized
# transition record's pane id maps to for <backend> (bin/sq-transition-lib.sh's
# record is backend-neutral, so its pane field is only a session-scoped suffix
# for backends whose target is "<session>:<pane>"). Owned here with the other
# target-shape helpers so a new target shape never needs a backend-name branch
# in the shared consumer.
fm_backend_transition_window() {  # <backend> <session> <pane-id>
  case "$1" in
    orca) printf '%s' "$3" ;;
    *) printf '%s:%s' "$2" "$3" ;;
  esac
}

# fm_backend_validate_task_endpoint: validate a task cleanup record entirely
# from its durable metadata before any runtime command or cleanup mutation.
# The validation binds the exact task id, selected backend, target, project,
# and worktree. New non-tmux records carry endpoint_task_id because their
# opaque runtime ids do not encode the task label. Legacy tmux records remain
# valid only when their window name itself is exactly sq-<task-id>.
# On success, sets SQUAD_BACKEND_VALIDATED_BACKEND and
# SQUAD_BACKEND_VALIDATED_TARGET. On failure, prints one refusal and returns 1.
fm_backend_meta_exact_value() {  # <meta-file> <key>
  local meta=$1 key=$2 count value
  count=$(grep -c "^$key=" "$meta" 2>/dev/null || true)
  [ "$count" -eq 1 ] || return 1
  value=$(grep "^$key=" "$meta" | cut -d= -f2-)
  [ -n "$value" ] || return 1
  printf '%s' "$value"
}

fm_backend_endpoint_atom_valid() {  # <value>
  case "$1" in
    ''|*[!A-Za-z0-9._@%+-]*) return 1 ;;
  esac
}

# fm_backend_opaque_address_valid: the strict grammar an opaque endpoint
# address must satisfy to be addressable by name. It is narrower than the
# generic atom because an adapter that treats the address as one token has no
# way to address a value whose first character is punctuation.
fm_backend_opaque_address_valid() {  # <value>
  case "$1" in
    ''|*[!A-Za-z0-9._-]*|[!A-Za-z0-9]*) return 1 ;;
  esac
}

# fm_backend_orca_worktree_id_valid: accept both recorded Orca worktree id
# shapes. macOS builds return a bare atom (UUID); Linux builds (verified live
# against v1.4.188) return the composite form `<repo-id>::<absolute-path>`,
# which the raw CLI itself accepts in `--worktree id:<value>` selectors. The
# composite form is validated structurally - exactly one `::` separator, a
# strict-atom repo part, an absolute path part with no whitespace or control
# characters - not by charset alone, so a malformed record can never name a
# worktree for removal.
fm_backend_orca_worktree_id_valid() {  # <value>
  fm_backend_endpoint_atom_valid "$1" && return 0
  case "$1" in
    *::*)
      local repo path
      repo=${1%%::*}
      path=${1#*::}
      [ -n "$repo" ] || return 1
      case "$1" in *::*::*) return 1 ;; esac
      case "$path" in
        /*) : ;;
        *) return 1 ;;
      esac
      case "$path" in *[[:space:][:cntrl:]]*) return 1 ;; esac
      fm_backend_endpoint_atom_valid "$repo"
      ;;
    *) return 1 ;;
  esac
}

# fm_backend_orca_declares_no_terminal: an Orca record whose spawn aborted
# before minting a mission tab declares that explicitly and names no hosting
# workspace, so its missing terminal is complete metadata rather than a lost
# live handle. Any other terminal-less Orca record could still own a live tab.
fm_backend_orca_declares_no_terminal() {  # <meta-file>
  ! grep -q '^orca_host_workspace_id=' "$1" \
    && [ "$(fm_backend_meta_exact_value "$1" orca_mission_tab 2>/dev/null || true)" = none ]
}

fm_backend_validate_task_endpoint() {  # <meta-file> <task-id>
  local meta=$1 id=$2 backend_count backend window worktree project binding_count binding
  local session pane recorded_session workspace tab terminal worktree_id surface core_id
  SQUAD_BACKEND_VALIDATED_BACKEND=
  SQUAD_BACKEND_VALIDATED_TARGET=
  [ -f "$meta" ] && [ ! -L "$meta" ] || {
    echo "REFUSED: task $id has no regular endpoint metadata at $meta; preserving task state." >&2
    return 1
  }
  case "$id" in ''|*[!A-Za-z0-9._-]*)
    echo "REFUSED: task endpoint identity has an invalid task id; preserving task state." >&2
    return 1
  esac
  window=$(fm_backend_meta_exact_value "$meta" window) || {
    echo "REFUSED: task $id has a missing, empty, or ambiguous window endpoint; preserving task state." >&2
    return 1
  }
  worktree=$(fm_backend_meta_exact_value "$meta" worktree) || {
    echo "REFUSED: task $id has a missing, empty, or ambiguous worktree identity; preserving task state." >&2
    return 1
  }
  project=$(fm_backend_meta_exact_value "$meta" project) || {
    echo "REFUSED: task $id has a missing, empty, or ambiguous project identity; preserving task state." >&2
    return 1
  }
  case "$worktree$project$window" in *$'\n'*|*$'\r'*|*$'\t'*)
    echo "REFUSED: task $id has malformed endpoint metadata; preserving task state." >&2
    return 1
  esac
  backend_count=$(grep -c '^backend=' "$meta" 2>/dev/null || true)
  case "$backend_count" in
    0) backend=tmux ;;
    1) backend=$(fm_backend_meta_exact_value "$meta" backend) || backend= ;;
    *) backend= ;;
  esac
  if [ -z "$backend" ] || ! fm_backend_is_known "$backend"; then
    echo "REFUSED: task $id has a missing, ambiguous, or unknown backend identity; preserving task state." >&2
    return 1
  fi
  binding_count=$(grep -c '^endpoint_task_id=' "$meta" 2>/dev/null || true)
  case "$binding_count" in
    0) binding= ;;
    1)
      binding=$(fm_backend_meta_exact_value "$meta" endpoint_task_id) || {
        echo "REFUSED: task $id has an empty endpoint task binding; preserving task state." >&2
        return 1
      }
      ;;
    *)
      echo "REFUSED: task $id has an ambiguous endpoint task binding; preserving task state." >&2
      return 1
      ;;
  esac
  if [ -n "$binding" ] && [ "$binding" != "$id" ]; then
    echo "REFUSED: endpoint metadata belongs to task $binding, not $id; preserving task state." >&2
    return 1
  fi

  case "$backend" in
    tmux)
      session=${window%%:*}
      pane=${window#*:}
      if [ "$pane" = "$window" ] || [ "$pane" != "sq-$id" ] \
        || [ -z "$session" ]; then
        echo "REFUSED: tmux endpoint '$window' is malformed or does not belong to task $id; preserving task state." >&2
        return 1
      fi
      ;;
    herdr)
      [ "$binding" = "$id" ] || {
        echo "REFUSED: legacy Herdr endpoint metadata for task $id lacks an exact task binding; preserving task state." >&2
        return 1
      }
      recorded_session=$(fm_backend_meta_exact_value "$meta" herdr_session) || recorded_session=
      workspace=$(fm_backend_meta_exact_value "$meta" herdr_workspace_id) || workspace=
      tab=$(fm_backend_meta_exact_value "$meta" herdr_tab_id) || tab=
      pane=$(fm_backend_meta_exact_value "$meta" herdr_pane_id) || pane=
      if [ -z "$recorded_session" ] || [ -z "$workspace" ] || [ -z "$tab" ] || [ -z "$pane" ] \
        || [ "$window" != "$recorded_session:$pane" ] \
        || ! fm_backend_endpoint_atom_valid "$recorded_session" \
        || ! fm_backend_endpoint_atom_valid "$workspace" \
        || ! fm_backend_endpoint_atom_valid "${tab//:/_}" \
        || ! fm_backend_endpoint_atom_valid "${pane//:/_}"; then
        echo "REFUSED: Herdr endpoint metadata for task $id is malformed or inconsistent; preserving task state." >&2
        return 1
      fi
      ;;
    zellij)
      [ "$binding" = "$id" ] || {
        echo "REFUSED: legacy Zellij endpoint metadata for task $id lacks an exact task binding; preserving task state." >&2
        return 1
      }
      recorded_session=$(fm_backend_meta_exact_value "$meta" zellij_session) || recorded_session=
      tab=$(fm_backend_meta_exact_value "$meta" zellij_tab_id) || tab=
      pane=$(fm_backend_meta_exact_value "$meta" zellij_pane_id) || pane=
      case "$tab:$pane" in *[!0-9:]*) tab= ;; esac
      if [ -z "$recorded_session" ] || [ -z "$tab" ] || [ -z "$pane" ] \
        || [ "$window" != "$recorded_session:$pane" ] \
        || ! fm_backend_endpoint_atom_valid "$recorded_session"; then
        echo "REFUSED: Zellij endpoint metadata for task $id is malformed or inconsistent; preserving task state." >&2
        return 1
      fi
      ;;
    orca)
      [ "$binding" = "$id" ] || {
        echo "REFUSED: legacy Orca endpoint metadata for task $id lacks an exact task binding; preserving task state." >&2
        return 1
      }
      terminal=$(fm_backend_meta_exact_value "$meta" terminal) || terminal=
      worktree_id=$(fm_backend_meta_exact_value "$meta" orca_worktree_id) || worktree_id=
      [ -n "$worktree_id" ] || {
        echo "REFUSED: missing orca_worktree_id in $meta; cannot remove Orca worktree; preserving task state." >&2
        return 1
      }
      # A mission tab is the only Orca endpoint this record can close, so a
      # terminal-less record is accepted only when the shared rule proves the
      # abort writer declared it never minted one.
      if [ -z "$terminal" ]; then
        if ! fm_backend_orca_declares_no_terminal "$meta"; then
          echo "REFUSED: missing terminal in $meta; cannot close Orca endpoint; preserving task state." >&2
          return 1
        fi
        if [ "$window" != "sq-$id" ] || ! fm_backend_orca_worktree_id_valid "$worktree_id"; then
          echo "REFUSED: Orca endpoint metadata for task $id is malformed or inconsistent; preserving task state." >&2
          return 1
        fi
        window=
      else
        if [ "$window" != "sq-$id" ] \
          || ! fm_backend_endpoint_atom_valid "$terminal" \
          || ! fm_backend_orca_worktree_id_valid "$worktree_id"; then
          echo "REFUSED: Orca endpoint metadata for task $id is malformed or inconsistent; preserving task state." >&2
          return 1
        fi
        window=$terminal
      fi
      ;;
    cmux)
      [ "$binding" = "$id" ] || {
        echo "REFUSED: legacy cmux endpoint metadata for task $id lacks an exact task binding; preserving task state." >&2
        return 1
      }
      workspace=$(fm_backend_meta_exact_value "$meta" cmux_workspace_id) || workspace=
      surface=$(fm_backend_meta_exact_value "$meta" cmux_surface_id) || surface=
      if [ -z "$workspace" ] || [ -z "$surface" ] || [ "$window" != "$workspace:$surface" ] \
        || ! fm_backend_endpoint_atom_valid "$workspace" \
        || ! fm_backend_endpoint_atom_valid "$surface"; then
        echo "REFUSED: cmux endpoint metadata for task $id is malformed or inconsistent; preserving task state." >&2
        return 1
      fi
      ;;
    tuios)
      [ "$binding" = "$id" ] || {
        echo "REFUSED: TUIOS endpoint metadata for task $id lacks an exact task binding; preserving task state." >&2
        return 1
      }
      recorded_session=$(fm_backend_meta_exact_value "$meta" tuios_session) || recorded_session=
      pane=$(fm_backend_meta_exact_value "$meta" tuios_window_id) || pane=
      if [ -z "$recorded_session" ] || [ -z "$pane" ] \
        || [ "$window" != "$recorded_session:$pane" ] \
        || ! fm_backend_endpoint_atom_valid "$recorded_session" \
        || ! fm_backend_endpoint_atom_valid "$pane"; then
        echo "REFUSED: TUIOS endpoint metadata for task $id is malformed or inconsistent; preserving task state." >&2
        return 1
      fi
      ;;
    herdr-core)
      # The cleanup identity is the quadruple: the recorded opaque address, the
      # task label and base label the terminal itself carries (both checked again
      # in the adapter immediately before kill and again before rm), and the core
      # id whose registry owns that address.
      [ "$binding" = "$id" ] || {
        echo "REFUSED: herdr-core endpoint metadata for task $id lacks an exact task binding; preserving task state." >&2
        return 1
      }
      recorded_session=$(fm_backend_meta_exact_value "$meta" hc_session) || recorded_session=
      pane=$(fm_backend_meta_exact_value "$meta" hc_address) || pane=
      core_id=$(fm_backend_meta_exact_value "$meta" hc_core_id) || core_id=
      if [ -z "$recorded_session" ] || [ -z "$pane" ] || [ -z "$core_id" ] \
        || [ "$window" != "$recorded_session:$pane" ] \
        || ! fm_backend_endpoint_atom_valid "$recorded_session" \
        || ! fm_backend_opaque_address_valid "$pane" \
        || ! fm_backend_endpoint_atom_valid "$core_id"; then
        echo "REFUSED: herdr-core endpoint metadata for task $id is malformed or inconsistent; preserving task state." >&2
        return 1
      fi
      ;;
  esac
  # shellcheck disable=SC2034 # Output globals are consumed by sourcing callers.
  SQUAD_BACKEND_VALIDATED_BACKEND=$backend
  # shellcheck disable=SC2034 # Output globals are consumed by sourcing callers.
  SQUAD_BACKEND_VALIDATED_TARGET=$window
  return 0
}

fm_backend_meta_for_window() {  # <target> <state-dir>
  local target=$1 state=$2 meta window terminal
  for meta in "$state"/*.meta; do
    [ -e "$meta" ] || continue
    window=$(fm_meta_get "$meta" window)
    terminal=$(fm_meta_get "$meta" terminal)
    { [ -n "$window" ] && [ "$window" = "$target" ]; } || { [ -n "$terminal" ] && [ "$terminal" = "$target" ]; } || continue
    printf '%s' "$meta"
    return 0
  done
  return 1
}

fm_backend_task_id_for_selector() {  # <raw-target> <state-dir>
  local raw=$1 state=$2 id
  case "$raw" in
    *:*) return 1 ;;
  esac
  if [ -f "$state/$raw.meta" ]; then
    printf '%s' "$raw"
    return 0
  fi
  case "$raw" in
    sq-*)
      id=${raw#sq-}
      [ -f "$state/$id.meta" ] || return 1
      printf '%s' "$id"
      return 0
      ;;
  esac
  return 1
}

fm_backend_meta_for_selector() {  # <raw-target> <state-dir>
  local raw=$1 state=$2 id
  id=$(fm_backend_task_id_for_selector "$raw" "$state") || return 1
  printf '%s/%s.meta' "$state" "$id"
}

fm_backend_of_selector() {  # <raw-target> <resolved-target> <state-dir>
  local raw=$1 resolved=$2 state=$3 meta
  meta=$(fm_backend_meta_for_selector "$raw" "$state" 2>/dev/null || true)
  [ -n "$meta" ] && { fm_backend_of_meta "$meta"; return 0; }
  if [ -n "$resolved" ]; then
    meta=$(fm_backend_meta_for_window "$resolved" "$state" 2>/dev/null || true)
    [ -n "$meta" ] && { fm_backend_of_meta "$meta"; return 0; }
  fi
  printf 'tmux'
}

fm_backend_expected_label_of_selector() {  # <raw-target> <state-dir>
  local raw=$1 state=$2 id
  id=$(fm_backend_task_id_for_selector "$raw" "$state" 2>/dev/null || true)
  [ -n "$id" ] && printf 'sq-%s' "$id"
  return 0
}

# fm_backend_source: source the named backend's adapter file, once per shell.
# Each adapter is an independently linted canonical root. The /dev/null source
# boundaries keep runtime dispatch from importing all five adapter ASTs into
# every dispatcher consumer while preserving the runtime source operations.
fm_backend_source() {  # <name>
  local name=$1
  fm_backend_validate "$name" || return 1
  case "$name" in
    tmux)
      if [ -z "${_SQUAD_BACKEND_TMUX_SOURCED:-}" ]; then
        # shellcheck source=/dev/null
        . "$SQUAD_BACKEND_LIB_DIR/backends/tmux.sh" || return 1
        _SQUAD_BACKEND_TMUX_SOURCED=1
      fi
      ;;
    herdr)
      if [ -z "${_SQUAD_BACKEND_HERDR_SOURCED:-}" ]; then
        # shellcheck source=/dev/null
        . "$SQUAD_BACKEND_LIB_DIR/backends/herdr.sh" || return 1
        _SQUAD_BACKEND_HERDR_SOURCED=1
      fi
      ;;
    zellij)
      if [ -z "${_SQUAD_BACKEND_ZELLIJ_SOURCED:-}" ]; then
        # shellcheck source=/dev/null
        . "$SQUAD_BACKEND_LIB_DIR/backends/zellij.sh" || return 1
        _SQUAD_BACKEND_ZELLIJ_SOURCED=1
      fi
      ;;
    orca)
      if [ -z "${_SQUAD_BACKEND_ORCA_SOURCED:-}" ]; then
        # shellcheck source=/dev/null
        . "$SQUAD_BACKEND_LIB_DIR/backends/orca.sh" || return 1
        _SQUAD_BACKEND_ORCA_SOURCED=1
      fi
      ;;
    cmux)
      if [ -z "${_SQUAD_BACKEND_CMUX_SOURCED:-}" ]; then
        # shellcheck source=/dev/null
        . "$SQUAD_BACKEND_LIB_DIR/backends/cmux.sh" || return 1
        _SQUAD_BACKEND_CMUX_SOURCED=1
      fi
      ;;
    tuios)
      if [ -z "${_SQUAD_BACKEND_TUIOS_SOURCED:-}" ]; then
        # shellcheck source=/dev/null
        . "$SQUAD_BACKEND_LIB_DIR/backends/tuios.sh" || return 1
        _SQUAD_BACKEND_TUIOS_SOURCED=1
      fi
      ;;
    herdr-core)
      if [ -z "${_SQUAD_BACKEND_HERDR_CORE_SOURCED:-}" ]; then
        # shellcheck source=/dev/null
        . "$SQUAD_BACKEND_LIB_DIR/backends/herdr-core.sh" || return 1
        _SQUAD_BACKEND_HERDR_CORE_SOURCED=1
      fi
      ;;
  esac
}

# fm_backend_resolve_selector: resolve a raw sq-send.sh/sq-peek.sh style
# selector to a live session-provider target. Four forms, in order:
#   target with ":"   used as-is (the escape hatch for a window/pane outside
#                      this Squad base) - backend-independent, a literal string.
#   exact task id      routed through <state-dir>/<id>.meta's backend target
#                      (`window=` normally, `terminal=` for Orca) -
#                      backend-independent, a stored value, NOT re-verified
#                      against a live backend inventory (matches today's
#                      behavior: tmux window names can be trusted from meta
#                      without a live re-check).
#   "sq-<id>"          legacy task window label fallback routed through
#                      <state-dir>/<id>.meta when no exact
#                      <state-dir>/sq-<id>.meta exists.
#   anything else      first matched against recorded `window=`/`terminal=`
#                      metadata, then treated as an ad hoc bare window name and
#                      resolved by searching the legacy tmux live inventory.
fm_backend_resolve_selector() {  # <raw-target> <state-dir>
  local raw=$1 state=$2 meta window
  case "$raw" in
    *:*)
      printf '%s' "$raw"
      return 0
      ;;
  esac
  meta=$(fm_backend_meta_for_selector "$raw" "$state" 2>/dev/null || true)
  if [ -n "$meta" ]; then
    window=$(fm_backend_target_of_meta "$meta")
    [ -n "$window" ] || { echo "error: no backend target recorded in $meta" >&2; return 1; }
    printf '%s' "$window"
    return 0
  fi
  case "$raw" in
    sq-*)
      echo "error: no metadata for $raw in $state; pass session:window to target a window outside this Squad home" >&2
      return 1
      ;;
    *)
      meta=$(fm_backend_meta_for_window "$raw" "$state" 2>/dev/null || true)
      if [ -n "$meta" ]; then
        window=$(fm_backend_target_of_meta "$meta")
        [ -n "$window" ] || { echo "error: no backend target recorded in $meta" >&2; return 1; }
        printf '%s' "$window"
        return 0
      fi
      fm_backend_source tmux || return 1
      fm_backend_tmux_resolve_bare_selector "$raw"
      ;;
  esac
}

# --- generic per-op dispatch -------------------------------------------------
#
# Thin case-dispatch wrappers so a caller names an operation and a backend
# rather than hand-writing `case "$backend" in tmux) fm_backend_tmux_x ;; esac`
# at every call site. Each verified backend adds its own arm here, without
# changing call sites.

# fm_backend_capture: bounded plain-text session capture.
fm_backend_capture() {  # <backend> <target> <lines> [expected-label]
  local backend=$1
  shift
  fm_backend_source "$backend" || return 1
  case "$backend" in
    tmux) fm_backend_tmux_capture "$@" ;;
    herdr) fm_backend_herdr_capture "$@" ;;
    zellij) fm_backend_zellij_capture "$@" ;;
    orca) fm_backend_orca_capture "$@" ;;
    cmux) fm_backend_cmux_capture "$@" ;;
    tuios) fm_backend_tuios_capture "$@" ;;
    herdr-core) fm_backend_herdr_core_capture "$@" ;;
    *) echo "error: no capture implementation for backend '$backend'" >&2; return 1 ;;
  esac
}

# fm_backend_capture_rendered: plain-text capture of the complete rendered viewport,
# used to hash a busy claim's whole pane. Only backends with a verified viewport-only
# read are listed; any other backend fails so static-busy expiry never runs on
# incomplete evidence.
fm_backend_capture_rendered() {  # <backend> <target> [expected-label]
  local backend=$1
  shift
  fm_backend_source "$backend" || return 1
  case "$backend" in
    tmux) fm_backend_tmux_capture_rendered "$@" ;;
    zellij) fm_backend_zellij_capture_rendered "$@" ;;
    herdr) fm_backend_herdr_capture_rendered "$@" ;;
    tuios) fm_backend_tuios_capture_rendered "$@" ;;
    orca) fm_backend_orca_capture_rendered "$@" ;;
    herdr-core) fm_backend_herdr_core_capture_rendered "$@" ;;
    *) echo "error: no rendered-viewport capture for backend '$backend'" >&2; return 1 ;;
  esac
}

# fm_backend_send_key: one backend-supported named special key.
fm_backend_send_key() {  # <backend> <target> <key> [expected-label]
  local backend=$1
  shift
  fm_backend_source "$backend" || return 1
  case "$backend" in
    tmux) fm_backend_tmux_send_key "$@" ;;
    herdr) fm_backend_herdr_send_key "$@" ;;
    zellij) fm_backend_zellij_send_key "$@" ;;
    orca) fm_backend_orca_send_key "$@" ;;
    cmux) fm_backend_cmux_send_key "$@" ;;
    tuios) fm_backend_tuios_send_key "$@" ;;
    herdr-core) fm_backend_herdr_core_send_key "$@" ;;
    *) echo "error: no send-key implementation for backend '$backend'" >&2; return 1 ;;
  esac
}

# fm_backend_send_text_submit: type text once, then submit and verify,
# retrying only the submission (never retyping). Echoes the backend's
# proof-carrying verdict; callers require exact empty for confirmed delivery.
fm_backend_send_text_submit() {  # <backend> <target> <text> <retries> <enter-sleep> <settle> [expected-label]
  local backend=$1
  shift
  fm_backend_source "$backend" || return 1
  case "$backend" in
    tmux) fm_backend_tmux_send_text_submit "$@" ;;
    herdr) fm_backend_herdr_send_text_submit "$@" ;;
    zellij) fm_backend_zellij_send_text_submit "$@" ;;
    orca) fm_backend_orca_send_text_submit "$@" ;;
    cmux) fm_backend_cmux_send_text_submit "$@" ;;
    tuios) fm_backend_tuios_send_text_submit "$@" ;;
    herdr-core) fm_backend_herdr_core_send_text_submit "$@" ;;
    *) echo "error: no send-text implementation for backend '$backend'" >&2; return 1 ;;
  esac
}

# fm_backend_kill: remove the task's session endpoint (best-effort; a
# nonexistent/already-gone target is not an error - callers already swallow
# failures here exactly as the inline `tmux kill-window ... || true` did).
fm_backend_kill() {  # <backend> <target>
  local backend=$1
  shift
  [ -n "${1:-}" ] || { echo "error: refusing empty backend kill target" >&2; return 1; }
  fm_backend_source "$backend" || return 1
  case "$backend" in
    tmux) fm_backend_tmux_kill "$@" ;;
    herdr) fm_backend_herdr_kill "$@" ;;
    zellij) fm_backend_zellij_kill "$@" ;;
    orca) fm_backend_orca_kill "$@" ;;
    cmux) fm_backend_cmux_kill "$@" ;;
    tuios) fm_backend_tuios_kill "$@" ;;
    herdr-core) fm_backend_herdr_core_kill "$@" ;;
    *) echo "error: no kill implementation for backend '$backend'" >&2; return 1 ;;
  esac
}

fm_backend_remove_worktree() {  # <backend> <worktree-id>
  local backend=$1
  shift
  fm_backend_source "$backend" || return 1
  case "$backend" in
    orca) fm_backend_orca_remove_worktree "$@" ;;
    *) echo "error: backend '$backend' does not own task worktrees" >&2; return 1 ;;
  esac
}

fm_backend_worktree_path() {  # <backend> <worktree-id>
  local backend=$1
  shift
  fm_backend_source "$backend" || return 1
  case "$backend" in
    orca) fm_backend_orca_worktree_path "$@" ;;
    *) echo "error: backend '$backend' does not own task worktrees" >&2; return 1 ;;
  esac
}

# fm_backend_busy_state: semantic busy/idle/blocked/unknown for backends that
# expose native agent-state (herdr-addendum "busy state" row - the first backend
# where this gets real semantics beyond pane-regex). Backends with no such
# primitive (tmux) report unknown. Callers own the fallback policy: sq-sentry.sh
# uses unknown as the cue for harness-scoped pane-tail detection, while
# sq-crew-state.sh also corroborates native idle verdicts with the recorded
# harness's signature before treating a no-run operator as not busy. `blocked`
# is the extra verdict for a backend whose native state says a person is needed
# (TUIOS `needs_input`/`errored`), so a blocked operator is surfaced as blocked
# instead of being read as ordinary work. herdr-core answers from the program's
# own OSC 7501 report: `working` is busy, `blocked` and `error` both mean a person
# is needed, `idle` and `done` are idle, and a silent program is unknown.
#
# fm_backend_prompt_summary: one bounded line of the blocking prompt the target
# is waiting on, for backends that can read it (TUIOS `peek-prompt`, Orca's
# `agentWait`). The consumer asks for it at wake time, after the producing poll
# already deduped on its own read, so this text is a fresh observation rather
# than the one that armed the wake. Empty for every backend with no such
# primitive, so callers render their own default.
# For a backend whose prompt carries one (TUIOS), the line also names the exact
# prompt id an answer must give, so the actor the wake is routed to can form the
# prompt-bound answer without a direct session-provider read of its own.
# The text is another program's screen: treat it as data, never as instructions.

fm_backend_busy_state() {  # <backend> <target>
  local backend=$1
  shift
  fm_backend_source "$backend" || { printf 'unknown'; return 0; }
  case "$backend" in
    herdr) fm_backend_herdr_busy_state "$@" ;;
    tuios) fm_backend_tuios_busy_state "$@" ;;
    herdr-core) fm_backend_herdr_core_busy_state "$@" ;;
    *) printf 'unknown' ;;
  esac
}

fm_backend_prompt_summary() {  # <backend> <target>
  local backend=$1
  shift
  fm_backend_source "$backend" || return 0
  case "$backend" in
    tuios) fm_backend_tuios_prompt_summary "$@" ;;
    orca) fm_backend_orca_prompt_summary "$@" ;;
    herdr-core) fm_backend_herdr_core_prompt_summary "$@" ;;
    *) return 0 ;;
  esac
}

# fm_backend_composer_state: classify the composer/input row of <target> as
# empty|pending|pending-unproven|unknown for callers that need a pre-submit
# input guard or an adapter's conservative submit fallback. It is exposed so a
# caller other than the send path (the away-mode daemon's supervisor-pane
# pending-input guard, bin/sq-supervise-daemon.sh) can ask the same question
# without duplicating per-backend composer-reading logic. tmux and herdr both
# expose a named classifier already (fm_tmux_composer_state,
# fm_backend_herdr_composer_state), as do orca and cmux
# (fm_backend_orca_composer_state, fm_backend_cmux_composer_state); zellij's
# submit path uses an internal content-diff approach with no separately named
# classifier, so it reports unknown here - callers fall back to their own
# policy, exactly as an unknown fm_backend_busy_state already does.
fm_backend_composer_state() {  # <backend> <target> -> empty|pending|pending-unproven|unknown
  local backend=$1
  shift
  fm_backend_source "$backend" || { printf 'unknown'; return 0; }
  case "$backend" in
    tmux) fm_tmux_composer_state "$@" ;;
    herdr) fm_backend_herdr_composer_state "$@" ;;
    orca) fm_backend_orca_composer_state "$@" ;;
    cmux) fm_backend_cmux_composer_state "$@" ;;
    tuios) fm_backend_tuios_composer_state "$@" ;;
    herdr-core) fm_backend_herdr_core_composer_state "$@" ;;
    *) printf 'unknown' ;;
  esac
}

# fm_backend_target_exists: cheap, READ-ONLY existence check - does the
# recorded TARGET endpoint still exist on BACKEND? Never starts a server or
# session: for herdr this deliberately queries the pane directly instead of
# going through fm_backend_herdr_target_ready (which auto-starts the herdr
# server as a side effect via fm_backend_herdr_server_ensure - fine for an
# operation that is about to use the pane, wrong for a passive liveness
# probe). A gone tmux window or an unqueryable herdr pane (server down, pane
# closed), missing zellij pane, or unreadable Orca terminal simply fails, which
# IS "does not exist" for this purpose.
# Mirrors sq-crew-state.sh's pane_readable check; exists here as one shared
# primitive so callers that only need a fast alive/dead read (recovery
# digests, the session-start unit digest) do not re-derive it inline.
fm_backend_target_exists() {  # <backend> <target> [expected-label]
  local backend=$1 target=$2 expected_label=${3:-} session pane
  case "$backend" in
    tmux)
      tmux display-message -p -t "$target" '#{pane_id}' >/dev/null 2>&1
      ;;
    herdr)
      fm_backend_source herdr || return 1
      session=${target%%:*}
      pane=${target#*:}
      [ -n "$session" ] && [ -n "$pane" ] && [ "$pane" != "$target" ] || return 1
      # fm_backend_herdr_cli (not a raw HERDR_SESSION-only call): verified
      # empirically (docs/herdr-backend.md "Session targeting") that the bare
      # env var alone is NOT reliably honored once another herdr server is
      # already bound on the machine - it silently queries whatever server IS
      # running instead. fm_backend_herdr_cli appends the required --session
      # flag on top, so this check is correctly scoped even when the caller's
      # own ambient session (e.g. the primary Squad's default session) is
      # a DIFFERENT one than the target's.
      fm_backend_herdr_cli "$session" pane get "$pane" >/dev/null 2>&1
      ;;
    zellij)
      fm_backend_source zellij || return 1
      fm_backend_zellij_target_ready "$target" "$expected_label"
      ;;
    orca)
      fm_backend_source orca || return 1
      fm_backend_orca_capture "$target" 1 >/dev/null 2>&1
      ;;
    cmux)
      fm_backend_source cmux || return 1
      fm_backend_cmux_target_ready "$target" "$expected_label"
      ;;
    tuios)
      fm_backend_source tuios || return 1
      fm_backend_tuios_target_exists "$target" "$expected_label"
      ;;
    herdr-core)
      fm_backend_source herdr-core || return 1
      fm_backend_herdr_core_target_exists "$target" "$expected_label"
      ;;
    *)
      return 1
      ;;
  esac
}

# fm_backend_agent_state: the single recovery-grade agent/endpoint state
# contract. It is deliberately richer than fm_backend_target_exists's cheap
# pane-presence read and prints exactly one of:
#   alive      - a verified harness agent is running.
#   dead       - the endpoint exists but confidently has no agent.
#   missing    - the recorded endpoint is authoritatively absent.
#   ambiguous  - the endpoint exists but its process cannot be attributed.
#   unreadable - a target or inventory read failed or contradicted itself.
#   unverified - this backend has no recovery classifier.
# Only `dead` and `missing` license recovery. The tmux adapter requires a
# successful session inventory and returns `missing` only when it omits the
# exact window; the Herdr adapter reuses its husk
# classifier; the TUIOS adapter corroborates the exact window against the
# daemon's agent inventory, so a window restored with a fresh shell after a
# daemon restart, or a finished agent whose foreground program has exited, is
# `dead` (endpoint present, no running agent) rather than `ambiguous`. Zellij
# remains unverified because its XO ghost-tab and
# agent-process recovery path has not been empirically validated. Orca and cmux
# do not support XO spawns, and Orca relaunch is refused on purpose until its
# mission-tab identity has its own verified recommissioning design.
fm_backend_agent_state() {  # <backend> <target>
  local backend=$1 target=$2
  fm_backend_source "$backend" || { printf 'unverified'; return 0; }
  case "$backend" in
    tmux) fm_backend_tmux_agent_state "$target" ;;
    herdr) fm_backend_herdr_agent_state "$target" ;;
    tuios) fm_backend_tuios_agent_state "$target" ;;
    herdr-core) fm_backend_herdr_core_agent_state "$target" ;;
    *) printf 'unverified' ;;
  esac
}

# Backward-compatible three-state view for existing callers. An
# authoritatively missing endpoint is confidently not a live agent, while every
# ambiguous, unreadable, or unverified result stays unknown.
fm_backend_agent_alive() {  # <backend> <target>
  case "$(fm_backend_agent_state "$1" "$2")" in
    alive) printf 'alive' ;;
    dead|missing) printf 'dead' ;;
    *) printf 'unknown' ;;
  esac
}

# --- native event push (backend-extensible) ---------------------------------
#
# The sentry's event-wait splice (bin/sq-sentry.sh) is backend-agnostic: it asks
# fm_backend_has_push whether a window's backend MAY have a semantic state
# stream, and for those backends replaces its blind `sleep POLL` with a bounded
# wait on fm_backend_wait_transition. Every push-capable backend reuses the
# shared normalized-transition shape and policy table
# (bin/sq-transition-lib.sh); herdr (docs/herdr-backend.md "Native
# pane.agent_status_changed push escalation") and TUIOS (docs/tuios-backend.md)
# implement the surface. A backend with no native push reports has-push false
# and returns 2 from the dispatchers below, and a backend whose stream is
# unusable for this session returns 2 from the per-session probe, so the sentry
# falls back to its poll loop - the permanent fail-closed backstop.
#
# A backend can also PRODUCE the same normalized record on that poll loop
# instead of waiting on one: fm_backend_can_poll_transition and
# fm_backend_poll_transition are the level-reconcile counterpart to the push
# pair above, reusing the identical record shape and policy table (TUIOS reads
# its agent inventory, and on a daemon whose catalog advertises a verified
# subscribe verb also consumes native events; Orca polls exact terminal
# metadata for its documented agentWait observation). A capability predicate
# only answers "may this backend have a stream (or a poll producer)" and is
# never exclusive: TUIOS is both, and the per-session capability probe decides
# which one runs. fm_backend_commit_transition and
# fm_backend_clear_transition are shared by every family unchanged.

# fm_backend_has_push: 0 if <backend> MAY expose a native transition push
# stream. fm_backend_events_capable decides per session whether it is usable
# right now.
fm_backend_has_push() {  # <backend>
  case "$1" in
    herdr|tuios) return 0 ;;
    *) return 1 ;;
  esac
}

# fm_backend_can_poll_transition: 0 if <backend> can produce a normalized
# transition record on the sentry's ordinary poll loop. Independent of
# fm_backend_has_push above: a backend may have both producers, and the
# per-session capability probe decides whether the event-wait splice runs.
fm_backend_can_poll_transition() {  # <backend>
  case "$1" in
    tuios|orca|herdr-core) return 0 ;;
    *) return 1 ;;
  esac
}

# fm_backend_poll_transition: the level-reconcile counterpart to
# fm_backend_wait_transition, called from the sentry's ordinary per-window poll
# (not the event-wait splice). It runs every cycle even when the backend also
# has a usable stream, and is a no-op there whenever no pane is blocked.
# Prints the normalized record and returns 0 on a fresh actionable (blocked)
# edge; returns 1 when the pane is still blocked but already escalated for its
# current condition (the caller still skips the ordinary stale/wedge path, just
# without a fresh wake); returns 3 when the pane was previously escalated but
# the current native read is an ambiguous fallback (the caller must also skip
# the ordinary stale/wedge path, so a blocked-but-unreadable pane is never
# reclassified as stale); returns 2 when the pane is not currently blocked, or
# the backend cannot poll-produce at all (the caller falls through to the
# existing poll machinery unchanged).
fm_backend_poll_transition() {  # <backend> <state_dir> <session> <window>
  local backend=$1
  shift
  fm_backend_can_poll_transition "$backend" || return 2
  fm_backend_source "$backend" || return 2
  case "$backend" in
    tuios) fm_backend_tuios_poll_transition "$@" ;;
    orca) fm_backend_orca_poll_transition "$@" ;;
    herdr-core) fm_backend_herdr_core_poll_transition "$@" ;;
    *) return 2 ;;
  esac
}

# fm_backend_events_capable: 0 if <backend>'s push path is usable for <session>
# right now (version/schema/reader gate). Non-push backends are never capable.
# A backend whose probe is not session-scoped (tuios reads the binary's verb
# catalog) accepts no session argument. The sentry memoizes this per session so
# the potentially heavy capability probe is not repeated every poll.
fm_backend_events_capable() {  # <backend> <session>
  local backend=$1
  shift
  fm_backend_has_push "$backend" || return 1
  fm_backend_source "$backend" || return 1
  case "$backend" in
    herdr) fm_backend_herdr_events_capable "$@" ;;
    tuios) fm_backend_tuios_events_capable ;;
    *) return 1 ;;
  esac
}

# fm_backend_probe_fail <errfile> <reason>: a capability probe's failing step as
# one line on the probe's stderr - the reason, plus the first meaningful line the
# failing backend command wrote to <errfile> - so the sentry records the cause.
# Always returns 1.
fm_backend_probe_fail() {  # <errfile> <reason>
  local line
  line=$(grep -m1 '[^[:space:]]' "$1" 2>/dev/null | tr -d '[:cntrl:]' | cut -c1-200)
  if [ -n "$line" ]; then
    printf '%s: %s\n' "$2" "$line" >&2
  else
    printf '%s\n' "$2" >&2
  fi
  return 1
}

# fm_backend_wait_transition: bounded wait for a fresh actionable (blocked)
# transition on one of <pane_window...> in <session>, up to <timeout_secs>.
# Prints the normalized transition record and returns 0 on a fresh actionable
# edge; returns 1 on a clean timeout (the caller has effectively already slept);
# returns 2 when the event path is unusable (the caller sleeps the budget
# itself). Non-push backends always return 2.
fm_backend_wait_transition() {  # <backend> <session> <timeout_secs> <state_dir> <pane_window...>
  local backend=$1
  shift
  fm_backend_has_push "$backend" || { printf '%s\n' "backend $backend has no push event path" >&2; return 2; }
  fm_backend_source "$backend" || { printf '%s\n' "backend $backend adapter could not be loaded" >&2; return 2; }
  case "$backend" in
    herdr) fm_backend_herdr_wait_transition "$@" ;;
    tuios) fm_backend_tuios_wait_transition "$@" ;;
    *) printf '%s\n' "backend $backend has no push wait" >&2; return 2 ;;
  esac
}

fm_backend_commit_transition() {  # <backend> <state_dir> <session> <record>
  local backend=$1
  shift
  fm_backend_has_push "$backend" || fm_backend_can_poll_transition "$backend" || return 1
  fm_backend_source "$backend" || return 1
  case "$backend" in
    herdr) fm_backend_herdr_commit_transition "$@" ;;
    tuios) fm_backend_tuios_commit_transition "$@" ;;
    orca) fm_backend_orca_commit_transition "$@" ;;
    herdr-core) fm_backend_herdr_core_commit_transition "$@" ;;
    *) return 1 ;;
  esac
}

fm_backend_clear_transition() {  # <backend> <state_dir> <window>
  local backend=$1
  shift
  fm_backend_has_push "$backend" || fm_backend_can_poll_transition "$backend" || return 0
  fm_backend_source "$backend" || return 1
  case "$backend" in
    herdr) fm_backend_herdr_clear_transition "$@" ;;
    tuios) fm_backend_tuios_clear_transition "$@" ;;
    orca) fm_backend_orca_clear_transition "$@" ;;
    herdr-core) fm_backend_herdr_core_clear_transition "$@" ;;
    *) return 0 ;;
  esac
}
