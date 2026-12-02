#!/usr/bin/env bash
# carranca logger — reads events from FIFO + file watcher, writes JSONL session log
#
# This script is the ENTRYPOINT of the logger container. It:
# 1. Creates the FIFO on the shared tmpfs
# 2. Sets chattr +a on the log file (degrades gracefully)
# 3. Starts inotifywait (or fswatch as fallback) in background (degrades gracefully)
# 4. Reads FIFO events in foreground
# 5. Merges all events with monotonic seq numbers into the JSONL log
# 6. On SIGTERM: writes logger_stop event and exits
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=lib/json.sh
source "$SCRIPT_DIR/lib/json.sh"

FIFO_PATH="/fifo/events"
SESSION_ID="${SESSION_ID:-unknown}"
REPO_ID="${REPO_ID:-unknown}"
REPO_NAME="${REPO_NAME:-unknown}"
REPO_PATH="${REPO_PATH:-unknown}"
AGENT_NAME="${AGENT_NAME:-unknown}"
AGENT_ADAPTER="${AGENT_ADAPTER:-unknown}"
ENGINE="${ENGINE:-unknown}"
LOG_FILE="/state/${SESSION_ID}.jsonl"
SEQ_FILE="/tmp/carranca-seq"
SEQ_LOCK="/tmp/carranca-seq.lock"
HMAC_KEY_FILE="/state/${SESSION_ID}.hmac-key"
HMAC_KEY=""
PREV_HMAC_FILE="/tmp/carranca-prev-hmac"
CHECKSUM_FILE="/state/${SESSION_ID}.checksums"
PREV_CHECKSUM_FILE="/tmp/carranca-prev-checksum"
TRACER_PID_FILE="/tmp/carranca-tracer.pid"
CARRANCA_TMPDIR="${CARRANCA_TMPDIR:-/state}"

RESOURCE_INTERVAL="${RESOURCE_INTERVAL:-10}"
RESOURCE_MEMORY_LIMIT="${RESOURCE_MEMORY_LIMIT:-}"
MAX_DURATION="${MAX_DURATION:-0}"
ENFORCE_WATCHED_PATHS="${ENFORCE_WATCHED_PATHS:-}"
ENFORCED_PATHS="${ENFORCED_PATHS:-}"
DEGRADED_GLOBS="${DEGRADED_GLOBS:-}"
NETWORK_MODE="${NETWORK_MODE:-full}"
NETWORK_POLICY_RULES="${NETWORK_POLICY_RULES:-}"
AGENT_CONTAINER_NAME="${AGENT_CONTAINER_NAME:-}"

# FIFO forgery detection state (Phase 5.2)
SESSION_START_TS=""
PREV_FIFO_TS_FILE="${PREV_FIFO_TS_FILE:-/tmp/carranca-prev-fifo-ts}"

# Observer token for authenticating observer-sourced FIFO events (Phase 5.1).
# Written to /state/ (accessible to logger and observer, not agent).
OBSERVER_TOKEN_FILE="/state/${SESSION_ID}.observer-token"
OBSERVER_TOKEN=""

# --- Helpers ---

timestamp() {
  date -u +%Y-%m-%dT%H:%M:%S.%3NZ
}

# Convert ISO 8601 timestamp to epoch seconds (portable).
_ts_to_epoch() {
  local ts="$1"
  # Remove trailing Z, replace T with space for date parsing
  local cleaned="${ts%Z}"
  cleaned="${cleaned/T/ }"
  date -u -d "$cleaned" +%s 2>/dev/null || echo 0
}

# Strip seq and hmac fields from a JSON line if present.
# The logger is the sole authority on these fields — FIFO events must not contain them.
_strip_fifo_injected_fields() {
  local line="$1"
  # Remove "seq":N and "hmac":"..." fields (with optional whitespace and leading comma)
  line="$(printf '%s' "$line" | sed -E 's/,[[:space:]]*"seq"[[:space:]]*:[[:space:]]*[0-9]+//g; s/"seq"[[:space:]]*:[[:space:]]*[0-9]+[[:space:]]*,?[[:space:]]*//g')"
  line="$(printf '%s' "$line" | sed -E 's/,[[:space:]]*"hmac"[[:space:]]*:[[:space:]]*"[^"]*"//g; s/"hmac"[[:space:]]*:[[:space:]]*"[^"]*"[[:space:]]*,?[[:space:]]*//g')"
  printf '%s' "$line"
}

# Atomically increment the seq counter and write an event to the log.
# Uses flock + a file-based counter to handle concurrent writers
# (FIFO reader + inotifywait background process).
write_log() {
  local line="$1"
  {
    flock 9
    local seq
    seq=$(cat "$SEQ_FILE" 2>/dev/null || echo 0)
    seq=$((seq + 1))
    echo "$seq" > "$SEQ_FILE"
    # Guard: verify the line ends with } before performing string surgery.
    # If it doesn't, skip this line to avoid producing broken JSON.
    if [[ "$line" != *"}" ]]; then
      echo "write_log: WARNING: skipping line not ending with '}': ${line:0:120}" >&2
      return
    fi
    # Read shared HMAC chain state from file (survives across subshells)
    local prev_hmac
    prev_hmac="$(cat "$PREV_HMAC_FILE" 2>/dev/null || echo 0)"
    # Inject seq into the JSON object
    local line_with_seq="${line%\}},\"seq\":$seq}"
    # Extract ts for HMAC input
    local ts
    ts="$(printf '%s' "$line_with_seq" | grep -o '"ts":"[^"]*"' | head -1 | cut -d'"' -f4)"
    # Compute HMAC over: prev_hmac | seq | ts | line_with_seq
    local hmac_input="${prev_hmac}|${seq}|${ts}|${line_with_seq}"
    local hmac_value
    hmac_value="$(compute_hmac "$hmac_input")"
    echo "$hmac_value" > "$PREV_HMAC_FILE"
    # Inject hmac and write to log file
    local final_line="${line_with_seq%\}},\"hmac\":\"$hmac_value\"}"
    printf '%s\n' "$final_line" >> "$LOG_FILE"
    # Write parallel checksum for tamper detection
    write_checksum "$final_line"
  } 9>"$SEQ_LOCK"
}

# Check if a file path matches any watched_paths pattern.
# WATCHED_PATHS is colon-separated (e.g., ".env:secrets/:*.key").
# Matching rules:
#   - If pattern ends with "/" → prefix match (path starts with /workspace/<pattern>)
#   - If pattern starts with "*." → suffix match (path ends with the extension)
#   - Otherwise → exact basename or path-suffix match
path_is_watched() {
  local filepath="$1"
  local pattern
  local -a patterns=()

  [ -z "${WATCHED_PATHS:-}" ] && return 1

  IFS=':' read -ra patterns <<< "$WATCHED_PATHS"

  for pattern in "${patterns[@]}"; do
    [ -z "$pattern" ] && continue
    case "$pattern" in
      */)
        # Directory prefix: check if path is under /workspace/<pattern>
        case "$filepath" in
          /workspace/"$pattern"*) return 0 ;;
        esac
        ;;
      \*.*)
        # Extension glob: check if path ends with the suffix
        local suffix="${pattern#\*}"
        case "$filepath" in
          *"$suffix") return 0 ;;
        esac
        ;;
      *)
        # Exact basename or path suffix match
        local basename="${filepath##*/}"
        if [ "$basename" = "$pattern" ] || [[ "$filepath" == */"$pattern" ]]; then
          return 0
        fi
        ;;
    esac
  done
  return 1
}

