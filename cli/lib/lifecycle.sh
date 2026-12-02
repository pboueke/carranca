#!/usr/bin/env bash
# carranca/cli/lib/lifecycle.sh — Reusable session lifecycle functions
#
# These functions encapsulate the container operations for running a single
# agent session: image build, logger start, FIFO wait, observer start, agent
# run, post-agent checks, and summary.
#
# Callers must set these globals before calling lifecycle functions:
#   CARRANCA_HOME, STATE_BASE, WORKSPACE, SESSION_ID, STATE_DIR,
#   REPO_ID, REPO_NAME, SELECTED_AGENT_NAME, AGENT_COMMAND, AGENT_ADAPTER,
#   CONTAINER_RUNTIME, HOST_UID, HOST_GID, HOST_GROUPS, AGENT_HOME,
#   LOGGER_CAP_FLAGS_ARR, AGENT_IDENTITY_FLAGS_ARR,
#   (and all policy/security/volume *_ARR flags computed by run.sh config phase)
#
# For multi-agent orchestration, the caller overrides naming globals
# (LOGGER_NAME, AGENT_CONTAINER_NAME, etc.) per agent before calling.

_lifecycle_lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if ! declare -F carranca_runtime_run >/dev/null 2>&1; then
  source "$_lifecycle_lib_dir/runtime.sh"
fi
if ! declare -F carranca_session_prefix >/dev/null 2>&1; then
  source "$_lifecycle_lib_dir/session.sh"
fi
unset _lifecycle_lib_dir

# Build logger and agent images for a session.
# Globals: CARRANCA_HOME, LOGGER_IMAGE, AGENT_IMAGE
carranca_lifecycle_build_images() {
  carranca_log info "Building images..."
  carranca_runtime_build -q -t "$LOGGER_IMAGE" -f "$CARRANCA_HOME/runtime/Containerfile.logger" "$CARRANCA_HOME/runtime" >/dev/null
  carranca_runtime_build -q -t "$AGENT_IMAGE" -f ".carranca/Containerfile" ".carranca" >/dev/null
}

# Create the shared FIFO tmpfs volume.
# Globals: FIFO_VOLUME
carranca_lifecycle_create_fifo() {
  carranca_runtime_volume create "$FIFO_VOLUME" --driver local --opt type=tmpfs --opt device=tmpfs >/dev/null
}

# Start the logger container (detached).
# Globals: LOGGER_NAME, FIFO_VOLUME, WORKSPACE, STATE_DIR, SESSION_ID,
#          REPO_ID, REPO_NAME, SELECTED_AGENT_NAME, AGENT_ADAPTER,
#          CONTAINER_RUNTIME, AGENT_CONTAINER_NAME, LOGGER_CAP_FLAGS_ARR,
#          PTRACE_CAP_FLAGS_ARR, SECRETMON_CAP_FLAGS_ARR, LOGGER_EXTRA_FLAGS_ARR,
#          LOGGER_IMAGE, WATCHED_PATHS_ENV, EXECVE_TRACING, RESOURCE_INTERVAL,
#          SECRET_MONITORING, NETWORK_LOGGING, NETWORK_INTERVAL, MAX_DURATION,
#          RESOURCE_MEMORY, ENFORCE_WATCHED_PATHS, ENFORCED_PATHS,
#          DEGRADED_GLOBS, NETWORK_MODE, NETWORK_POLICY_RULES,
#          INDEPENDENT_OBSERVER, HOST_GID
carranca_lifecycle_start_logger() {
  carranca_log info "Starting logger..."
  carranca_runtime_run -d --rm \
    --name "$LOGGER_NAME" \
    ${LOGGER_CAP_FLAGS_ARR[@]+"${LOGGER_CAP_FLAGS_ARR[@]}"} \
    ${PTRACE_CAP_FLAGS_ARR[@]+"${PTRACE_CAP_FLAGS_ARR[@]}"} \
    -v "$FIFO_VOLUME:/fifo" \
    -v "$WORKSPACE:/workspace:ro" \
    -v "$STATE_DIR:/state" \
    -e "SESSION_ID=$SESSION_ID" \
    -e "REPO_ID=$REPO_ID" \
    -e "REPO_NAME=$REPO_NAME" \
    -e "REPO_PATH=$WORKSPACE" \
    -e "WATCHED_PATHS=$WATCHED_PATHS_ENV" \
    -e "AGENT_NAME=$SELECTED_AGENT_NAME" \
    -e "AGENT_ADAPTER=$AGENT_ADAPTER" \
    -e "ENGINE=$CONTAINER_RUNTIME" \
    -e "EXECVE_TRACING=${EXECVE_TRACING:-}" \
    -v /sys/fs/cgroup:/hostcgroup:ro \
    -e "RESOURCE_INTERVAL=${RESOURCE_INTERVAL:-}" \
    -e "AGENT_CONTAINER_NAME=$AGENT_CONTAINER_NAME" \
    -e "SECRET_MONITORING=${SECRET_MONITORING:-}" \
    -e "NETWORK_LOGGING=${NETWORK_LOGGING:-}" \
    -e "NETWORK_INTERVAL=${NETWORK_INTERVAL:-}" \
    -e "MAX_DURATION=${MAX_DURATION:-}" \
    -e "RESOURCE_MEMORY_LIMIT=${RESOURCE_MEMORY:-}" \
    -e "ENFORCE_WATCHED_PATHS=${ENFORCE_WATCHED_PATHS:-}" \
    -e "ENFORCED_PATHS=${ENFORCED_PATHS:-}" \
    -e "DEGRADED_GLOBS=${DEGRADED_GLOBS:-}" \
    -e "NETWORK_MODE=${NETWORK_MODE:-full}" \
    -e "NETWORK_POLICY_RULES=${NETWORK_POLICY_RULES:-}" \
    -e "INDEPENDENT_OBSERVER=${INDEPENDENT_OBSERVER:-}" \
    -e "AGENT_GID=${HOST_GID:-}" \
    -e "HOST_UID=${HOST_UID:-}" \
    ${SECRETMON_CAP_FLAGS_ARR[@]+"${SECRETMON_CAP_FLAGS_ARR[@]}"} \
    ${LOGGER_EXTRA_FLAGS_ARR[@]+"${LOGGER_EXTRA_FLAGS_ARR[@]}"} \
    "$LOGGER_IMAGE" >/dev/null
}

