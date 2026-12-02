#!/usr/bin/env bash
# carranca/cli/lib/log.sh — Session log discovery and pretty-print helpers

carranca_session_log_dir() {
  local repo_id="$1"
  local state_base="${2:-${CARRANCA_STATE:-$HOME/.local/state/carranca}}"
  printf '%s' "$state_base/sessions/$repo_id"
}

carranca_session_latest_log() {
  local repo_id="$1"
  local state_base="${2:-${CARRANCA_STATE:-$HOME/.local/state/carranca}}"
  local log_dir

  log_dir="$(carranca_session_log_dir "$repo_id" "$state_base")"
  find "$log_dir" -maxdepth 1 -type f -name '*.jsonl' -printf '%T@ %p\n' 2>/dev/null | \
    sort -nr | head -1 | cut -d' ' -f2-
}

carranca_session_log_for_id() {
  local repo_id="$1"
  local session_id="$2"
  local state_base="${3:-${CARRANCA_STATE:-$HOME/.local/state/carranca}}"
  printf '%s' "$(carranca_session_log_dir "$repo_id" "$state_base")/$session_id.jsonl"
}

carranca_session_recent_logs() {
  local repo_id="$1"
  local limit="${2:-5}"
  local state_base="${3:-${CARRANCA_STATE:-$HOME/.local/state/carranca}}"
  local log_dir

  log_dir="$(carranca_session_log_dir "$repo_id" "$state_base")"
  find "$log_dir" -maxdepth 1 -type f -name '*.jsonl' -printf '%T@ %p\n' 2>/dev/null | \
    sort -nr | head -n "$limit" | cut -d' ' -f2-
}

carranca_session_active_ids() {
  local repo_id="$1"
  local state_base="${2:-${CARRANCA_STATE:-$HOME/.local/state/carranca}}"
  local log_file
  local session_id

  while IFS= read -r log_file; do
    [ -n "$log_file" ] || continue
    session_id="$(basename "$log_file" .jsonl)"
    if carranca_session_is_active "$session_id"; then
      printf '%s\n' "$session_id"
    fi
  done < <(carranca_session_recent_logs "$repo_id" 999999 "$state_base")
}

carranca_session_display_ts() {
  local log_file="$1"
  local ts

  ts="$(awk 'match($0, /"ts":"[^"]+"/) { print substr($0, RSTART + 6, RLENGTH - 7); exit }' "$log_file" 2>/dev/null)"
  if [ -n "$ts" ]; then
    printf '%s' "$ts"
  else
    date -u -r "$log_file" +%Y-%m-%dT%H:%M:%S.%3NZ 2>/dev/null || printf '%s' "unknown"
  fi
}

carranca_json_get_string() {
  local line="$1"
  local key="$2"

  printf '%s\n' "$line" | awk -v key="$key" '
    function extract(line, key,    pattern, pos, rest, i, c, out, esc) {
      pattern = "\"" key "\":\""
      pos = index(line, pattern)
      if (!pos) return ""
      rest = substr(line, pos + length(pattern))
      out = ""
      esc = 0
      for (i = 1; i <= length(rest); i++) {
        c = substr(rest, i, 1)
        if (esc) {
          out = out c
          esc = 0
          continue
        }
        if (c == "\\") {
          esc = 1
          out = out c
          continue
        }
        if (c == "\"") break
        out = out c
      }
      return out
    }
    { print extract($0, key) }
  '
}

carranca_json_get_number() {
  local line="$1"
  local key="$2"
  printf '%s\n' "$line" | grep -o "\"$key\":[0-9]*" | head -1 | cut -d: -f2
}