# Generate a per-session HMAC key and save it to /state/
# The key file lives outside the agent container for security.
generate_hmac_key() {
  HMAC_KEY="$(openssl rand -hex 32)"
  printf '%s\n' "$HMAC_KEY" > "$HMAC_KEY_FILE"
  if [ -n "${HOST_UID:-}" ] && [ -n "${AGENT_GID:-}" ]; then
    chown "$HOST_UID:$AGENT_GID" "$HMAC_KEY_FILE" 2>/dev/null || true
  fi
  chmod 0600 "$HMAC_KEY_FILE"
}

# Compute HMAC-SHA256 of a message using the session key.
compute_hmac() {
  local message="$1"
  printf '%s' "$message" | openssl dgst -sha256 -mac HMAC -macopt "hexkey:$HMAC_KEY" -hex 2>/dev/null | awk '{print $NF}'
}

# Write SHA-256 checksum of a log line to parallel checksum file.
# This provides tamper detection even when chattr +a is unavailable.
# Each checksum chains the previous hash, so reordering or deletion is detectable.
write_checksum() {
  local line="$1"
  # Read shared checksum chain state from file (survives across subshells).
  # Called inside the flock block of write_log, so no additional locking needed.
  local prev_checksum
  prev_checksum="$(cat "$PREV_CHECKSUM_FILE" 2>/dev/null || true)"
  local hash
  hash="$(printf '%s' "${prev_checksum}${line}" | openssl dgst -sha256 -hex 2>/dev/null | awk '{print $NF}')"
  echo "$hash" > "$PREV_CHECKSUM_FILE"
  printf '%s\n' "$hash" >> "$CHECKSUM_FILE"
}

