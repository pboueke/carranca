#!/usr/bin/env bash
# carranca/cli/lib/orchestrator.sh — Multi-agent orchestration (Phase 6.2)
#
# Supports running multiple agents in pipeline (sequential) or parallel mode.
# Each agent gets its own container, FIFO, logger, and security boundary.

_orchestrator_lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if ! declare -F carranca_lifecycle_build_images >/dev/null 2>&1; then
  source "$_orchestrator_lib_dir/lifecycle.sh"
fi
if ! declare -F carranca_workspace_create >/dev/null 2>&1; then
  source "$_orchestrator_lib_dir/workspace.sh"
fi
unset _orchestrator_lib_dir

ORCH_PARENT_SESSION_ID=""
_ORCH_PARALLEL_PIDS=()
_ORCH_PARALLEL_SIGNAL=""

# Read orchestration config from .carranca.yml.
# Sets: ORCH_MODE, ORCH_WORKSPACE, ORCH_MERGE
carranca_orchestrator_read_config() {
  ORCH_MODE="$(carranca_config_get orchestration.mode 2>/dev/null || true)"
  ORCH_WORKSPACE="$(carranca_config_get orchestration.workspace 2>/dev/null || true)"
  ORCH_MERGE="$(carranca_config_get orchestration.merge 2>/dev/null || true)"

  if [ -z "$ORCH_MODE" ]; then ORCH_MODE="pipeline"; fi
  if [ -z "$ORCH_WORKSPACE" ]; then ORCH_WORKSPACE="isolated"; fi
  if [ -z "$ORCH_MERGE" ]; then ORCH_MERGE="carry"; fi
}

# Validate orchestration config.
carranca_orchestrator_validate() {
  case "$ORCH_MODE" in
    pipeline|parallel) ;;
    *) carranca_die "Invalid orchestration.mode '$ORCH_MODE' — must be 'pipeline' or 'parallel'" ;;
  esac
  case "$ORCH_WORKSPACE" in
    isolated|shared) ;;
    *) carranca_die "Invalid orchestration.workspace '$ORCH_WORKSPACE' — must be 'isolated' or 'shared'" ;;
  esac
  case "$ORCH_MERGE" in
    carry|discard) ;;
    *) carranca_die "Invalid orchestration.merge '$ORCH_MERGE' — must be 'carry' or 'discard'" ;;
  esac

  local count
  count="$(carranca_config_agent_count)"
  if [ "$count" -lt 2 ]; then
    carranca_die "Orchestration requires at least 2 agents (found $count)"
  fi
}

# Write an event to the orchestrator log.
# Args: event_json
_orch_write_event() {
  local event="$1"
  local ts
  ts="$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)"
  printf '{"type":"orchestration_event","ts":"%s","session_id":"%s",%s}\n' \
    "$ts" "${ORCH_PARENT_SESSION_ID:-$SESSION_ID}" "$event" >> "$ORCH_LOG_FILE"
}

# Container naming for multi-agent: carranca-<SESSION>-<AGENT_NAME>-{agent,logger,observer,fifo}
_orch_set_agent_names() {
  local agent_name="$1"
  local base_sid="${2:-${ORCH_PARENT_SESSION_ID:-$SESSION_ID}}"
  LOGGER_NAME="carranca-${base_sid}-${agent_name}-logger"
  AGENT_CONTAINER_NAME="carranca-${base_sid}-${agent_name}-agent"
  OBSERVER_NAME="carranca-${base_sid}-${agent_name}-observer"
  FIFO_VOLUME="carranca-${base_sid}-${agent_name}-fifo"
  LOGGER_IMAGE="carranca-${base_sid}-${agent_name}-logger"
  AGENT_IMAGE="carranca-${base_sid}-${agent_name}-agent"
}