carranca_session_collect_stats() {
  local log_file="$1"
  local line type event exit_code ts path

  CARRANCA_LOG_SESSION_ID="$(basename "$log_file" .jsonl)"
  CARRANCA_LOG_TOTAL_CMDS=0
  CARRANCA_LOG_FAILED_CMDS=0
  CARRANCA_LOG_FILES_CREATED=0
  CARRANCA_LOG_FILES_MODIFIED=0
  CARRANCA_LOG_FILES_DELETED=0
  CARRANCA_LOG_FILE_EVENTS_TOTAL=0
  CARRANCA_LOG_WATCHED_EVENTS=0
  CARRANCA_LOG_UNIQUE_PATHS=0
  CARRANCA_LOG_RESOURCE_SAMPLES=0
  CARRANCA_LOG_EXECVE_EVENTS=0
  CARRANCA_LOG_NETWORK_EVENTS=0
  CARRANCA_LOG_ACCESS_EVENTS=0
  CARRANCA_LOG_POLICY_EVENTS=0
  CARRANCA_LOG_INTEGRITY_EVENTS=0
  CARRANCA_LOG_INVALID_EVENTS=0
  CARRANCA_LOG_FIRST_TS=""
  CARRANCA_LOG_LAST_TS=""
  CARRANCA_LOG_AGENT_NAME=""
  CARRANCA_LOG_ADAPTER=""
  CARRANCA_LOG_ENGINE=""
  CARRANCA_LOG_COMMAND_LINES=()
  declare -gA CARRANCA_LOG_PATH_COUNTS=()
  declare -gA CARRANCA_LOG_PATH_CREATE_COUNTS=()
  declare -gA CARRANCA_LOG_PATH_MODIFY_COUNTS=()
  declare -gA CARRANCA_LOG_PATH_DELETE_COUNTS=()
  # Extended stats for diff (6.3)
  declare -gA CARRANCA_LOG_UNIQUE_CMDS=()
  declare -gA CARRANCA_LOG_UNIQUE_BINARIES=()
  declare -gA CARRANCA_LOG_UNIQUE_NET_DESTS=()
  declare -gA CARRANCA_LOG_POLICY_TYPES=()
  CARRANCA_LOG_PEAK_CPU_US=0
  CARRANCA_LOG_PEAK_MEMORY_BYTES=0
  CARRANCA_LOG_PEAK_PIDS=0

  while IFS= read -r line; do
    type="$(carranca_json_get_string "$line" "type")"
    case "$type" in
      shell_command)
        CARRANCA_LOG_TOTAL_CMDS=$((CARRANCA_LOG_TOTAL_CMDS + 1))
        exit_code="$(carranca_json_get_number "$line" "exit_code")"
        [ -z "$exit_code" ] && exit_code=0
        [ "$exit_code" != "0" ] && CARRANCA_LOG_FAILED_CMDS=$((CARRANCA_LOG_FAILED_CMDS + 1))
        CARRANCA_LOG_COMMAND_LINES+=("$line")
        local cmd
        cmd="$(carranca_json_get_string "$line" "command" || true)"
        [ -n "$cmd" ] && CARRANCA_LOG_UNIQUE_CMDS["$cmd"]=1
        ;;
      file_event)
        CARRANCA_LOG_FILE_EVENTS_TOTAL=$((CARRANCA_LOG_FILE_EVENTS_TOTAL + 1))
        # Count watched-path events
        if [[ "$line" == *'"watched":true'* ]]; then
          CARRANCA_LOG_WATCHED_EVENTS=$((CARRANCA_LOG_WATCHED_EVENTS + 1))
        fi
        event="$(carranca_json_get_string "$line" "event")"
        path="$(carranca_json_get_string "$line" "path")"
        if [ -n "$path" ] && [ -z "${CARRANCA_LOG_PATH_COUNTS[$path]+x}" ]; then
          CARRANCA_LOG_UNIQUE_PATHS=$((CARRANCA_LOG_UNIQUE_PATHS + 1))
          CARRANCA_LOG_PATH_COUNTS["$path"]=0
          CARRANCA_LOG_PATH_CREATE_COUNTS["$path"]=0
          CARRANCA_LOG_PATH_MODIFY_COUNTS["$path"]=0
          CARRANCA_LOG_PATH_DELETE_COUNTS["$path"]=0
        fi
        if [ -n "$path" ]; then
          CARRANCA_LOG_PATH_COUNTS["$path"]=$((CARRANCA_LOG_PATH_COUNTS["$path"] + 1))
        fi
        case "$event" in
          CREATE|CREATE,*|MOVED_TO|MOVED_TO,*)
            CARRANCA_LOG_FILES_CREATED=$((CARRANCA_LOG_FILES_CREATED + 1))
            [ -n "$path" ] && CARRANCA_LOG_PATH_CREATE_COUNTS["$path"]=$((CARRANCA_LOG_PATH_CREATE_COUNTS["$path"] + 1))
            ;;
          MODIFY|MODIFY,*)
            CARRANCA_LOG_FILES_MODIFIED=$((CARRANCA_LOG_FILES_MODIFIED + 1))
            [ -n "$path" ] && CARRANCA_LOG_PATH_MODIFY_COUNTS["$path"]=$((CARRANCA_LOG_PATH_MODIFY_COUNTS["$path"] + 1))
            ;;
          DELETE|DELETE,*|MOVED_FROM|MOVED_FROM,*)
            CARRANCA_LOG_FILES_DELETED=$((CARRANCA_LOG_FILES_DELETED + 1))
            [ -n "$path" ] && CARRANCA_LOG_PATH_DELETE_COUNTS["$path"]=$((CARRANCA_LOG_PATH_DELETE_COUNTS["$path"] + 1))
            ;;
        esac
        ;;
      resource_event)
        CARRANCA_LOG_RESOURCE_SAMPLES=$((CARRANCA_LOG_RESOURCE_SAMPLES + 1))
        local cpu_us mem_bytes pids_val
        cpu_us="$(carranca_json_get_number "$line" "cpu_usage_us" || true)"
        mem_bytes="$(carranca_json_get_number "$line" "memory_bytes" || true)"
        pids_val="$(carranca_json_get_number "$line" "pids" || true)"
        [ -n "$cpu_us" ] && [ "$cpu_us" -gt "$CARRANCA_LOG_PEAK_CPU_US" ] 2>/dev/null && CARRANCA_LOG_PEAK_CPU_US="$cpu_us"
        [ -n "$mem_bytes" ] && [ "$mem_bytes" -gt "$CARRANCA_LOG_PEAK_MEMORY_BYTES" ] 2>/dev/null && CARRANCA_LOG_PEAK_MEMORY_BYTES="$mem_bytes"
        [ -n "$pids_val" ] && [ "$pids_val" -gt "$CARRANCA_LOG_PEAK_PIDS" ] 2>/dev/null && CARRANCA_LOG_PEAK_PIDS="$pids_val"
        ;;
      execve_event)
        CARRANCA_LOG_EXECVE_EVENTS=$((CARRANCA_LOG_EXECVE_EVENTS + 1))
        local binary
        binary="$(carranca_json_get_string "$line" "binary" || true)"
        [ -n "$binary" ] && CARRANCA_LOG_UNIQUE_BINARIES["$binary"]=1
        ;;
      network_event)
        CARRANCA_LOG_NETWORK_EVENTS=$((CARRANCA_LOG_NETWORK_EVENTS + 1))
        local dest_ip dest_port
        dest_ip="$(carranca_json_get_string "$line" "dest_ip" || true)"
        dest_port="$(carranca_json_get_number "$line" "dest_port" || true)"
        [ -n "$dest_ip" ] && CARRANCA_LOG_UNIQUE_NET_DESTS["${dest_ip}:${dest_port:-0}"]=1
        ;;
      file_access_event) CARRANCA_LOG_ACCESS_EVENTS=$((CARRANCA_LOG_ACCESS_EVENTS + 1)) ;;
      policy_event)
        CARRANCA_LOG_POLICY_EVENTS=$((CARRANCA_LOG_POLICY_EVENTS + 1))
        local policy
        policy="$(carranca_json_get_string "$line" "policy" || true)"
        [ -n "$policy" ] && CARRANCA_LOG_POLICY_TYPES["$policy"]=1
        ;;
      integrity_event) CARRANCA_LOG_INTEGRITY_EVENTS=$((CARRANCA_LOG_INTEGRITY_EVENTS + 1)) ;;
      invalid_event) CARRANCA_LOG_INVALID_EVENTS=$((CARRANCA_LOG_INVALID_EVENTS + 1)) ;;
      session_event)
        ts="$(carranca_json_get_string "$line" "ts")"
        [ -z "$CARRANCA_LOG_FIRST_TS" ] && CARRANCA_LOG_FIRST_TS="$ts"
        CARRANCA_LOG_LAST_TS="$ts"
        event="$(carranca_json_get_string "$line" "event")"
        if [ "$event" = "start" ]; then
          CARRANCA_LOG_AGENT_NAME="$(carranca_json_get_string "$line" "agent")"
          CARRANCA_LOG_ADAPTER="$(carranca_json_get_string "$line" "adapter")"
          CARRANCA_LOG_ENGINE="$(carranca_json_get_string "$line" "engine")"
        fi
        ;;
    esac
  done < "$log_file"

  CARRANCA_LOG_SUCCEEDED_CMDS=$((CARRANCA_LOG_TOTAL_CMDS - CARRANCA_LOG_FAILED_CMDS))
  CARRANCA_LOG_FILES_TOTAL=$((CARRANCA_LOG_FILES_CREATED + CARRANCA_LOG_FILES_MODIFIED + CARRANCA_LOG_FILES_DELETED))
}