# Constant-time string comparison to prevent timing side-channels.
# Iterates all characters regardless of mismatch position.
_constant_time_compare() {
  local a="$1" b="$2"
  [ ${#a} -eq ${#b} ] || return 1
  local diff=0 i
  for (( i=0; i<${#a}; i++ )); do
    [ "${a:i:1}" = "${b:i:1}" ] || diff=1
  done
  return $diff
}

# Validate a FIFO event for forgery indicators (Phase 5.2).
# Returns 0 always (events are still logged). Flags issues by writing integrity_event entries.
# The validated (possibly stripped) event is printed to stdout.
_validate_fifo_event() {
  local line="$1"
  local issues=""

  # 1. Required fields: type, source, ts, session_id
  local has_type has_source has_ts has_session_id
  has_type="$(printf '%s' "$line" | grep -o '"type"' | head -1 || true)"
  has_source="$(printf '%s' "$line" | grep -o '"source"' | head -1 || true)"
  has_ts="$(printf '%s' "$line" | grep -o '"ts"' | head -1 || true)"
  has_session_id="$(printf '%s' "$line" | grep -o '"session_id"' | head -1 || true)"

  if [ -z "$has_type" ] || [ -z "$has_source" ] || [ -z "$has_ts" ] || [ -z "$has_session_id" ]; then
    issues="${issues:+$issues,}missing_required_fields"
  fi

  # 2. Timestamp bounds
  if [ -n "$has_ts" ] && [ -n "$SESSION_START_TS" ]; then
    local event_ts
    event_ts="$(printf '%s' "$line" | grep -o '"ts":"[^"]*"' | head -1 | cut -d'"' -f4 || true)"
    if [ -n "$event_ts" ]; then
      local event_epoch now_epoch start_epoch
      event_epoch="$(_ts_to_epoch "$event_ts")"
      now_epoch="$(date -u +%s)"
      start_epoch="$(_ts_to_epoch "$SESSION_START_TS")"

      if [ "$event_epoch" -gt 0 ] 2>/dev/null; then
        # Before session start
        if [ "$event_epoch" -lt "$start_epoch" ] 2>/dev/null; then
          issues="${issues:+$issues,}timestamp_before_session"
        fi
        # More than 2s in the future
        if [ "$((event_epoch - now_epoch))" -gt 2 ] 2>/dev/null; then
          issues="${issues:+$issues,}timestamp_future"
        fi
        # Regression > 30s from previous event
        local prev_fifo_ts
        prev_fifo_ts="$(cat "$PREV_FIFO_TS_FILE" 2>/dev/null || true)"
        if [ -n "$prev_fifo_ts" ]; then
          local prev_epoch
          prev_epoch="$(_ts_to_epoch "$prev_fifo_ts")"
          if [ "$prev_epoch" -gt 0 ] 2>/dev/null && [ "$((prev_epoch - event_epoch))" -gt 30 ] 2>/dev/null; then
            issues="${issues:+$issues,}timestamp_regression"
          fi
        fi
        printf '%s' "$event_ts" > "$PREV_FIFO_TS_FILE"
      fi
    fi
  fi

  # 3. Seq/HMAC injection: FIFO events must not contain these fields
  local has_seq has_hmac
  has_seq="$(printf '%s' "$line" | grep -oE '"seq"[[:space:]]*:' | head -1 || true)"
  has_hmac="$(printf '%s' "$line" | grep -oE '"hmac"[[:space:]]*:' | head -1 || true)"
  if [ -n "$has_seq" ] || [ -n "$has_hmac" ]; then
    issues="${issues:+$issues,}seq_injection_attempt"
    line="$(_strip_fifo_injected_fields "$line")"
  fi

  # 4. Source impersonation: allowlist FIFO sources
  local source
  source="$(printf '%s' "$line" | grep -oE '"source"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed -E 's/^"source"[[:space:]]*:[[:space:]]*"([^"]*)"$/\1/' || true)"
  case "$source" in
    shell-wrapper|pre-commit-hook|network-setup) ;; # expected FIFO sources
    "")
      # Empty source is already caught by missing_required_fields when "source" is absent;
      # flag impersonation if "source" key was present with an empty/non-string value.
      if [ -n "$has_source" ]; then
        issues="${issues:+$issues,}source_impersonation"
      fi
      ;;
    observer)
      # Observer must present a valid token to authenticate its events.
      # The token lives on /state/ which the agent cannot access.
      if [ "${INDEPENDENT_OBSERVER:-}" != "true" ]; then
        issues="${issues:+$issues,}source_impersonation"
      else
        local event_token
        event_token="$(printf '%s' "$line" | grep -oE '"_observer_token"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed -E 's/^"_observer_token"[[:space:]]*:[[:space:]]*"([^"]*)"$/\1/' || true)"
        if ! _constant_time_compare "$event_token" "$OBSERVER_TOKEN"; then
          issues="${issues:+$issues,}observer_token_invalid"
        fi
        # Strip the token field before logging (internal-only)
        line="$(printf '%s' "$line" | sed -E 's/,[[:space:]]*"_observer_token"[[:space:]]*:[[:space:]]*"[^"]*"//g; s/"_observer_token"[[:space:]]*:[[:space:]]*"[^"]*"[[:space:]]*,?[[:space:]]*//g')"
      fi
      ;;
    *)
      issues="${issues:+$issues,}source_impersonation"
      ;;
  esac

  # Emit integrity_event for any issues found
  if [ -n "$issues" ]; then
    local escaped_source
    escaped_source="$(json_escape "${source:-unknown}")"
    local integrity_event="{\"type\":\"integrity_event\",\"source\":\"carranca\",\"ts\":\"$(timestamp)\",\"session_id\":\"$SESSION_ID\",\"reason\":\"$issues\",\"raw_source\":\"$escaped_source\"}"
    write_log "$integrity_event"
  fi

  # Return the (possibly stripped) event
  printf '%s' "$line"
}

# --- Setup ---

# Initialize seq counter and chain state files
echo "0" > "$SEQ_FILE"
echo "0" > "$PREV_HMAC_FILE"
: > "$PREV_CHECKSUM_FILE"
: > "$PREV_FIFO_TS_FILE"

# Create FIFO. If AGENT_GID is set, restrict to 0620 with the agent's group
# for write access. Otherwise fall back to 0666 so sessions don't break.
mkfifo "$FIFO_PATH"
if [ -n "${AGENT_GID:-}" ] && chgrp "$AGENT_GID" "$FIFO_PATH" 2>/dev/null; then
  chmod 0620 "$FIFO_PATH"
else
  chmod 0666 "$FIFO_PATH"
fi

# Create log file and try to make it append-only
touch "$LOG_FILE"
touch "$CHECKSUM_FILE"
if [ -n "${HOST_UID:-}" ] && [ -n "${AGENT_GID:-}" ]; then
  chown "$HOST_UID:$AGENT_GID" "$LOG_FILE" "$CHECKSUM_FILE" 2>/dev/null || true
fi
if chattr +a "$LOG_FILE" 2>/dev/null; then
  APPEND_ONLY=true
else
  APPEND_ONLY=false
fi

# Try to make checksum file append-only (same protection as log file)
if ! chattr +a "$CHECKSUM_FILE" 2>/dev/null; then
  CHECKSUM_APPEND_ONLY=false
else
  CHECKSUM_APPEND_ONLY=true
fi

# Generate HMAC key for this session
generate_hmac_key

# Generate observer token if independent observer is enabled (Phase 5.1).
# The token lives on /state/, which only logger and observer can access.
if [ "${INDEPENDENT_OBSERVER:-}" = "true" ]; then
  OBSERVER_TOKEN="$(openssl rand -hex 16)"
  printf '%s\n' "$OBSERVER_TOKEN" > "$OBSERVER_TOKEN_FILE"
  chmod 0600 "$OBSERVER_TOKEN_FILE"
fi

# Record session start timestamp for FIFO validation (Phase 5.2)
SESSION_START_TS="$(timestamp)"

# Write session start event (escape config-derived fields for JSON safety)
_esc_repo_name="$(json_escape "$REPO_NAME")"
_esc_repo_path="$(json_escape "$REPO_PATH")"
_esc_agent_name="$(json_escape "$AGENT_NAME")"
_esc_adapter="$(json_escape "$AGENT_ADAPTER")"
_esc_engine="$(json_escape "$ENGINE")"
START_EVENT="{\"type\":\"session_event\",\"source\":\"carranca\",\"event\":\"start\",\"ts\":\"$SESSION_START_TS\",\"session_id\":\"$SESSION_ID\",\"repo_id\":\"$REPO_ID\",\"repo_name\":\"$_esc_repo_name\",\"repo_path\":\"$_esc_repo_path\",\"agent\":\"$_esc_agent_name\",\"adapter\":\"$_esc_adapter\",\"engine\":\"$_esc_engine\"}"
write_log "$START_EVENT"

# Log degraded mode for append-only if needed
if [ "$APPEND_ONLY" = false ]; then
  DEG_EVENT="{\"type\":\"session_event\",\"source\":\"carranca\",\"event\":\"degraded\",\"ts\":\"$(timestamp)\",\"session_id\":\"$SESSION_ID\",\"reason\":\"append_only_unavailable\"}"
  write_log "$DEG_EVENT"
fi

# Log degraded mode for checksum file append-only if needed
if [ "$CHECKSUM_APPEND_ONLY" = false ]; then
  DEG_EVENT="{\"type\":\"session_event\",\"source\":\"carranca\",\"event\":\"degraded\",\"ts\":\"$(timestamp)\",\"session_id\":\"$SESSION_ID\",\"reason\":\"checksum_append_only_unavailable\"}"
  write_log "$DEG_EVENT"
fi

# Log filesystem enforcement policy events (4.2)
if [ "${ENFORCE_WATCHED_PATHS:-}" = "true" ]; then
  if [ -n "${ENFORCED_PATHS:-}" ]; then
    _esc_enforced="$(json_escape "$ENFORCED_PATHS")"
    FS_EVENT="{\"type\":\"policy_event\",\"source\":\"carranca\",\"ts\":\"$(timestamp)\",\"session_id\":\"$SESSION_ID\",\"policy\":\"filesystem\",\"action\":\"enforced\",\"detail\":\"read-only: ${_esc_enforced}\"}"
    write_log "$FS_EVENT"
  fi
  if [ -n "${DEGRADED_GLOBS:-}" ]; then
    _esc_degraded="$(json_escape "$DEGRADED_GLOBS")"
    FS_DEG_EVENT="{\"type\":\"policy_event\",\"source\":\"carranca\",\"ts\":\"$(timestamp)\",\"session_id\":\"$SESSION_ID\",\"policy\":\"filesystem\",\"action\":\"degraded\",\"detail\":\"glob patterns not enforced: ${_esc_degraded}\"}"
    write_log "$FS_DEG_EVENT"
  fi
fi

# Log network policy events (4.1)
if [ "$NETWORK_MODE" = "filtered" ] && [ -n "$NETWORK_POLICY_RULES" ]; then
  _esc_netrules="$(json_escape "$NETWORK_POLICY_RULES")"
  NET_EVENT="{\"type\":\"policy_event\",\"source\":\"carranca\",\"ts\":\"$(timestamp)\",\"session_id\":\"$SESSION_ID\",\"policy\":\"network\",\"action\":\"configured\",\"detail\":\"mode:filtered rules:${_esc_netrules}\"}"
  write_log "$NET_EVENT"
fi

# --- File event watcher (background, best-effort) ---

# Shared handler: tag watched paths and write to log
_handle_file_event() {
  local line="$1"
  if [ -n "${WATCHED_PATHS:-}" ]; then
    local local_path
    local_path="$(printf '%s' "$line" | grep -o '"path":"[^"]*"' | head -1 | cut -d'"' -f4)"
    if [ -n "$local_path" ] && path_is_watched "$local_path"; then
      if [[ "$line" == *"}" ]]; then
        line="${line%\}},\"watched\":true}"
      fi
    fi
  fi
  write_log "$line"
}

_start_inotifywait() {
  # Output TSV (ts\tevent\tpath) to avoid injecting raw paths into JSON.
  # Post-process each line: parse fields, json_escape the path, then
  # reconstruct proper JSON.
  inotifywait -m -r -e create,modify,delete,moved_to,moved_from \
    --format $'%e\t%w%f' \
    /workspace 2>/dev/null | while IFS=$'\t' read -r evt_type evt_path; do
      local escaped_path evt_ts
      escaped_path="$(json_escape "$evt_path")"
      evt_ts="$(timestamp)"
      local line="{\"type\":\"file_event\",\"source\":\"inotifywait\",\"ts\":\"$evt_ts\",\"event\":\"$evt_type\",\"path\":\"$escaped_path\",\"session_id\":\"$SESSION_ID\"}"
      _handle_file_event "$line"
    done
}

_start_fswatch() {
  # fswatch outputs one path per line on each event.
  # We convert to the same JSON schema as inotifywait.
  # fswatch flags: -r recursive, --event Created Modified Removed
  fswatch -r --event Created --event Updated --event Removed \
    /workspace 2>/dev/null | while IFS= read -r filepath; do
      local event_type="MODIFY"
      if [ ! -e "$filepath" ]; then
        event_type="DELETE"
      elif [ -e "$filepath" ]; then
        # fswatch doesn't cleanly distinguish create vs modify;
        # new files show as Updated too. We accept MODIFY as default.
        event_type="MODIFY"
      fi
      local ts escaped_path
      ts="$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)"
      escaped_path="$(json_escape "$filepath")"
      local line="{\"type\":\"file_event\",\"source\":\"fswatch\",\"ts\":\"$ts\",\"event\":\"$event_type\",\"path\":\"$escaped_path\",\"session_id\":\"$SESSION_ID\"}"
      _handle_file_event "$line"
    done
}

SECRETMON_PID=""

_start_secret_monitor() {
  [ "${SECRET_MONITORING:-}" = "true" ] || return 0

  local fan_bin="${FANOTIFY_WATCHER_BIN:-/usr/local/bin/fanotify-watcher}"
  if [ ! -x "$fan_bin" ]; then
    DEG_EVENT="{\"type\":\"session_event\",\"source\":\"carranca\",\"event\":\"degraded\",\"ts\":\"$(timestamp)\",\"session_id\":\"$SESSION_ID\",\"reason\":\"fanotify_binary_unavailable\"}"
    write_log "$DEG_EVENT"
    return 0
  fi

  local fan_rc=0
  if "$fan_bin" /workspace 2>/dev/null | while IFS= read -r line; do
    local path pid raw_path
    path="$(printf '%s' "$line" | sed -n -E 's/.*"path":"(([^"\\]|\\.)*)".*/\1/p')"
    pid="$(printf '%s' "$line" | grep -o '"pid":[0-9]*' | head -1 | cut -d: -f2)"
    [ -z "$path" ] && continue
    raw_path="$(printf '%s' "$path" | sed 's/\\"/"/g; s/\\\\/\\/g')"
    if path_is_watched "$raw_path"; then
      local event="{\"type\":\"file_access_event\",\"source\":\"fanotify\",\"ts\":\"$(timestamp)\",\"session_id\":\"$SESSION_ID\",\"path\":\"$path\",\"pid\":${pid:-0},\"watched\":true}"
      write_log "$event"
    fi
  done; then
    fan_rc="${PIPESTATUS[0]}"
  else
    fan_rc="${PIPESTATUS[0]}"
  fi

  # Only report sys_admin_unavailable if fanotify-watcher exited with a non-SIGTERM error
  if [ "$fan_rc" -ne 0 ] && [ "$fan_rc" -ne 143 ]; then
    DEG_EVENT="{\"type\":\"session_event\",\"source\":\"carranca\",\"event\":\"degraded\",\"ts\":\"$(timestamp)\",\"session_id\":\"$SESSION_ID\",\"reason\":\"sys_admin_unavailable\"}"
    write_log "$DEG_EVENT"
  fi
}

_start_secret_monitor &
SECRETMON_PID=$!

WATCHER_PID=""
if command -v inotifywait >/dev/null 2>&1; then
  _start_inotifywait &
  WATCHER_PID=$!
elif command -v fswatch >/dev/null 2>&1; then
  _start_fswatch &
  WATCHER_PID=$!
else
  DEG_EVENT="{\"type\":\"session_event\",\"source\":\"carranca\",\"event\":\"degraded\",\"ts\":\"$(timestamp)\",\"session_id\":\"$SESSION_ID\",\"reason\":\"file_watcher_unavailable\"}"
  write_log "$DEG_EVENT"
fi

# --- Resource consumption sampler (background, best-effort) ---

_find_agent_cgroup() {
  local search_key="$1"
  local base="/hostcgroup"
  local dir

  [ -d "$base" ] || return 1

  # Search top level (cgroup v2 unified: /hostcgroup/<hash>)
  for dir in "$base"/*"$search_key"*; do
    [ -d "$dir" ] && printf '%s' "$dir" && return 0
  done

  # Search one level deeper (e.g., /hostcgroup/system.slice/docker-<id>.scope)
  for dir in "$base"/*/*"$search_key"*; do
    [ -d "$dir" ] && printf '%s' "$dir" && return 0
  done

  # Search two levels deep (e.g., /hostcgroup/system.slice/docker-.../libpod-<id>)
  for dir in "$base"/*/*/*"$search_key"*; do
    [ -d "$dir" ] && printf '%s' "$dir" && return 0
  done

  return 1
}

_read_cgroup_stats() {
  local cgroup_dir="$1"
  local stats=""

  # cpu.stat — usage_usec
  if [ -f "$cgroup_dir/cpu.stat" ]; then
    local cpu_usec
    cpu_usec="$(awk '$1 == "usage_usec" { print $2 }' "$cgroup_dir/cpu.stat" 2>/dev/null)"
    if [ -n "$cpu_usec" ]; then
      stats="$stats,\"cpu_usage_us\":$cpu_usec"
    fi
  fi

  # memory.current
  if [ -f "$cgroup_dir/memory.current" ]; then
    local mem
    mem="$(cat "$cgroup_dir/memory.current" 2>/dev/null)"
    if [ -n "$mem" ]; then
      stats="$stats,\"memory_bytes\":$mem"
    fi
  fi

  # pids.current
  if [ -f "$cgroup_dir/pids.current" ]; then
    local pids
    pids="$(cat "$cgroup_dir/pids.current" 2>/dev/null)"
    if [ -n "$pids" ]; then
      stats="$stats,\"pids\":$pids"
    fi
  fi

  printf '%s' "$stats"
}

_read_oom_kill_count() {
  local cgroup_dir="$1"
  local events_file="$cgroup_dir/memory.events"
  [ -f "$events_file" ] || { printf '0'; return; }
  local count
  count="$(awk '$1 == "oom_kill" { print $2 }' "$events_file" 2>/dev/null)"
  printf '%s' "${count:-0}"
}

_start_resource_sampler() {
  local interval="$1"
  local container_name="$2"
  local cgroup_dir=""

  # Wait up to 15s for the resolved container ID file from run.sh
  local scoped_id_file="/state/${SESSION_ID}.agent-container-id"
  local legacy_id_file="/state/agent-container-id"
  local attempts=0
  while [ "$attempts" -lt 15 ]; do
    local id_file=""
    if [ -f "$scoped_id_file" ]; then
      id_file="$scoped_id_file"
    elif [ -f "$legacy_id_file" ]; then
      id_file="$legacy_id_file"
    fi
    if [ -n "$id_file" ]; then
      local resolved_id
      resolved_id="$(cat "$id_file" 2>/dev/null)"
      if [ -n "$resolved_id" ]; then
        cgroup_dir="$(_find_agent_cgroup "$resolved_id")" && break
      fi
    fi
    # Fallback: try container name directly
    cgroup_dir="$(_find_agent_cgroup "$container_name")" && break
    sleep 1
    attempts=$((attempts + 1))
  done

  if [ -z "$cgroup_dir" ]; then
    DEG_EVENT="{\"type\":\"session_event\",\"source\":\"carranca\",\"event\":\"degraded\",\"ts\":\"$(timestamp)\",\"session_id\":\"$SESSION_ID\",\"reason\":\"cgroup_not_found\"}"
    write_log "$DEG_EVENT"
    return
  fi

  local prev_oom_count
  prev_oom_count="$(_read_oom_kill_count "$cgroup_dir")"

  while true; do
    sleep "$interval"
    local stats
    stats="$(_read_cgroup_stats "$cgroup_dir")"
    if [ -n "$stats" ]; then
      local event="{\"type\":\"resource_event\",\"source\":\"carranca\",\"ts\":\"$(timestamp)\",\"session_id\":\"$SESSION_ID\"$stats}"
      write_log "$event"
    fi

    # Check for OOM kills
    local cur_oom_count
    cur_oom_count="$(_read_oom_kill_count "$cgroup_dir")"
    if [ "$cur_oom_count" -gt "$prev_oom_count" ] 2>/dev/null; then
      local _esc_memlimit
      _esc_memlimit="$(json_escape "${RESOURCE_MEMORY_LIMIT:-unset}")"
      local oom_event="{\"type\":\"policy_event\",\"source\":\"carranca\",\"ts\":\"$(timestamp)\",\"session_id\":\"$SESSION_ID\",\"policy\":\"resource_limits\",\"action\":\"oom_kill\",\"detail\":\"OOM kill detected (limit: ${_esc_memlimit})\"}"
      write_log "$oom_event"
      prev_oom_count="$cur_oom_count"
    fi
  done
}

SAMPLER_PID=""
if [ -n "$AGENT_CONTAINER_NAME" ] && [ "${RESOURCE_INTERVAL:-0}" != "0" ] && [ -n "${RESOURCE_INTERVAL:-}" ]; then
  _start_resource_sampler "$RESOURCE_INTERVAL" "$AGENT_CONTAINER_NAME" &
  SAMPLER_PID=$!
fi

# --- Execve tracer (background, best-effort) ---

# Source shared strace parser (used by both logger and observer)
STRACE_EVENT_SOURCE="strace"
STRACE_WRITE_FIFO=""
# shellcheck source=lib/strace-parser.sh
source "$SCRIPT_DIR/lib/strace-parser.sh"

# Legacy wrapper for backward compatibility
_strace_to_event() {
  strace_line_to_event "$1"
}

TRACER_PID=""

# Check whether pid is equal to or descends from ancestor via /proc/<pid>/status PPid.
_is_descendant_of() {
  local pid="$1" ancestor="$2"
  local cur="$pid" depth=0
  while [ -n "$cur" ] && [ "$cur" -gt 0 ] 2>/dev/null && [ "$depth" -lt 32 ]; do
    [ "$cur" = "$ancestor" ] && return 0
    [ "$cur" -le 1 ] && break
    cur="$(awk '/^PPid:/{print $2}' "/proc/$cur/status" 2>/dev/null || true)"
    depth=$((depth + 1))
  done
  return 1
}

_start_execve_tracer() {
  # Check if tracing is enabled
  if [ "${EXECVE_TRACING:-}" != "true" ]; then
    return
  fi

  # Check if strace is available
  if ! command -v strace >/dev/null 2>&1; then
    local deg_event="{\"type\":\"session_event\",\"source\":\"carranca\",\"event\":\"degraded\",\"ts\":\"$(timestamp)\",\"session_id\":\"$SESSION_ID\",\"reason\":\"strace_unavailable\"}"
    write_log "$deg_event"
    return
  fi

  # Wait up to 10 seconds for a non-self process to appear
  local my_pid=$$
  local agent_pid=""
  local wait_count=0
  while [ "$wait_count" -lt 20 ]; do
    for pid_dir in /proc/[0-9]*; do
      local p="${pid_dir##*/}"
      [ "$p" = "$my_pid" ] && continue
      # Skip our entire descendant tree (watcher, sampler, subshells, awk, etc.)
      _is_descendant_of "$p" "$my_pid" && continue
      # Skip kernel threads (pid 1 is fine — it could be the agent's init)
      [ "$p" = "1" ] && { agent_pid="$p"; break; }
      agent_pid="$p"
      break
    done
    [ -n "$agent_pid" ] && break
    sleep 0.5
    wait_count=$((wait_count + 1))
  done

  if [ -z "$agent_pid" ]; then
    local deg_event="{\"type\":\"session_event\",\"source\":\"carranca\",\"event\":\"degraded\",\"ts\":\"$(timestamp)\",\"session_id\":\"$SESSION_ID\",\"reason\":\"agent_pid_not_found\"}"
    write_log "$deg_event"
    return
  fi

  local strace_fifo
  strace_fifo="$(mktemp -u "$CARRANCA_TMPDIR"/carranca-strace.XXXXXX)"
  mkfifo "$strace_fifo"
  strace -f -s 256 -e trace=execve,execveat -e signal=none -qq -p "$agent_pid" >"$strace_fifo" 2>&1 &
  local strace_pid=$!
  printf '%s\n' "$strace_pid" > "$TRACER_PID_FILE"
  while IFS= read -r line; do
    _strace_to_event "$line"
  done < "$strace_fifo"
  rm -f "$strace_fifo"
}

# Skip internal tracers when independent observer is active (Phase 5.1)
if [ "${INDEPENDENT_OBSERVER:-}" != "true" ]; then
  _start_execve_tracer &
fi

# --- Network connection monitor (background, best-effort) ---

_hex_to_ip() {
  local hex="$1"
  local len=${#hex}
  if [ "$len" -eq 8 ]; then
    # IPv4 — bytes are little-endian on x86
    printf '%d.%d.%d.%d' \
      "0x${hex:6:2}" "0x${hex:4:2}" "0x${hex:2:2}" "0x${hex:0:2}"
  elif [ "$len" -eq 32 ]; then
    # IPv6 — four 32-bit words, each in little-endian byte order
    local result=""
    local i
    for i in 0 8 16 24; do
      local word="${hex:$i:8}"
      local hi lo
      hi="$(printf '%02x%02x' "0x${word:6:2}" "0x${word:4:2}")"
      lo="$(printf '%02x%02x' "0x${word:2:2}" "0x${word:0:2}")"
      if [ -n "$result" ]; then
        result="$result:"
      fi
      result="$result$hi:$lo"
    done
    printf '%s' "$result"
  else
    printf '%s' "$hex"
  fi
}

_hex_to_port() {
  printf '%d' "0x$1"
}

_parse_proc_net_tcp() {
  local filepath="$1"
  [ -r "$filepath" ] || return 0
  while IFS= read -r line; do
    # Skip header
    case "$line" in
      *sl*local_address*) continue ;;
    esac
    # Trim leading whitespace and parse fields
    local trimmed
    trimmed="$(echo "$line" | sed 's/^[[:space:]]*//')"
    local local_addr rem_addr state
    local_addr="$(echo "$trimmed" | awk '{print $2}')"
    rem_addr="$(echo "$trimmed" | awk '{print $3}')"
    state="$(echo "$trimmed" | awk '{print $4}')"
    # Only ESTABLISHED (01) or SYN_SENT (02)
    case "$state" in
      01) ;;
      02) ;;
      *) continue ;;
    esac
    local rem_ip_hex rem_port_hex
    rem_ip_hex="${rem_addr%%:*}"
    rem_port_hex="${rem_addr##*:}"
    # Skip loopback (hex form)
    case "$rem_ip_hex" in
      0100007F) continue ;;
      00000000000000000000000001000000) continue ;;
      00000000000000000000000000000000) continue ;;
    esac
    local dest_ip dest_port state_name
    dest_ip="$(_hex_to_ip "$rem_ip_hex")"
    dest_port="$(_hex_to_port "$rem_port_hex")"
    # Filter loopback in decoded form
    case "$dest_ip" in
      127.0.0.1) continue ;;
      ::1) continue ;;
      0000:0000:0000:0000:0000:0000:0000:0001) continue ;;
    esac
    if [ "$state" = "01" ]; then
      state_name="ESTABLISHED"
    else
      state_name="SYN_SENT"
    fi
    printf '%s %s %s\n' "$dest_ip" "$dest_port" "$state_name"
  done < "$filepath"
}

_start_network_monitor() {
  [ "${NETWORK_LOGGING:-}" = "true" ] || return 0

  local interval="${NETWORK_INTERVAL:-5}"
  local prev_file
  prev_file="$(mktemp "$CARRANCA_TMPDIR"/carranca-netmon-prev.XXXXXX)"
  touch "$prev_file"

  # Check if /proc/net/tcp is readable
  if [ ! -r /proc/net/tcp ]; then
    local deg_event="{\"type\":\"session_event\",\"source\":\"carranca\",\"event\":\"degraded\",\"ts\":\"$(timestamp)\",\"session_id\":\"$SESSION_ID\",\"reason\":\"network_logging_unavailable\"}"
    write_log "$deg_event"
    rm -f "$prev_file"
    return
  fi

  while true; do
    local current_file
    current_file="$(mktemp "$CARRANCA_TMPDIR"/carranca-netmon-cur.XXXXXX)"
    _parse_proc_net_tcp /proc/net/tcp > "$current_file" 2>/dev/null
    if [ -r /proc/net/tcp6 ]; then
      _parse_proc_net_tcp /proc/net/tcp6 >> "$current_file" 2>/dev/null
    fi
    # Sort for stable comparison
    sort -u "$current_file" -o "$current_file"
    sort -u "$prev_file" -o "$prev_file"
    # Find new connections
    local new_conns
    new_conns="$(comm -23 "$current_file" "$prev_file")"
    if [ -n "$new_conns" ]; then
      while IFS=' ' read -r ip port state; do
        local event="{\"type\":\"network_event\",\"source\":\"carranca\",\"ts\":\"$(timestamp)\",\"session_id\":\"$SESSION_ID\",\"dest_ip\":\"$ip\",\"dest_port\":$port,\"protocol\":\"tcp\",\"state\":\"$state\"}"
        write_log "$event"
      done <<< "$new_conns"
    fi
    cp "$current_file" "$prev_file"
    rm -f "$current_file"
    sleep "$interval"
  done
}

NETMON_PID=""
if [ "${NETWORK_LOGGING:-}" = "true" ] && [ "${INDEPENDENT_OBSERVER:-}" != "true" ]; then
  _start_network_monitor &
  NETMON_PID=$!
fi

# --- Session timer (4.5 time-boxed sessions) ---

TIMER_PID=""

_start_session_timer() {
  local duration="${MAX_DURATION:-0}"
  [ "$duration" -gt 0 ] 2>/dev/null || return 0

  sleep "$duration"
  TIMEOUT_EVENT="{\"type\":\"policy_event\",\"source\":\"carranca\",\"ts\":\"$(timestamp)\",\"session_id\":\"$SESSION_ID\",\"policy\":\"max_duration\",\"action\":\"timeout\",\"detail\":\"session killed after ${duration}s\"}"
  write_log "$TIMEOUT_EVENT"
  # Remove the FIFO to trigger the agent's fail-closed watchdog.
  # The shell-wrapper polls FIFO health every 1s and calls fail_closed()
  # when it disappears, which kills the agent process. That causes the
  # agent container to exit, which unblocks run.sh and triggers its
  # cleanup trap (carranca_session_stop).
  rm -f "$FIFO_PATH"
}

if [ "${MAX_DURATION:-0}" != "0" ] && [ -n "${MAX_DURATION:-}" ]; then
  _start_session_timer &
  TIMER_PID=$!
fi

# --- Cross-reference events (Phase 5.1) ---
# Heuristic comparison of shell_command vs execve_event counts and timing.
# This is a best-effort anomaly signal, not a proof of forgery. A single
# background exec can only satisfy one shell_command (greedy 1:1 matching),
# and timestamp resolution is ±3s, so both false positives and false negatives
# are possible. Integrity events from cross-referencing should be treated as
# indicators for human review, not as definitive evidence.

_cross_reference_events() {
  [ "${INDEPENDENT_OBSERVER:-}" = "true" ] || return 0
  [ -f "$LOG_FILE" ] || return 0

  local kind val
  while IFS=$'\t' read -r kind val; do
    [ -z "$kind" ] && continue
    case "$kind" in
      CMD)
        write_log "{\"type\":\"integrity_event\",\"source\":\"carranca\",\"ts\":\"$(timestamp)\",\"session_id\":\"$SESSION_ID\",\"reason\":\"shell_command_without_execve\",\"detail\":\"command at epoch $val has no matching execve (best-effort heuristic)\"}"
        ;;
      CMD_SUPPRESSED)
        write_log "{\"type\":\"integrity_event\",\"source\":\"carranca\",\"ts\":\"$(timestamp)\",\"session_id\":\"$SESSION_ID\",\"reason\":\"shell_command_without_execve\",\"detail\":\"$val additional commands without matching execve suppressed\"}"
        ;;
      EXEC)
        write_log "{\"type\":\"integrity_event\",\"source\":\"carranca\",\"ts\":\"$(timestamp)\",\"session_id\":\"$SESSION_ID\",\"reason\":\"unmatched_execve_activity\",\"detail\":\"execve at epoch $val occurred outside all shell_command windows\"}"
        ;;
      EXEC_SUPPRESSED)
        write_log "{\"type\":\"integrity_event\",\"source\":\"carranca\",\"ts\":\"$(timestamp)\",\"session_id\":\"$SESSION_ID\",\"reason\":\"unmatched_execve_activity\",\"detail\":\"$val additional unmatched execve events suppressed\"}"
        ;;
    esac
  done < <(awk '
    function extract_str(line, key,   pat, idx, rest, out, c, i) {
      pat = "\"" key "\":\""
      idx = index(line, pat)
      if (idx == 0) return ""
      rest = substr(line, idx + length(pat))
      out = ""
      for (i = 1; i <= length(rest); i++) {
        c = substr(rest, i, 1)
        if (c == "\\") {
          out = out c substr(rest, i + 1, 1)
          i++
        } else if (c == "\"") {
          return out
        } else {
          out = out c
        }
      }
      return ""
    }

    function ts_to_epoch(ts,   a, dt, tm, y, m, d, era, yoe, doy, doe, days) {
      sub(/Z$/, "", ts)
      sub(/\.[0-9]+$/, "", ts)
      if (split(ts, a, "T") != 2) return -1
      if (split(a[1], dt, "-") != 3) return -1
      if (split(a[2], tm, ":") != 3) return -1
      y = dt[1] + 0; m = dt[2] + 0; d = dt[3] + 0
      y -= (m <= 2) ? 1 : 0
      era = int((y >= 0 ? y : y - 399) / 400)
      yoe = y - era * 400
      doy = int((153 * (m + (m > 2 ? -3 : 9)) + 2) / 5) + d - 1
      doe = yoe * 365 + int(yoe / 4) - int(yoe / 100) + doy
      days = era * 146097 + doe - 719468
      return days * 86400 + (tm[1] + 0) * 3600 + (tm[2] + 0) * 60 + (tm[3] + 0)
    }

    function qsort_nums(arr, left, right,   i, j, pivot, tmp) {
      if (left >= right) return
      pivot = arr[int((left + right) / 2)]
      i = left; j = right
      while (i <= j) {
        while (arr[i] < pivot) i++
        while (arr[j] > pivot) j--
        if (i <= j) {
          tmp = arr[i]; arr[i] = arr[j]; arr[j] = tmp
          i++; j--
        }
      }
      if (left < j) qsort_nums(arr, left, j)
      if (i < right) qsort_nums(arr, i, right)
    }

    function qsort_wins(ws, we, left, right,   i, j, ps, pe, ts, te) {
      if (left >= right) return
      ps = ws[int((left + right) / 2)]
      pe = we[int((left + right) / 2)]
      i = left; j = right
      while (i <= j) {
        while (ws[i] < ps || (ws[i] == ps && we[i] < pe)) i++
        while (ws[j] > ps || (ws[j] == ps && we[j] > pe)) j--
        if (i <= j) {
          ts = ws[i]; ws[i] = ws[j]; ws[j] = ts
          te = we[i]; we[i] = we[j]; we[j] = te
          i++; j--
        }
      }
      if (left < j) qsort_wins(ws, we, left, j)
      if (i < right) qsort_wins(ws, we, i, right)
    }

    function lower_bound(arr, n, target,   lo, hi, mid) {
      lo = 1; hi = n + 1
      while (lo < hi) {
        mid = int((lo + hi) / 2)
        if (arr[mid] < target) lo = mid + 1
        else hi = mid
      }
      return lo
    }

    index($0, "\"type\":\"shell_command\"") > 0 {
      ts = extract_str($0, "ts")
      end_e = ts_to_epoch(ts)
      if (end_e < 0) next
      start_ts = extract_str($0, "start_ts")
      start_e = (start_ts != "" ? ts_to_epoch(start_ts) : end_e)
      if (start_e < 0 || start_e > end_e) start_e = end_e
      n_cmd++
      cmd_s[n_cmd] = start_e - 3
      cmd_e[n_cmd] = end_e + 3
      cmd_ts[n_cmd] = end_e
      w_s[n_cmd] = cmd_s[n_cmd]
      w_e[n_cmd] = cmd_e[n_cmd]
      next
    }

    index($0, "\"type\":\"execve_event\"") > 0 {
      ts = extract_str($0, "ts")
      et = ts_to_epoch(ts)
      if (et < 0) next
      n_exec++
      all_exec[n_exec] = et
      bin = extract_str($0, "binary")
      np = split(bin, bp, "/")
      bname = (np > 0 ? bp[np] : bin)
      if (bname != "sleep" && bname != "date" && bname != "printf" && bname != "sed") {
        n_ext++
        ext_exec[n_ext] = et
      }
      next
    }

    END {
      if (n_exec > 1) qsort_nums(all_exec, 1, n_exec)

      miss_cmd = 0
      for (i = 1; i <= n_cmd; i++) {
        idx = lower_bound(all_exec, n_exec, cmd_s[i])
        if (idx > n_exec || all_exec[idx] > cmd_e[i]) {
          miss_cmd++
          if (miss_cmd <= 5) {
            printf "CMD\t%d\n", cmd_ts[i]
          }
        }
      }
      if (miss_cmd > 5) {
        printf "CMD_SUPPRESSED\t%d\n", miss_cmd - 5
      }

      n_m = 0
      if (n_cmd > 0) {
        if (n_cmd > 1) qsort_wins(w_s, w_e, 1, n_cmd)
        n_m = 1
        m_s[1] = w_s[1]
        m_e[1] = w_e[1]
        for (i = 2; i <= n_cmd; i++) {
          if (w_s[i] <= m_e[n_m]) {
            if (w_e[i] > m_e[n_m]) m_e[n_m] = w_e[i]
          } else {
            n_m++
            m_s[n_m] = w_s[i]
            m_e[n_m] = w_e[i]
          }
        }
      }

      if (n_ext > 1) qsort_nums(ext_exec, 1, n_ext)
      miss_exec = 0
      k = 1
      for (j = 1; j <= n_ext; j++) {
        t = ext_exec[j]
        while (k <= n_m && m_e[k] < t) k++
        if (k <= n_m && m_s[k] <= t) continue
        miss_exec++
        if (miss_exec <= 5) {
          printf "EXEC\t%d\n", t
        }
      }
      if (miss_exec > 5) {
        printf "EXEC_SUPPRESSED\t%d\n", miss_exec - 5
      }
    }
  ' "$LOG_FILE" 2>/dev/null)
}