# Stop all containers and temporary state artifacts for one agent sub-session.
_orch_stop_agent() {
  local agent_name="$1"
  local base_sid="${2:-${ORCH_PARENT_SESSION_ID:-$SESSION_ID}}"
  local agent_sid="${base_sid}-${agent_name}"
  _orch_set_agent_names "$agent_name" "$base_sid"
  carranca_runtime_rm -f "$AGENT_CONTAINER_NAME" 2>/dev/null || true
  carranca_runtime_rm -f "$OBSERVER_NAME" 2>/dev/null || true
  carranca_runtime_stop -t 5 "$LOGGER_NAME" 2>/dev/null || true
  carranca_runtime_rm -f "$LOGGER_NAME" 2>/dev/null || true
  carranca_runtime_volume rm "$FIFO_VOLUME" 2>/dev/null || true
  carranca_runtime_rmi "$AGENT_IMAGE" "$LOGGER_IMAGE" 2>/dev/null || true

  if [ -n "${STATE_DIR:-}" ] && [ -d "$STATE_DIR" ]; then
    rm -rf "$STATE_DIR/${agent_sid}.carranca-overlay"
    rm -f \
      "$STATE_DIR/${agent_sid}.observer-token" \
      "$STATE_DIR/${agent_sid}.agent-container-id" \
      "$STATE_DIR/${agent_sid}.agent-host-pid" \
      "$STATE_DIR/.${agent_sid}.host-timeout" \
      "$STATE_DIR/.${agent_sid}.host-logger-lost"
  fi
}

# Run a single agent sub-session. Returns the agent exit code.
# Args: agent_name workspace_path
# Uses globals for security/policy flags.
_orch_run_agent() {
  local agent_name="$1"
  local agent_workspace="$2"
  local orig_workspace="$WORKSPACE"
  local orig_session_id="$SESSION_ID"
  local orig_agent_name="${SELECTED_AGENT_NAME:-}"
  local orig_agent_command="${AGENT_COMMAND:-}"
  local orig_agent_adapter="${AGENT_ADAPTER:-}"
  local orig_empty_dir="${CARRANCA_EMPTY_DIR:-}"
  local -a orig_pid_ns_flags=()
  if declare -p PID_NS_FLAGS_ARR >/dev/null 2>&1; then
    orig_pid_ns_flags=(${PID_NS_FLAGS_ARR[@]+"${PID_NS_FLAGS_ARR[@]}"})
  fi

  # Per-agent SESSION_ID and naming isolation
  SESSION_ID="${orig_session_id}-${agent_name}"
  _orch_set_agent_names "$agent_name" "$orig_session_id"
  if [ "${INDEPENDENT_OBSERVER:-}" != "true" ] && { [ "${EXECVE_TRACING:-}" = "true" ] || [ "${NETWORK_LOGGING:-}" = "true" ]; }; then
    PID_NS_FLAGS_ARR=("--pid=container:$LOGGER_NAME")
  else
    PID_NS_FLAGS_ARR=()
  fi
  SELECTED_AGENT_NAME="$agent_name"
  AGENT_COMMAND="$(carranca_config_agent_field "$agent_name" command)"
  AGENT_ADAPTER="$(carranca_config_agent_driver_for "$agent_name")"
  WORKSPACE="$agent_workspace"

  # Per-agent empty dir overlay
  CARRANCA_EMPTY_DIR="$STATE_DIR/${SESSION_ID}.carranca-overlay"
  mkdir -p "$CARRANCA_EMPTY_DIR"

  _orch_write_event "\"event\":\"agent_start\",\"agent\":\"$agent_name\",\"mode\":\"$ORCH_MODE\""
  carranca_log info "[$agent_name] Starting agent..."

  local agent_exit=0
  local resolve_pid=""

  carranca_lifecycle_build_images
  carranca_lifecycle_create_fifo
  carranca_lifecycle_start_logger
  carranca_lifecycle_wait_fifo
  carranca_lifecycle_start_observer
  carranca_lifecycle_resolve_agent_id &
  resolve_pid=$!
  carranca_lifecycle_run_agent
  if [ -n "$resolve_pid" ]; then
    kill "$resolve_pid" 2>/dev/null || true
    wait "$resolve_pid" 2>/dev/null || true
  fi

  # Post-agent: check host supervisor markers and live logger status
  local host_timeout="false"
  local host_logger_lost="false"
  if [ -n "${STATE_DIR:-}" ] && [ -n "${SESSION_ID:-}" ]; then
    local host_timeout_marker="$STATE_DIR/.${SESSION_ID}.host-timeout"
    local host_logger_lost_marker="$STATE_DIR/.${SESSION_ID}.host-logger-lost"
    [ -f "$host_timeout_marker" ] && host_timeout="true"
    [ -f "$host_logger_lost_marker" ] && host_logger_lost="true"
    rm -f "$host_timeout_marker" "$host_logger_lost_marker"
  fi

  local logger_running
  logger_running="$(carranca_runtime_call inspect --format '{{.State.Running}}' "$LOGGER_NAME" 2>/dev/null || true)"
  if [ "$host_logger_lost" = "true" ] || [ "$logger_running" != "true" ]; then
    carranca_log error "[$agent_name] Logger lost — fail closed"
    AGENT_EXIT_CODE=71
  fi

  _orch_stop_agent "$agent_name" "$orig_session_id"
  sleep 1

  # Detect timeout (host marker or carranca-sourced policy_event only)
  local log_file="$STATE_DIR/$SESSION_ID.jsonl"
  if [ "$AGENT_EXIT_CODE" != "71" ]; then
    if [ "$host_timeout" = "true" ]; then
      AGENT_EXIT_CODE=124
    elif [ -f "$log_file" ] && grep -q '"source":"carranca".*"policy":"max_duration".*"action":"timeout"' "$log_file" 2>/dev/null; then
      AGENT_EXIT_CODE=124
    fi
  fi

  agent_exit="$AGENT_EXIT_CODE"
  _orch_write_event "\"event\":\"agent_stop\",\"agent\":\"$agent_name\",\"exit_code\":$agent_exit"
  carranca_log info "[$agent_name] Finished (exit code: $agent_exit)"

  # Restore globals
  WORKSPACE="$orig_workspace"
  SESSION_ID="$orig_session_id"
  SELECTED_AGENT_NAME="$orig_agent_name"
  AGENT_COMMAND="$orig_agent_command"
  AGENT_ADAPTER="$orig_agent_adapter"
  CARRANCA_EMPTY_DIR="$orig_empty_dir"
  PID_NS_FLAGS_ARR=(${orig_pid_ns_flags[@]+"${orig_pid_ns_flags[@]}"})

  return "$agent_exit"
}