carranca_session_print_summary() {
  local log_file="$1"

  # Multi-agent sessions: show orchestrator summary
  if carranca_session_is_orchestrated "$log_file"; then
    carranca_session_print_orchestrator_summary "$log_file"
    return
  fi

  carranca_session_collect_stats "$log_file"

  if [ -n "$CARRANCA_LOG_AGENT_NAME" ]; then
    echo "  Agent: $CARRANCA_LOG_AGENT_NAME (adapter: $CARRANCA_LOG_ADAPTER, engine: $CARRANCA_LOG_ENGINE)"
  fi
  echo "  Duration: $CARRANCA_LOG_FIRST_TS → $CARRANCA_LOG_LAST_TS"
  echo "  Unique paths touched: $CARRANCA_LOG_UNIQUE_PATHS"
  echo "  File events: $CARRANCA_LOG_FILE_EVENTS_TOTAL ($CARRANCA_LOG_FILES_CREATED create, $CARRANCA_LOG_FILES_MODIFIED modify, $CARRANCA_LOG_FILES_DELETED delete)"
  if [ "$CARRANCA_LOG_WATCHED_EVENTS" -gt 0 ]; then
    echo "  Watched path events: $CARRANCA_LOG_WATCHED_EVENTS"
  fi
  echo "  Commands run: $CARRANCA_LOG_TOTAL_CMDS ($CARRANCA_LOG_SUCCEEDED_CMDS succeeded, $CARRANCA_LOG_FAILED_CMDS failed)"
  if [ "$CARRANCA_LOG_RESOURCE_SAMPLES" -gt 0 ]; then
    echo "  Resource samples: $CARRANCA_LOG_RESOURCE_SAMPLES"
  fi
  if [ "$CARRANCA_LOG_EXECVE_EVENTS" -gt 0 ]; then
    echo "  Execve events: $CARRANCA_LOG_EXECVE_EVENTS"
  fi
  if [ "$CARRANCA_LOG_NETWORK_EVENTS" -gt 0 ]; then
    echo "  Network events: $CARRANCA_LOG_NETWORK_EVENTS"
  fi
  if [ "$CARRANCA_LOG_ACCESS_EVENTS" -gt 0 ]; then
    echo "  Access events: $CARRANCA_LOG_ACCESS_EVENTS"
  fi
  if [ "$CARRANCA_LOG_POLICY_EVENTS" -gt 0 ]; then
    echo "  Policy events: $CARRANCA_LOG_POLICY_EVENTS"
  fi
  if [ "$CARRANCA_LOG_INTEGRITY_EVENTS" -gt 0 ]; then
    echo "  Integrity events: $CARRANCA_LOG_INTEGRITY_EVENTS"
  fi
  if [ "$CARRANCA_LOG_INVALID_EVENTS" -gt 0 ]; then
    echo "  Invalid events: $CARRANCA_LOG_INVALID_EVENTS"
  fi
  echo "  Action log: $log_file"
  if [ "$CARRANCA_LOG_TOTAL_CMDS" -eq 0 ] && [ "$CARRANCA_LOG_FILE_EVENTS_TOTAL" -gt 0 ]; then
    echo "  Command capture: none recorded; changes likely came from agent-native edit/tool operations"
  fi
}