# --- SIGTERM handler ---

_cleanup() {
  # Cross-reference events before writing logger_stop (Phase 5.1)
  _cross_reference_events

  STOP_EVENT="{\"type\":\"session_event\",\"source\":\"carranca\",\"event\":\"logger_stop\",\"ts\":\"$(timestamp)\",\"session_id\":\"$SESSION_ID\"}"
  write_log "$STOP_EVENT"
  [ -n "$TIMER_PID" ] && kill "$TIMER_PID" 2>/dev/null
  [ -n "$NETMON_PID" ] && kill "$NETMON_PID" 2>/dev/null
  [ -n "$TRACER_PID" ] && kill "$TRACER_PID" 2>/dev/null
  if [ -f "$TRACER_PID_FILE" ]; then
    local tracer_pid
    tracer_pid="$(cat "$TRACER_PID_FILE" 2>/dev/null || true)"
    [ -n "$tracer_pid" ] && kill "$tracer_pid" 2>/dev/null || true
  fi
  [ -n "$WATCHER_PID" ] && kill "$WATCHER_PID" 2>/dev/null
  [ -n "$SAMPLER_PID" ] && kill "$SAMPLER_PID" 2>/dev/null
  [ -n "$SECRETMON_PID" ] && kill "$SECRETMON_PID" 2>/dev/null
  rm -f "$FIFO_PATH" "$SEQ_LOCK" "$SEQ_FILE" "$PREV_FIFO_TS_FILE" "$TRACER_PID_FILE"
  exit 0
}
trap _cleanup SIGTERM SIGINT