# Wait for the FIFO to become ready inside the logger container.
# Globals: LOGGER_NAME
carranca_lifecycle_wait_fifo() {
  local wait=0
  while [ "$wait" -lt 30 ]; do
    if carranca_runtime_exec "$LOGGER_NAME" test -p /fifo/events 2>/dev/null; then
      return 0
    fi
    sleep 0.5
    wait=$((wait + 1))
  done
  carranca_die "Logger FIFO not ready after 15s — fail closed (session cannot proceed without logging)"
}

# Start the independent observer sidecar (optional).
# Globals: INDEPENDENT_OBSERVER, OBSERVER_NAME, FIFO_VOLUME, STATE_DIR,
#          SESSION_ID, AGENT_CONTAINER_NAME, NETWORK_LOGGING,
#          NETWORK_INTERVAL, LOGGER_IMAGE
carranca_lifecycle_start_observer() {
  [ "$INDEPENDENT_OBSERVER" = "true" ] || return 0
  carranca_log info "Starting independent observer..."
  carranca_runtime_run -d --rm \
    --name "$OBSERVER_NAME" \
    --pid=host \
    --cap-add SYS_PTRACE \
    -v "$FIFO_VOLUME:/fifo" \
    -v "$STATE_DIR:/state" \
    -e "SESSION_ID=$SESSION_ID" \
    -e "AGENT_CONTAINER_NAME=$AGENT_CONTAINER_NAME" \
    -e "NETWORK_LOGGING=${NETWORK_LOGGING:-}" \
    -e "NETWORK_INTERVAL=${NETWORK_INTERVAL:-}" \
    --entrypoint /usr/local/bin/observer.sh \
    "$LOGGER_IMAGE" >/dev/null
}

# Resolve agent container ID (and host PID) in background.
# The container ID is used by the resource sampler for cgroup lookup.
# The host PID is written for the observer's fallback when cgroup-based
# PID discovery fails (common with rootless Podman on cgroup v2).
# Uses a single inspect call to avoid extra podman lock contention.
# Globals: AGENT_CONTAINER_NAME, STATE_DIR, SESSION_ID
carranca_lifecycle_resolve_agent_id() {
  local attempts=0
  while [ "$attempts" -lt 30 ]; do
    local info
    info="$(carranca_runtime_call inspect --format '{{.Id}}|{{.State.Pid}}' "$AGENT_CONTAINER_NAME" 2>/dev/null || true)"
    if [ -n "$info" ]; then
      local cid="${info%%|*}"
      local host_pid="${info##*|}"
      if [ -n "$cid" ]; then
        printf '%s' "$cid" > "$STATE_DIR/${SESSION_ID}.agent-container-id"
        if [ -n "$host_pid" ] && [ "$host_pid" -gt 0 ] 2>/dev/null; then
          printf '%s' "$host_pid" > "$STATE_DIR/${SESSION_ID}.agent-host-pid"
        fi
        return 0
      fi
    fi
    sleep 1
    attempts=$((attempts + 1))
  done
}

