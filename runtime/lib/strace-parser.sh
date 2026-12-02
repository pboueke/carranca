#!/usr/bin/env bash
# carranca/runtime/lib/strace-parser.sh — shared strace execve output parser
# Sourced by both logger.sh (legacy path) and observer.sh (independent observer).
#
# Requires: $SESSION_ID, timestamp(), write_log() or a FIFO_PATH to be set by the caller.
# The caller sets STRACE_EVENT_SOURCE to control the "source" field in events.

# shellcheck source=json.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/json.sh"

STRACE_EVENT_SOURCE="${STRACE_EVENT_SOURCE:-strace}"

# Parse a single strace output line and emit an execve_event.
# Usage: strace_line_to_event "$line"
# Writes to FIFO if STRACE_WRITE_FIFO is set, otherwise calls write_log().
strace_line_to_event() {
  local line="$1"

  # Skip lines that don't contain execve or execveat
  case "$line" in
    *execve\(*|*execveat\(*) ;;
    *) return ;;
  esac

  # Extract pid: [pid 42] prefix or default to 0
  local pid=0
  case "$line" in
    \[pid\ *)
      pid="$(printf '%s' "$line" | awk -F'[][ ]+' '{print $3}')"
      ;;
  esac

  # Extract binary path: first argument to execve("...") or second to execveat(dirfd, "...")
  local binary=""
  case "$line" in
    *execveat\(*)
      binary="$(printf '%s' "$line" | sed -n -E 's/.*execveat\([^,]*,[[:space:]]*"([^"]*)".*/\1/p')"
      ;;
    *execve\(*)
      binary="$(printf '%s' "$line" | sed -n -E 's/.*execve\("([^"]*)".*/\1/p')"
      ;;
  esac
  [ -z "$binary" ] && return

  # Extract argv: the bracket list ["arg0", "arg1", ...]
  # Match from ", [" up to "], 0x" or "], /* " (envp) so "]" inside quoted args doesn't truncate.
  local argv_str=""
  argv_str="$(printf '%s' "$line" | sed -n -E 's/.*, (\[.*\]), (0x|\/\* |\[\/\* ).*/\1/p')"
  if [ -z "$argv_str" ]; then
    argv_str="$(printf '%s' "$line" | sed -n -E 's/.*, (\[.*\]).*/\1/p')"
  fi
  [ -z "$argv_str" ] && argv_str="[]"

  # JSON-escape untrusted values before interpolation
  binary="$(json_escape "$binary")"
  argv_str="$(json_escape "$argv_str")"

  local token_field=""
  if [ -n "${OBSERVER_TOKEN:-}" ]; then
    # Validate that OBSERVER_TOKEN contains only hex characters
    if [[ "$OBSERVER_TOKEN" =~ ^[0-9a-fA-F]+$ ]]; then
      token_field=",\"_observer_token\":\"$OBSERVER_TOKEN\""
    fi
  fi

  local event="{\"type\":\"execve_event\",\"source\":\"$(json_escape "$STRACE_EVENT_SOURCE")\",\"ts\":\"$(timestamp)\",\"session_id\":\"$(json_escape "$SESSION_ID")\",\"pid\":$pid,\"binary\":\"$binary\",\"argv\":\"$argv_str\"$token_field}"

  if [ "${STRACE_WRITE_FIFO:-}" = "true" ] && [ -p "${FIFO_PATH:-}" ]; then
    if command -v timeout >/dev/null 2>&1; then
      timeout "${FIFO_WRITE_TIMEOUT:-5}" bash -c 'printf "%s\n" "$1" > "$2"' _ "$event" "$FIFO_PATH" 2>/dev/null
    else
      printf '%s\n' "$event" > "$FIFO_PATH" 2>/dev/null
    fi
  else
    write_log "$event"
  fi
}