# --- Main loop: read FIFO ---

# Open FIFO for reading. We use a persistent fd so the FIFO stays open
# even between individual writes from the agent.
exec 3<>"$FIFO_PATH"

while true; do
  IFS= read -t 2 -r line <&3
  rc=$?
  if [ "$rc" -ne 0 ]; then
    # read -t returns >128 on timeout, 1 on EOF/error
    if [ "$rc" -le 128 ]; then
      # EOF or error — FIFO closed, agent exited
      break
    fi
    # Timeout — loop back to allow SIGTERM trap to fire
    continue
  fi

  # Skip empty lines
  [ -z "$line" ] && continue

  # Basic JSON validation: must start with { and end with }
  if [[ "$line" == "{"*"}" ]]; then
    # Validate FIFO event for forgery indicators (Phase 5.2)
    line="$(_validate_fifo_event "$line")"
    write_log "$line"
  else
    # Malformed event — log it as invalid
    ESCAPED_RAW="$(printf '%s' "$line" | head -c 200 | sed 's/\\/\\\\/g; s/"/\\"/g')"
    INVALID="{\"type\":\"invalid_event\",\"source\":\"fifo\",\"ts\":\"$(timestamp)\",\"session_id\":\"$SESSION_ID\",\"raw\":\"$ESCAPED_RAW\"}"
    write_log "$INVALID"
  fi
done

# FIFO closed — agent exited
_cleanup
