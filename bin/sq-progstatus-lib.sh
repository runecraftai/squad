#!/usr/bin/env bash
# sq-progstatus-lib.sh - emit one TUIOS Program Status Protocol report.
#
# TUIOS knows the state of the agent panes it runs, because every dispatched
# harness carries its integration, but it knows nothing about Squad's own long
# operations. The Program Status Protocol (OSC 7501) closes that gap: any program
# reports state, progress and a one-line message in one escape sequence written to
# its controlling terminal, and the daemon shows it in the rail, the pane title and
# the Inbox. No hook, socket or plugin is involved.
#
# Source this and call:
#
#   fm_progstatus <state> <app> <msg> [--progress N] [--id ID] [--kind KIND]
#
# <state> is idle, working, done, blocked, error or clear.
# <app> is the reporting program's name: 1-32 bytes of letters, digits, '.', '_', '+' or '-'.
# <msg> is the one line a person reads: at most 2048 bytes, base64 encoded on the wire.
# --progress is a whole number from 0 to 100.
# --id addresses a child record: at most 8 '/'-joined parts of 1-32 such bytes each, and at most 128 bytes whole.
# --kind says what a blocked report waits for: permission, question or auth, and is refused with any other state.
#
# The sequence goes to /dev/tty only, never to stdout or stderr, so piping or
# capturing the caller's output neither breaks it nor captures it. State, id, kind,
# progress and app are plain protocol tokens; only msg is base64 encoded.
# Keys appear in the order the reference emitter uses, so the bytes match
# `tuios status --stdout` exactly.
#
# Silence is the only failure mode. Outside a TUIOS pane, with no writable
# /dev/tty, with a value the protocol refuses, or with a sequence that would
# exceed 4096 bytes, nothing is written at all - a report that breaks a protocol
# limit is dropped whole rather than truncated, because the daemon discards it
# whole anyway. The function always returns 0, so a caller under `set -e` is never
# failed, slowed or redirected by it.
#
# One call writes exactly one sequence: no retry, no loop, no buffering, and no
# configuration switch.

# Longest sequence the protocol accepts. A report that breaks this is discarded.
SQ_PROGSTATUS_SEQ_MAX=4096

# fm_progstatus <state> <app> <msg> [--progress N] [--id ID] [--kind KIND]
fm_progstatus() {
  # Not in a TUIOS pane: nothing reads the sequence, so write nothing.
  [ -n "${TUIOS_SESSION:-}" ] || return 0

  local state app msg progress='' id='' kind=''
  local has_progress=0

  [ "$#" -ge 3 ] || return 0
  state=$1
  app=$2
  msg=$3
  shift 3

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --progress)
        [ "$#" -ge 2 ] || return 0
        progress=$2
        has_progress=1
        shift 2
        ;;
      --id)
        [ "$#" -ge 2 ] || return 0
        id=$2
        shift 2
        ;;
      --kind)
        [ "$#" -ge 2 ] || return 0
        kind=$2
        shift 2
        ;;
      *) return 0 ;;
    esac
  done

  # Byte lengths below come from ${#var}, so count bytes and not characters.
  local LC_ALL=C

  case "$state" in
    idle | working | done | blocked | error | clear) ;;
    *) return 0 ;;
  esac

  if [ -n "$kind" ]; then
    [ "$state" = blocked ] || return 0
    case "$kind" in
      permission | question | auth) ;;
      *) return 0 ;;
    esac
  fi

  if [ "$has_progress" -eq 1 ]; then
    case "$progress" in
      '' | *[!0-9]*) return 0 ;;
    esac
    [ "${#progress}" -le 3 ] || return 0
    [ "$progress" -le 100 ] || return 0
  fi

  # The protocol's token alphabet, shared by app and by each id part.
  [[ "$app" =~ ^[A-Za-z0-9._+-]{1,32}$ ]] || return 0

  if [ -n "$id" ]; then
    [ "${#id}" -le 128 ] || return 0
    [[ "$id" =~ ^[A-Za-z0-9._+-]{1,32}(/[A-Za-z0-9._+-]{1,32}){0,7}$ ]] || return 0
  fi

  [ "${#msg}" -le 2048 ] || return 0

  # The group's stderr covers the missing-command diagnostic of base64 and tr
  # as well as their own errors, so a caller with a bare PATH stays silent.
  local msg_b64
  msg_b64=$( { printf '%s' "$msg" | base64 | tr -d '\n'; } 2>/dev/null ) || return 0
  [ -n "$msg_b64" ] || return 0

  local seq
  seq=$'\033]7501;'"state=$state"
  [ -z "$id" ] || seq+=":id=$id"
  [ -z "$kind" ] || seq+=":kind=$kind"
  [ "$has_progress" -eq 0 ] || seq+=":progress=$progress"
  seq+=":app=$app:msg=$msg_b64"
  seq+=$'\033\\'

  [ "${#seq}" -le "$SQ_PROGSTATUS_SEQ_MAX" ] || return 0

  # /dev/tty is the protocol's channel; the group's stderr keeps a missing or
  # unwritable terminal silent instead of printing bash's redirection error.
  { printf '%s' "$seq" >/dev/tty; } 2>/dev/null || :
  return 0
}