carranca_session_print_commands() {
  local line command exit_code duration_ms index=1

  if [ "${#CARRANCA_LOG_COMMAND_LINES[@]}" -eq 0 ]; then
    echo "Commands:"
    echo "  (none)"
    return
  fi

  echo "Commands:"
  for line in "${CARRANCA_LOG_COMMAND_LINES[@]}"; do
    command="$(carranca_json_get_string "$line" "command")"
    exit_code="$(carranca_json_get_number "$line" "exit_code")"
    duration_ms="$(carranca_json_get_number "$line" "duration_ms")"
    [ -z "$exit_code" ] && exit_code=0
    [ -z "$duration_ms" ] && duration_ms=0
    printf '  %d. [%s, %sms] %s\n' "$index" "$exit_code" "$duration_ms" "$command"
    index=$((index + 1))
  done
}

carranca_session_print_top_paths() {
  local limit="${1:-10}"
  local path
  local lines=""
  local count create_count modify_count delete_count

  echo "Top touched paths:"
  if [ "$CARRANCA_LOG_UNIQUE_PATHS" -eq 0 ]; then
    echo "  (none)"
    return
  fi

  for path in "${!CARRANCA_LOG_PATH_COUNTS[@]}"; do
    lines="${lines}${CARRANCA_LOG_PATH_COUNTS[$path]}"$'\t'"$path"$'\n'
  done

  local sorted_lines
  sorted_lines="$(printf '%s' "$lines" | sort -t $'\t' -k1,1nr -k2,2)"
  if [ "$limit" -gt 0 ] 2>/dev/null; then
    sorted_lines="$(printf '%s\n' "$sorted_lines" | head -n "$limit")"
  fi

  while IFS=$'\t' read -r count path; do
    [ -z "$path" ] && continue
    create_count="${CARRANCA_LOG_PATH_CREATE_COUNTS[$path]:-0}"
    modify_count="${CARRANCA_LOG_PATH_MODIFY_COUNTS[$path]:-0}"
    delete_count="${CARRANCA_LOG_PATH_DELETE_COUNTS[$path]:-0}"
    printf '  %s (%s events: %s create, %s modify, %s delete)\n' \
      "$path" "$count" "$create_count" "$modify_count" "$delete_count"
  done <<< "$sorted_lines"
}