# Host-side enforcement supervisor: monitors logger liveness and wall-clock timeout.
# Writes marker files in $STATE_DIR and force-removes $AGENT_CONTAINER_NAME on trigger.
# Runs in a background subshell; exits cleanly on SIGTERM/SIGINT.
# Globals: STATE_DIR, SESSION_ID, LOGGER_NAME, AGENT_CONTAINER_NAME, MAX_DURATION
_carranca_host_supervisor() {
  local start_epoch now elapsed logger_running sleep_pid=""
  start_epoch="$(date +%s)"
  trap 'if [ -n "$sleep_pid" ]; then kill "$sleep_pid" 2>/dev/null || true; wait "$sleep_pid" 2>/dev/null || true; fi; exit 0' TERM INT

  while true; do
    sleep 1 &
    sleep_pid=$!
    wait "$sleep_pid" 2>/dev/null || true
    sleep_pid=""

    # 1. Logger liveness check (fail-closed)
    if [ -n "${LOGGER_NAME:-}" ]; then
      logger_running="$(carranca_runtime_call inspect --format '{{.State.Running}}' "$LOGGER_NAME" 2>/dev/null || true)"
      if [ "$logger_running" != "true" ]; then
        if [ -n "${STATE_DIR:-}" ] && [ -d "$STATE_DIR" ] && [ -n "${SESSION_ID:-}" ]; then
          : > "$STATE_DIR/.${SESSION_ID}.host-logger-lost"
        fi
        if [ -n "${AGENT_CONTAINER_NAME:-}" ]; then
          carranca_runtime_call kill "$AGENT_CONTAINER_NAME" 2>/dev/null || true
          carranca_runtime_rm -f "$AGENT_CONTAINER_NAME" 2>/dev/null || true
        fi
        return 0
      fi
    fi

    # 2. Wall-clock timeout check
    if [ -n "${MAX_DURATION:-}" ] && [ "$MAX_DURATION" -gt 0 ] 2>/dev/null; then
      now="$(date +%s)"
      elapsed=$((now - start_epoch))
      if [ "$elapsed" -ge "$MAX_DURATION" ]; then
        if [ -n "${STATE_DIR:-}" ] && [ -d "$STATE_DIR" ] && [ -n "${SESSION_ID:-}" ]; then
          : > "$STATE_DIR/.${SESSION_ID}.host-timeout"
        fi
        if [ -n "${AGENT_CONTAINER_NAME:-}" ]; then
          carranca_runtime_call kill "$AGENT_CONTAINER_NAME" 2>/dev/null || true
          carranca_runtime_rm -f "$AGENT_CONTAINER_NAME" 2>/dev/null || true
        fi
        return 0
      fi
    fi
  done
}