# Pipeline mode: run agents sequentially, fail-fast on first failure.
carranca_orchestrator_pipeline() {
  local agent_names=()
  local name

  while IFS= read -r name; do
    [ -z "$name" ] && continue
    agent_names+=("$name")
  done < <(carranca_config_agent_names)

  _orch_write_event "\"event\":\"pipeline_start\",\"agents\":\"${agent_names[*]}\",\"workspace\":\"$ORCH_WORKSPACE\",\"merge\":\"$ORCH_MERGE\""
  carranca_log info "Pipeline: ${agent_names[*]} (workspace: $ORCH_WORKSPACE, merge: $ORCH_MERGE)"

  local overall_exit=0
  local agent_workspace="$WORKSPACE"
  local prev_workspace=""

  for name in "${agent_names[@]}"; do
    # Workspace isolation
    if [ "$ORCH_WORKSPACE" = "isolated" ]; then
      agent_workspace="$(carranca_workspace_create "$WORKSPACE" "$name" "$prev_workspace")"
    fi

    local agent_exit=0
    _orch_run_agent "$name" "$agent_workspace" || agent_exit=$?

    if [ "$ORCH_WORKSPACE" = "isolated" ] && [ "$ORCH_MERGE" = "carry" ]; then
      prev_workspace="$agent_workspace"
    fi

    if [ "$agent_exit" -ne 0 ]; then
      overall_exit="$agent_exit"
      carranca_log error "Pipeline aborted: $name failed with exit code $agent_exit"
      _orch_write_event "\"event\":\"pipeline_abort\",\"agent\":\"$name\",\"exit_code\":$agent_exit"
      break
    fi
  done

  if [ "$ORCH_WORKSPACE" = "isolated" ] && [ "$ORCH_MERGE" = "carry" ] && \
     [ "$overall_exit" -eq 0 ] && [ -n "$prev_workspace" ] && [ -d "$prev_workspace" ]; then
    carranca_log info "Syncing carried workspace changes back to $WORKSPACE"
    carranca_workspace_sync_back "$prev_workspace" "$WORKSPACE"
    _orch_write_event "\"event\":\"workspace_sync\",\"status\":\"completed\""
  fi

  _orch_write_event "\"event\":\"pipeline_stop\",\"exit_code\":$overall_exit"
  return "$overall_exit"
}

_orch_parallel_abort() {
  local sig="$1"
  _ORCH_PARALLEL_SIGNAL="$sig"
  local p
  for p in ${_ORCH_PARALLEL_PIDS[@]+"${_ORCH_PARALLEL_PIDS[@]}"}; do
    kill -TERM "$p" 2>/dev/null || true
  done
  local parent_sid="${ORCH_PARENT_SESSION_ID:-$SESSION_ID}"
  carranca_session_stop "$parent_sid" "${STATE_DIR:-}" 2>/dev/null || true
  for p in ${_ORCH_PARALLEL_PIDS[@]+"${_ORCH_PARALLEL_PIDS[@]}"}; do
    wait "$p" 2>/dev/null || true
  done
}