# Check if a session has an orchestrator log (multi-agent session).
carranca_session_is_orchestrated() {
  local log_file="$1"
  local session_id
  session_id="$(basename "$log_file" .jsonl)"
  local dir
  dir="$(dirname "$log_file")"
  [ -f "$dir/$session_id.orchestrator.jsonl" ]
}

# Print summary for an orchestrated (multi-agent) session.
carranca_session_print_orchestrator_summary() {
  local log_file="$1"
  local session_id
  session_id="$(basename "$log_file" .jsonl)"
  local dir
  dir="$(dirname "$log_file")"
  local orch_file="$dir/$session_id.orchestrator.jsonl"

  [ -f "$orch_file" ] || return 1

  local line event agent exit_code mode
  echo "  Orchestrated session"

  while IFS= read -r line; do
    [ -z "$line" ] && continue
    event="$(carranca_json_get_string "$line" "event" || true)"
    case "$event" in
      session_start)
        mode="$(carranca_json_get_string "$line" "mode" || true)"
        echo "  Mode: $mode"
        ;;
      agent_start)
        agent="$(carranca_json_get_string "$line" "agent" || true)"
        echo "  Agent started: $agent"
        ;;
      agent_stop)
        agent="$(carranca_json_get_string "$line" "agent" || true)"
        exit_code="$(carranca_json_get_number "$line" "exit_code" || true)"
        echo "  Agent stopped: $agent (exit code: ${exit_code:-unknown})"
        ;;
      pipeline_abort)
        agent="$(carranca_json_get_string "$line" "agent" || true)"
        exit_code="$(carranca_json_get_number "$line" "exit_code" || true)"
        echo "  Pipeline aborted at: $agent (exit code: ${exit_code:-unknown})"
        ;;
      session_stop)
        exit_code="$(carranca_json_get_number "$line" "exit_code" || true)"
        echo "  Overall exit code: ${exit_code:-unknown}"
        ;;
    esac
  done < "$orch_file"
  echo "  Orchestrator log: $orch_file"
}