# Run the agent container interactively. Sets AGENT_EXIT_CODE.
# Globals: AGENT_CONTAINER_NAME, AGENT_IDENTITY_FLAGS_ARR, PID_NS_FLAGS_ARR,
#          FIFO_VOLUME, WORKSPACE, CARRANCA_EMPTY_DIR, CARRANCA_CONFIG_FILE,
#          AGENT_HOME, CACHE_FLAGS_ARR, CUSTOM_VOLUME_FLAGS_ARR,
#          SKILL_MOUNT_FLAGS_ARR, EXTRA_GROUP_FLAGS_ARR, SECCOMP_FLAGS_ARR,
#          APPARMOR_FLAGS_ARR, CAP_DROP_FLAGS_ARR, CAP_ADD_FLAGS_ARR,
#          AGENT_COMMAND, SESSION_ID, NETWORK_FLAGS_ARR,
#          RESOURCE_LIMIT_FLAGS_ARR, READ_ONLY_FLAGS_ARR,
#          FILESYSTEM_RO_FLAGS_ARR, POLICY_HOOKS_FLAGS_ARR,
#          POLICY_HOOKS_ENV_ARR, NETWORK_POLICY_FLAGS_ARR,
#          NETWORK_POLICY_ENV_ARR, NETWORK_POLICY_ENTRYPOINT_ARR,
#          EXTRA_FLAGS_ARR, AGENT_ENV_FLAGS_ARR, AGENT_IMAGE
carranca_lifecycle_run_agent() {
  local -a tty_flags=(-i)
  if [ -t 0 ]; then
    tty_flags=(-it)
  fi

  local -a _np_entry=(${NETWORK_POLICY_ENTRYPOINT_ARR[@]+"${NETWORK_POLICY_ENTRYPOINT_ARR[@]}"})
  local -a effective_identity_flags=()
  if [ "${#_np_entry[@]}" -eq 0 ]; then
    effective_identity_flags=(${AGENT_IDENTITY_FLAGS_ARR[@]+"${AGENT_IDENTITY_FLAGS_ARR[@]}"})
  fi

  local -a extra_config_overlay_flags=()
  if [ -n "${CARRANCA_CONFIG_FILE:-}" ] && [ -n "${WORKSPACE:-}" ]; then
    local ws_real cfg_candidate cfg_real rel_config
    ws_real="$(realpath -P "$WORKSPACE" 2>/dev/null || printf '%s' "$WORKSPACE")"
    case "$CARRANCA_CONFIG_FILE" in
      /*) cfg_candidate="$CARRANCA_CONFIG_FILE" ;;
      *)
        if [ -e "$ws_real/$CARRANCA_CONFIG_FILE" ]; then
          cfg_candidate="$ws_real/$CARRANCA_CONFIG_FILE"
        else
          cfg_candidate="$CARRANCA_CONFIG_FILE"
        fi
        ;;
    esac
    if [ -f "$cfg_candidate" ]; then
      cfg_real="$(realpath -P "$cfg_candidate" 2>/dev/null || true)"
      case "$cfg_real" in
        "$ws_real"/*)
          rel_config="${cfg_real#"$ws_real"/}"
          if [ -n "$rel_config" ] && [ "$rel_config" != ".carranca.yml" ]; then
            extra_config_overlay_flags=(-v "/dev/null:/workspace/$rel_config:ro")
          fi
          ;;
      esac
    fi
  fi

  local sup_pid=""
  _carranca_host_supervisor &
  sup_pid=$!
  _CARRANCA_SUP_PID="$sup_pid"

  local -a run_args=(
    "${tty_flags[@]}" --rm
    --name "$AGENT_CONTAINER_NAME"
    ${effective_identity_flags[@]+"${effective_identity_flags[@]}"}
    ${PID_NS_FLAGS_ARR[@]+"${PID_NS_FLAGS_ARR[@]}"}
    -v "$FIFO_VOLUME:/fifo"
    -v "$WORKSPACE:/workspace:rw"
    -v "$CARRANCA_EMPTY_DIR:/workspace/.carranca:ro"
    -v /dev/null:/workspace/.carranca.yml:ro
    ${extra_config_overlay_flags[@]+"${extra_config_overlay_flags[@]}"}
    -e "HOME=$AGENT_HOME"
    -e "USER=carranca"
    ${CACHE_FLAGS_ARR[@]+"${CACHE_FLAGS_ARR[@]}"}
    ${CUSTOM_VOLUME_FLAGS_ARR[@]+"${CUSTOM_VOLUME_FLAGS_ARR[@]}"}
    ${SKILL_MOUNT_FLAGS_ARR[@]+"${SKILL_MOUNT_FLAGS_ARR[@]}"}
    ${EXTRA_GROUP_FLAGS_ARR[@]+"${EXTRA_GROUP_FLAGS_ARR[@]}"}
    ${SECCOMP_FLAGS_ARR[@]+"${SECCOMP_FLAGS_ARR[@]}"}
    ${APPARMOR_FLAGS_ARR[@]+"${APPARMOR_FLAGS_ARR[@]}"}
    ${CAP_DROP_FLAGS_ARR[@]+"${CAP_DROP_FLAGS_ARR[@]}"}
    ${CAP_ADD_FLAGS_ARR[@]+"${CAP_ADD_FLAGS_ARR[@]}"}
    -e "AGENT_COMMAND=$AGENT_COMMAND"
    -e "SESSION_ID=$SESSION_ID"
    ${NETWORK_FLAGS_ARR[@]+"${NETWORK_FLAGS_ARR[@]}"}
    ${RESOURCE_LIMIT_FLAGS_ARR[@]+"${RESOURCE_LIMIT_FLAGS_ARR[@]}"}
    ${READ_ONLY_FLAGS_ARR[@]+"${READ_ONLY_FLAGS_ARR[@]}"}
    ${FILESYSTEM_RO_FLAGS_ARR[@]+"${FILESYSTEM_RO_FLAGS_ARR[@]}"}
    ${POLICY_HOOKS_FLAGS_ARR[@]+"${POLICY_HOOKS_FLAGS_ARR[@]}"}
    ${POLICY_HOOKS_ENV_ARR[@]+"${POLICY_HOOKS_ENV_ARR[@]}"}
    ${NETWORK_POLICY_FLAGS_ARR[@]+"${NETWORK_POLICY_FLAGS_ARR[@]}"}
    ${NETWORK_POLICY_ENV_ARR[@]+"${NETWORK_POLICY_ENV_ARR[@]}"}
    ${NETWORK_POLICY_ENTRYPOINT_ARR[@]+"${NETWORK_POLICY_ENTRYPOINT_ARR[@]}"}
    ${AGENT_ENV_FLAGS_ARR[@]+"${AGENT_ENV_FLAGS_ARR[@]}"}
    ${EXTRA_FLAGS_ARR[@]+"${EXTRA_FLAGS_ARR[@]}"}
    "$AGENT_IMAGE"
  )

  AGENT_EXIT_CODE=0
  if [ -t 0 ]; then
    carranca_runtime_run "${run_args[@]}" || AGENT_EXIT_CODE=$?
  else
    # Run in background with preserved stdin so SIGTERM/SIGINT interrupts wait
    # immediately and runs the session cleanup trap in headless/CI mode.
    exec 7<&0
    carranca_runtime_run "${run_args[@]}" <&7 &
    local agent_run_pid=$!
    exec 7<&-
    wait "$agent_run_pid" || AGENT_EXIT_CODE=$?
  fi

  kill "$sup_pid" 2>/dev/null || true
  wait "$sup_pid" 2>/dev/null || true
  _CARRANCA_SUP_PID=""
}

# Post-agent checks: detect logger loss (exit 71) and timeout (exit 124).
# Reads and may override AGENT_EXIT_CODE.
# Globals: AGENT_EXIT_CODE, LOGGER_NAME, SESSION_ID, STATE_DIR
carranca_lifecycle_post_agent() {
  local host_timeout="false"
  local host_logger_lost="false"
  if [ -n "${STATE_DIR:-}" ] && [ -n "${SESSION_ID:-}" ]; then
    local host_timeout_marker="$STATE_DIR/.${SESSION_ID}.host-timeout"
    local host_logger_lost_marker="$STATE_DIR/.${SESSION_ID}.host-logger-lost"
    [ -f "$host_timeout_marker" ] && host_timeout="true"
    [ -f "$host_logger_lost_marker" ] && host_logger_lost="true"
    rm -f "$host_timeout_marker" "$host_logger_lost_marker"
  fi

  # Detect logger loss
  local logger_running
  logger_running="$(carranca_runtime_call inspect --format '{{.State.Running}}' "$LOGGER_NAME" 2>/dev/null || true)"
  if [ "$host_logger_lost" = "true" ] || [ "$logger_running" != "true" ]; then
    carranca_log error "Logger lost during session — fail closed (audit trail interrupted)"
    AGENT_EXIT_CODE=71  # EX_OSERR — audit trail lost
  fi

  if carranca_session_is_active "$SESSION_ID"; then
    carranca_log info "Stopping session..."
    carranca_session_stop "$SESSION_ID" "$STATE_DIR"
  fi
  # Prevent duplicate cleanup from trap handlers
  SESSION_CLEANED_UP=1

  # Give the logger time to flush remaining FIFO events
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
}

# Print session summary.
# Globals: SESSION_ID, STATE_DIR
carranca_lifecycle_print_summary() {
  local log_file="$STATE_DIR/$SESSION_ID.jsonl"
  echo ""
  if [ -f "$log_file" ]; then
    carranca_log ok "Session $SESSION_ID complete"
    echo ""
    carranca_session_print_summary "$log_file"
    echo ""
  else
    carranca_log warn "Session $SESSION_ID — no log file found"
  fi
}