# Parallel mode: run all agents concurrently, wait for all to complete.
carranca_orchestrator_parallel() {
  local agent_names=()
  local name

  while IFS= read -r name; do
    [ -z "$name" ] && continue
    agent_names+=("$name")
  done < <(carranca_config_agent_names)

  _orch_write_event "\"event\":\"parallel_start\",\"agents\":\"${agent_names[*]}\",\"workspace\":\"$ORCH_WORKSPACE\""
  carranca_log info "Parallel: ${agent_names[*]} (workspace: $ORCH_WORKSPACE)"

  _ORCH_PARALLEL_PIDS=()
  _ORCH_PARALLEL_SIGNAL=""
  local exit_file
  exit_file="$(mktemp -d)/exits"
  mkdir -p "$exit_file"

  local prev_int_trap prev_term_trap
  prev_int_trap="$(trap -p SIGINT || true)"
  prev_term_trap="$(trap -p SIGTERM || true)"
  trap '_orch_parallel_abort INT' SIGINT
  trap '_orch_parallel_abort TERM' SIGTERM

  for name in "${agent_names[@]}"; do
    local agent_workspace="$WORKSPACE"
    if [ "$ORCH_WORKSPACE" = "isolated" ]; then
      agent_workspace="$(carranca_workspace_create "$WORKSPACE" "$name" "")"
    fi

    (
      local rc=0
      _orch_run_agent "$name" "$agent_workspace" || rc=$?
      echo "$rc" > "$exit_file/$name"
    ) &
    _ORCH_PARALLEL_PIDS+=($!)
  done

  # Wait for all agents to complete
  local pid
  for pid in ${_ORCH_PARALLEL_PIDS[@]+"${_ORCH_PARALLEL_PIDS[@]}"}; do
    wait "$pid" 2>/dev/null || true
    if [ -n "$_ORCH_PARALLEL_SIGNAL" ]; then
      break
    fi
  done

  # Restore previous signal traps
  if [ -n "$prev_int_trap" ]; then
    eval "$prev_int_trap"
  else
    trap - SIGINT
  fi
  if [ -n "$prev_term_trap" ]; then
    eval "$prev_term_trap"
  else
    trap - SIGTERM
  fi

  # Determine overall exit code (maximum/worst or signal code)
  local overall_exit=0
  if [ "$_ORCH_PARALLEL_SIGNAL" = "INT" ]; then
    overall_exit=130
  elif [ "$_ORCH_PARALLEL_SIGNAL" = "TERM" ]; then
    overall_exit=143
  else
    for name in "${agent_names[@]}"; do
      if [ -f "$exit_file/$name" ]; then
        local agent_exit
        agent_exit="$(cat "$exit_file/$name")"
        if [ "$agent_exit" -gt "$overall_exit" ] 2>/dev/null; then
          overall_exit="$agent_exit"
        fi
      fi
    done
  fi

  _ORCH_PARALLEL_PIDS=()
  rm -rf "$(dirname "$exit_file")"

  _orch_write_event "\"event\":\"parallel_stop\",\"exit_code\":$overall_exit"
  return "$overall_exit"
}

# Main entry point for multi-agent orchestration.
# Globals: SESSION_ID, STATE_DIR, WORKSPACE, plus all config/security globals.
carranca_orchestrate_session() {
  carranca_orchestrator_read_config
  carranca_orchestrator_validate

  ORCH_PARENT_SESSION_ID="$SESSION_ID"
  ORCH_LOG_FILE="$STATE_DIR/$ORCH_PARENT_SESSION_ID.orchestrator.jsonl"
  _orch_write_event "\"event\":\"session_start\",\"mode\":\"$ORCH_MODE\",\"workspace\":\"$ORCH_WORKSPACE\""

  local exit_code=0
  case "$ORCH_MODE" in
    pipeline) carranca_orchestrator_pipeline || exit_code=$? ;;
    parallel) carranca_orchestrator_parallel || exit_code=$? ;;
  esac

  _orch_write_event "\"event\":\"session_stop\",\"exit_code\":$exit_code"
  carranca_log info "Orchestration complete (exit code: $exit_code)"

  return "$exit_code"
}