carranca_session_verify() {
  local log_file="$1"
  local state_base="${2:-${CARRANCA_STATE:-$HOME/.local/state/carranca}}"
  local session_id repo_id key_file hmac_key
  local prev_hmac="0"
  local line seq ts payload hmac_field expected_hmac
  local line_no=0
  local errors=0

  session_id="$(basename "$log_file" .jsonl)"
  repo_id="$(basename "$(dirname "$log_file")")"
  key_file="$state_base/sessions/$repo_id/$session_id.hmac-key"

  if [ ! -f "$key_file" ]; then
    echo "FAIL: HMAC key file not found: $key_file"
    echo "  This session was recorded before HMAC signing was enabled."
    return 1
  fi

  hmac_key="$(cat "$key_file")"
  if [ -z "$hmac_key" ] || ! [[ "$hmac_key" =~ ^[0-9a-fA-F]+$ ]]; then
    echo "FAIL: HMAC key is empty or invalid hex: $key_file"
    return 1
  fi

  local hmac_re=',"hmac":"([^"]*)"}$'
  local seq_re=',"seq":([0-9]+)}$'

  while IFS= read -r line; do
    [ -z "$line" ] && continue
    line_no=$((line_no + 1))

    # Extract trailing hmac field and strip only the trailing hmac before }
    if [[ "$line" =~ $hmac_re ]]; then
      hmac_field="${BASH_REMATCH[1]}"
      payload="$(printf '%s' "$line" | sed 's/,"hmac":"[^"]*"}$/}/')"
    else
      hmac_field=""
      payload="$line"
    fi

    if [[ "$payload" =~ $seq_re ]]; then
      seq="${BASH_REMATCH[1]}"
    else
      seq="$(carranca_json_get_number "$payload" "seq")"
    fi
    if [ -z "$seq" ] || ! [[ "$seq" =~ ^[0-9]+$ ]] || [ "$seq" -ne "$line_no" ]; then
      echo "FAIL: Sequence error at line $line_no (expected seq=$line_no, got seq=${seq:-missing})"
      errors=$((errors + 1))
    fi

    ts="$(carranca_json_get_string "$line" "ts")"

    # Recompute HMAC
    local hmac_input="${prev_hmac}|${seq}|${ts}|${payload}"
    expected_hmac="$(printf '%s' "$hmac_input" | openssl dgst -sha256 -mac HMAC -macopt "hexkey:$hmac_key" -hex 2>/dev/null | awk '{print $NF}')"

    if [ -z "$expected_hmac" ] || [ "$hmac_field" != "$expected_hmac" ]; then
      echo "FAIL: HMAC mismatch at line $line_no (seq=$seq)"
      echo "  expected: $expected_hmac"
      echo "  got:      $hmac_field"
      errors=$((errors + 1))
    fi
    prev_hmac="$hmac_field"
  done < "$log_file"

  if [ "$line_no" -eq 0 ]; then
    echo "FAIL: Log file contains 0 events: $log_file"
    errors=$((errors + 1))
  fi

  # --- Checksum verification ---
  local checksum_file="${log_file%.jsonl}.checksums"
  if [ -f "$checksum_file" ]; then
    echo "Verifying checksums..."
    local checksum_line_no=0
    local checksum_errors=0
    local log_line expected_hash actual_hash
    local prev_checksum_hash=""
    local checksum_mode="unknown"

    exec 8< "$checksum_file"
    while IFS= read -r log_line; do
      [ -z "$log_line" ] && continue
      checksum_line_no=$((checksum_line_no + 1))
      if IFS= read -r expected_hash <&8; then
        if [ "$checksum_mode" = "legacy" ]; then
          local unchained_hash
          unchained_hash="$(printf '%s' "$log_line" | openssl dgst -sha256 -hex 2>/dev/null | awk '{print $NF}')"
          if [ "$unchained_hash" != "$expected_hash" ]; then
            echo "FAIL: Checksum mismatch at line $checksum_line_no (seq=$(carranca_json_get_number "$log_line" "seq"))"
            echo "  expected: $expected_hash"
            echo "  got:      $unchained_hash"
            checksum_errors=$((checksum_errors + 1))
          fi
        else
          # Chained checksum: hash includes previous checksum hash (empty for first entry)
          actual_hash="$(printf '%s' "${prev_checksum_hash}${log_line}" | openssl dgst -sha256 -hex 2>/dev/null | awk '{print $NF}')"
          if [ "$actual_hash" = "$expected_hash" ]; then
            if [ "$checksum_line_no" -gt 1 ]; then
              checksum_mode="chained"
            fi
          elif [ "$checksum_mode" = "unknown" ] && [ "$checksum_line_no" -gt 1 ]; then
            # Allow legacy unchained mode ONLY on first chained mismatch (line 2) before chained mode is confirmed
            local unchained_hash
            unchained_hash="$(printf '%s' "$log_line" | openssl dgst -sha256 -hex 2>/dev/null | awk '{print $NF}')"
            if [ "$unchained_hash" = "$expected_hash" ]; then
              checksum_mode="legacy"
              echo "WARN: Legacy unchained checksums detected at line $checksum_line_no"
            else
              echo "FAIL: Checksum mismatch at line $checksum_line_no (seq=$(carranca_json_get_number "$log_line" "seq"))"
              echo "  expected: $expected_hash"
              echo "  got:      $actual_hash"
              checksum_errors=$((checksum_errors + 1))
            fi
          else
            echo "FAIL: Checksum mismatch at line $checksum_line_no (seq=$(carranca_json_get_number "$log_line" "seq"))"
            echo "  expected: $expected_hash"
            echo "  got:      $actual_hash"
            checksum_errors=$((checksum_errors + 1))
          fi
        fi
        prev_checksum_hash="$expected_hash"
      else
        echo "WARN: Checksum file has fewer entries than log ($checksum_line_no < $line_no)"
        checksum_errors=$((checksum_errors + 1))
      fi
    done < "$log_file"
    local _extra
    if IFS= read -r _extra <&8; then
      echo "FAIL: Checksum file has more entries than log (possible log truncation)"
      checksum_errors=$((checksum_errors + 1))
    fi
    exec 8<&-

    if [ "$checksum_line_no" -ne "$line_no" ]; then
      echo "WARN: Checksum file has $checksum_line_no entries, log has $line_no entries"
    fi

    if [ "$checksum_errors" -gt 0 ]; then
      errors=$((errors + checksum_errors))
    fi
  else
    echo "No checksum file found (session predates checksum hardening)"
  fi

  if [ "$errors" -eq 0 ]; then
    echo "OK: $line_no events verified, chain intact"
    return 0
  else
    echo "FAIL: $errors integrity error(s) in $line_no events"
    return 1
  fi
}

carranca_session_export() {
  local log_file="$1"
  local state_base="${2:-${CARRANCA_STATE:-$HOME/.local/state/carranca}}"
  local session_id repo_id key_file checksum_file
  local archive_dir archive_tar sig_file

  session_id="$(basename "$log_file" .jsonl)"
  repo_id="$(basename "$(dirname "$log_file")")"
  key_file="$state_base/sessions/$repo_id/$session_id.hmac-key"
  checksum_file="$state_base/sessions/$repo_id/$session_id.checksums"

  # Build archive in a temp directory
  archive_dir="$(mktemp -d)"
  local bundle_dir="$archive_dir/$session_id"
  mkdir -p "$bundle_dir"

  # Copy session files into the bundle
  cp "$log_file" "$bundle_dir/"
  [ -f "$key_file" ] && cp "$key_file" "$bundle_dir/"
  [ -f "$checksum_file" ] && cp "$checksum_file" "$bundle_dir/"

  # Create tar archive
  archive_tar="$state_base/sessions/$repo_id/$session_id.tar"
  tar -cf "$archive_tar" -C "$archive_dir" "$session_id"

  # Create detached HMAC signature
  # The archive signature proves consistency with the session's HMAC chain,
  # not independent authenticity. The HMAC key lives alongside the log in
  # /state/, so anyone with /state/ access can produce valid signatures.
  # For true non-repudiation, asymmetric signing (ed25519) with an external
  # key would be needed.
  sig_file="${archive_tar}.sig"
  if [ -f "$key_file" ]; then
    local hmac_key
    hmac_key="$(cat "$key_file")"
    openssl dgst -sha256 -mac HMAC -macopt "hexkey:$hmac_key" -hex "$archive_tar" 2>/dev/null \
      | awk '{print $NF}' > "$sig_file"
  else
    # No HMAC key — write SHA-256 hash as unsigned digest
    openssl dgst -sha256 -hex "$archive_tar" 2>/dev/null \
      | awk '{print $NF}' > "$sig_file"
    echo "WARN: No HMAC key found; signature is an unsigned SHA-256 digest"
  fi

  rm -rf "$archive_dir"

  echo "Exported: $archive_tar"
  echo "Signature: $sig_file"
  return 0
}
