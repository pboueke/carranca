#!/usr/bin/env bash
# carranca run — start an agent session in a containerized runtime
# No compose layer — uses the selected container runtime directly for logger and agent.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib/common.sh"
source "$SCRIPT_DIR/lib/config.sh"
source "$SCRIPT_DIR/lib/identity.sh"
source "$SCRIPT_DIR/lib/log.sh"
source "$SCRIPT_DIR/lib/runtime.sh"
source "$SCRIPT_DIR/lib/session.sh"
source "$SCRIPT_DIR/lib/lifecycle.sh"
source "$SCRIPT_DIR/lib/env.sh"

CARRANCA_HOME="${CARRANCA_HOME:-$HOME/.local/share/carranca}"
STATE_BASE="${CARRANCA_STATE:-$HOME/.local/state/carranca}"

# --- Parse args ---

SELECTED_AGENT=""
TRUST_REPO_FLAGS="false"
CLI_TIMEOUT=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    help)
      echo "Usage: carranca run [--agent <name>] [--trust-repo-flags] [--timeout <seconds>]"
      echo "  Start an agent session in a containerized runtime."
      echo "  Requires .carranca.yml in the current directory."
      echo ""
      echo "Options:"
      echo "  --agent <name>       Run the named configured agent instead of the default first agent"
      echo "  --trust-repo-flags   Skip validation of runtime.extra_flags and runtime.logger_extra_flags"
      echo "  --timeout <seconds>  Maximum session duration (overrides policy.max_duration; minimum wins)"
      exit 0
      ;;
    -h|--help)
      echo "Usage: carranca run [--agent <name>] [--trust-repo-flags] [--timeout <seconds>]"
      echo "  Start an agent session in a containerized runtime."
      echo "  Requires .carranca.yml in the current directory."
      echo ""
      echo "Options:"
      echo "  --agent <name>       Run the named configured agent instead of the default first agent"
      echo "  --trust-repo-flags   Skip validation of runtime.extra_flags and runtime.logger_extra_flags"
      echo "  --timeout <seconds>  Maximum session duration (overrides policy.max_duration; minimum wins)"
      exit 0
      ;;
    --agent)
      shift
      [ "$#" -gt 0 ] || carranca_die "Missing value for --agent"
      SELECTED_AGENT="$1"
      ;;
    --trust-repo-flags)
      TRUST_REPO_FLAGS="true"
      ;;
    --timeout)
      shift
      [ "$#" -gt 0 ] || carranca_die "Missing value for --timeout"
      CLI_TIMEOUT="$1"
      [ "$CLI_TIMEOUT" -gt 0 ] 2>/dev/null || carranca_die "Invalid --timeout value '$CLI_TIMEOUT' — must be a positive integer (seconds)"
      ;;
    *)
      carranca_die "Unknown argument: $1"
      ;;
  esac
  shift
done

# --- Precondition checks ---

[ -f "$CARRANCA_CONFIG_FILE" ] || carranca_die "No $CARRANCA_CONFIG_FILE found. Run 'carranca init' first."
[ -f ".carranca/Containerfile" ] || carranca_die "No .carranca/Containerfile found. Run 'carranca init' to create one."
carranca_config_validate
carranca_log info "Config: $CARRANCA_CONFIG_FILE"
carranca_runtime_require

# Track security features that degrade in the current environment.
# Printed as a consolidated summary before the agent session starts.
DEGRADATION_WARNINGS=""

# --- Compute identifiers ---

REPO_ID="$(carranca_repo_id)"
REPO_NAME="$(carranca_repo_name)"
SESSION_ID="$(carranca_random_hex)"
STATE_DIR="$STATE_BASE/sessions/$REPO_ID"
WORKSPACE="$(realpath .)"
mkdir -p "$STATE_DIR"

# Empty directory used to overlay .carranca/ inside the agent container,
# hiding runtime policy config from the agent (bind mount over workspace subdir).
CARRANCA_EMPTY_DIR="$STATE_DIR/${SESSION_ID}.carranca-overlay"
mkdir -p "$CARRANCA_EMPTY_DIR"

HOST_UID="$(id -u)"
HOST_GID="$(id -g)"
HOST_GROUPS="$(id -G)"
AGENT_HOME="/home/carranca"

# --- Read config ---

SELECTED_AGENT_NAME="$(carranca_config_resolve_agent_name "$SELECTED_AGENT")" || \
  carranca_die "Configured agent not found in .carranca.yml: ${SELECTED_AGENT:-<default>}"
AGENT_COMMAND="$(carranca_config_agent_field "$SELECTED_AGENT_NAME" command)"
AGENT_ADAPTER="$(carranca_config_agent_driver_for "$SELECTED_AGENT_NAME")"
NETWORK="$(carranca_config_get_with_global runtime.network)"
[ -z "$NETWORK" ] && NETWORK="true"
NETWORK_MODE="$(carranca_config_network_mode)"
EXTRA_FLAGS="$(carranca_config_get_with_global runtime.extra_flags)"
LOGGER_EXTRA_FLAGS="$(carranca_config_get_with_global runtime.logger_extra_flags)"

# Validate extra flags against allowlist (D1 hardening)
if [ "$TRUST_REPO_FLAGS" != "true" ]; then
  if [ -n "$EXTRA_FLAGS" ]; then
    carranca_validate_extra_flags "runtime.extra_flags" "$EXTRA_FLAGS" || \
      carranca_die "Unsafe runtime flag in .carranca.yml — use --trust-repo-flags to override"
  fi
  if [ -n "$LOGGER_EXTRA_FLAGS" ]; then
    carranca_validate_extra_flags "runtime.logger_extra_flags" "$LOGGER_EXTRA_FLAGS" || \
      carranca_die "Unsafe runtime flag in .carranca.yml — use --trust-repo-flags to override"
  fi
else
  if [ -n "$EXTRA_FLAGS" ] || [ -n "$LOGGER_EXTRA_FLAGS" ]; then
    carranca_log warn "Skipping extra_flags validation (--trust-repo-flags)"
  fi
fi

EXTRA_FLAGS_ARR=()
if [ -n "$EXTRA_FLAGS" ]; then
  read -ra EXTRA_FLAGS_ARR <<< "$EXTRA_FLAGS"
fi
LOGGER_EXTRA_FLAGS_ARR=()
if [ -n "$LOGGER_EXTRA_FLAGS" ]; then
  read -ra LOGGER_EXTRA_FLAGS_ARR <<< "$LOGGER_EXTRA_FLAGS"
fi

RESOURCE_INTERVAL="$(carranca_config_get_with_global observability.resource_interval)"
SECRET_MONITORING="$(carranca_config_get_with_global observability.secret_monitoring)"

# Parse capability drop-all for the agent container (Phase 5.5)
CAP_DROP_ALL="$(carranca_config_get_with_global runtime.cap_drop_all)"
[ -z "$CAP_DROP_ALL" ] && CAP_DROP_ALL="true"

CAP_DROP_FLAGS_ARR=()
if [ "$CAP_DROP_ALL" = "true" ]; then
  CAP_DROP_FLAGS_ARR=(--cap-drop ALL)
fi

# Parse capability additions for the agent container
CAP_ADD_FLAGS_ARR=()
while IFS= read -r cap; do
  [ -z "$cap" ] && continue
  CAP_ADD_FLAGS_ARR+=(--cap-add "$cap")
done < <(carranca_config_get_list_with_global runtime.cap_add 2>/dev/null || true)

# Read-only root filesystem (Phase 5.4)
READ_ONLY="$(carranca_config_get_with_global runtime.read_only)"
[ -z "$READ_ONLY" ] && READ_ONLY="true"

READ_ONLY_FLAGS_ARR=()
if [ "$READ_ONLY" = "true" ]; then
  READ_ONLY_FLAGS_ARR=(--read-only --tmpfs /tmp --tmpfs /var/tmp --tmpfs /run)
fi

# Seccomp and AppArmor profiles (Phase 5.3)
SECCOMP_PROFILE="$(carranca_config_get_with_global runtime.seccomp_profile)"
[ -z "$SECCOMP_PROFILE" ] && SECCOMP_PROFILE="default"
APPARMOR_PROFILE="$(carranca_config_get_with_global runtime.apparmor_profile)"

carranca_seccomp_build_flags_array "$SECCOMP_PROFILE" "$CARRANCA_HOME"
APPARMOR_FLAGS_ARR=()
if [ "$(uname -s)" = "Linux" ]; then
  if [ -n "$APPARMOR_PROFILE" ] && [ "$APPARMOR_PROFILE" != "unconfined" ]; then
    APPARMOR_FLAGS_ARR=(--security-opt "apparmor=$APPARMOR_PROFILE")
  elif [ "$APPARMOR_PROFILE" = "unconfined" ]; then
    APPARMOR_FLAGS_ARR=(--security-opt apparmor=unconfined)
  fi
fi

EXECVE_TRACING="$(carranca_config_get_with_global observability.execve_tracing)"
NETWORK_LOGGING="$(carranca_config_get_with_global observability.network_logging)"
NETWORK_INTERVAL="$(carranca_config_get_with_global observability.network_interval)"
INDEPENDENT_OBSERVER="$(carranca_config_get_with_global observability.independent_observer)"

# --- Policy: resource limits (4.4) ---
RESOURCE_MEMORY="$(carranca_config_get_with_global policy.resource_limits.memory)"
RESOURCE_CPUS="$(carranca_config_get_with_global policy.resource_limits.cpus)"
RESOURCE_PIDS="$(carranca_config_get_with_global policy.resource_limits.pids)"

RESOURCE_LIMIT_FLAGS_ARR=()
if [ -n "$RESOURCE_MEMORY" ]; then
  RESOURCE_LIMIT_FLAGS_ARR+=(--memory "$RESOURCE_MEMORY")
fi
if [ -n "$RESOURCE_CPUS" ]; then
  RESOURCE_LIMIT_FLAGS_ARR+=(--cpus "$RESOURCE_CPUS")
fi
if [ -n "$RESOURCE_PIDS" ]; then
  RESOURCE_LIMIT_FLAGS_ARR+=(--pids-limit "$RESOURCE_PIDS")
fi

# --- Policy: time-boxed sessions (4.5) ---
MAX_DURATION="$(carranca_config_get_with_global policy.max_duration)"
# CLI --timeout overrides config; when both are set, the minimum wins.
if [ -n "$CLI_TIMEOUT" ]; then
  if [ -n "$MAX_DURATION" ] && [ "$MAX_DURATION" -gt 0 ] 2>/dev/null; then
    if [ "$CLI_TIMEOUT" -lt "$MAX_DURATION" ]; then
      MAX_DURATION="$CLI_TIMEOUT"
    fi
  else
    MAX_DURATION="$CLI_TIMEOUT"
  fi
fi

# --- Policy: filesystem access control (4.2) ---
ENFORCE_WATCHED_PATHS="$(carranca_config_get_with_global policy.filesystem.enforce_watched_paths)"
FILESYSTEM_RO_FLAGS_ARR=()
ENFORCED_PATHS=""
DEGRADED_GLOBS=""

if [ "$ENFORCE_WATCHED_PATHS" = "true" ]; then
  while IFS= read -r wp; do
    [ -z "$wp" ] && continue
    case "$wp" in
      \*.*)
        # Glob patterns cannot be bind-mounted; degrade gracefully
        if [ -z "$DEGRADED_GLOBS" ]; then
          DEGRADED_GLOBS="$wp"
        else
          DEGRADED_GLOBS="$DEGRADED_GLOBS,$wp"
        fi
        ;;
      */)
        # Directory: overlay bind mount as read-only
        if [ -d "$WORKSPACE/$wp" ]; then
          # D3: Resolve symlinks in watched paths (use -P for physical path, no symlink components)
          local_resolved="$(realpath -P "$WORKSPACE/$wp" 2>/dev/null || true)"
          if [ -z "$local_resolved" ]; then
            carranca_log warn "watched_paths: could not resolve '$wp' — skipping"
            continue
          fi
          if [ -L "$WORKSPACE/$wp" ]; then
            carranca_log info "watched_paths: '$wp' is a symlink -> $local_resolved"
          fi
          # Ensure resolved path is within the workspace
          case "$local_resolved" in
            "$WORKSPACE"/*)
              ;;
            "$WORKSPACE")
              ;;
            *)
              carranca_log warn "watched_paths: '$wp' resolves to '$local_resolved' which is outside the workspace — skipping"
              continue
              ;;
          esac
          FILESYSTEM_RO_FLAGS_ARR+=(-v "$local_resolved:/workspace/$wp:ro")
          if [ -z "$ENFORCED_PATHS" ]; then
            ENFORCED_PATHS="$wp"
          else
            ENFORCED_PATHS="$ENFORCED_PATHS,$wp"
          fi
        fi
        ;;
      *)
        # Specific file: overlay bind mount as read-only
        if [ -e "$WORKSPACE/$wp" ]; then
          # D3: Resolve symlinks in watched paths (use -P for physical path, no symlink components)
          local_resolved="$(realpath -P "$WORKSPACE/$wp" 2>/dev/null || true)"
          if [ -z "$local_resolved" ]; then
            carranca_log warn "watched_paths: could not resolve '$wp' — skipping"
            continue
          fi
          if [ -L "$WORKSPACE/$wp" ]; then
            carranca_log info "watched_paths: '$wp' is a symlink -> $local_resolved"
          fi
          # Ensure resolved path is within the workspace
          case "$local_resolved" in
            "$WORKSPACE"/*)
              ;;
            "$WORKSPACE")
              ;;
            *)
              carranca_log warn "watched_paths: '$wp' resolves to '$local_resolved' which is outside the workspace — skipping"
              continue
              ;;
          esac
          FILESYSTEM_RO_FLAGS_ARR+=(-v "$local_resolved:/workspace/$wp:ro")
          if [ -z "$ENFORCED_PATHS" ]; then
            ENFORCED_PATHS="$wp"
          else
            ENFORCED_PATHS="$ENFORCED_PATHS,$wp"
          fi
        fi
        ;;
    esac
  done < <(carranca_config_get_list watched_paths 2>/dev/null || true)

  if [ -n "$DEGRADED_GLOBS" ]; then
    carranca_log warn "Glob patterns cannot be enforced as read-only: $DEGRADED_GLOBS"
    carranca_log warn "Files matching these patterns remain writable by the agent."
    DEGRADATION_WARNINGS="${DEGRADATION_WARNINGS}  - filesystem: glob patterns not enforced ($DEGRADED_GLOBS)\n"
  fi
fi

# --- Policy: technical policy hooks (4.3) ---
DOCS_BEFORE_CODE="$(carranca_config_get_with_global policy.docs_before_code)"
TESTS_BEFORE_IMPL="$(carranca_config_get_with_global policy.tests_before_impl)"

POLICY_HOOKS="false"
POLICY_HOOKS_FLAGS_ARR=()
POLICY_HOOKS_ENV_ARR=()
if [ "$DOCS_BEFORE_CODE" = "warn" ] || [ "$DOCS_BEFORE_CODE" = "enforce" ] || \
   [ "$TESTS_BEFORE_IMPL" = "warn" ] || [ "$TESTS_BEFORE_IMPL" = "enforce" ]; then
  POLICY_HOOKS="true"
  POLICY_HOOKS_FLAGS_ARR=(-v "$CARRANCA_HOME/runtime/hooks:/carranca-hooks:ro")
  POLICY_HOOKS_ENV_ARR=(-e "POLICY_HOOKS=true" -e "POLICY_DOCS_BEFORE_CODE=${DOCS_BEFORE_CODE:-off}" -e "POLICY_TESTS_BEFORE_IMPL=${TESTS_BEFORE_IMPL:-off}")
fi

# --- Policy: fine-grained network policies (4.1) ---
NETWORK_POLICY_FLAGS_ARR=()
NETWORK_POLICY_ENV_ARR=()
NETWORK_POLICY_ENTRYPOINT_ARR=()

if [ "$NETWORK_MODE" = "filtered" ]; then
  # Resolve DNS for allow-list entries and build iptables rules
  NETWORK_POLICY_RULES=""
  while IFS= read -r entry; do
    [ -z "$entry" ] && continue
    carranca_network_parse_allow_entry "$entry"
    local_host="$CARRANCA_NET_HOST"
    local_port="$CARRANCA_NET_PORT"

    if [ "$CARRANCA_NET_IS_IPV6" = "true" ]; then
      # Literal IPv6 bracket entry [addr]:port — skip DNS lookup
      resolved_ips="$local_host"
    else
      # Resolve hostname to all addresses (IPv4 and IPv6).
      # IPv6 addresses are serialized in bracket notation: [addr]:port (RFC 3986)
      all_ips="$(getent ahosts "$local_host" 2>/dev/null | awk '{print $1}' | sort -u || true)"
      resolved_ips=""
      while IFS= read -r ip; do
        [ -z "$ip" ] && continue
        case "$ip" in
          *:*) resolved_ips="${resolved_ips:+$resolved_ips$'\n'}[$ip]" ;;  # Bracket IPv6
          *)   resolved_ips="${resolved_ips:+$resolved_ips$'\n'}$ip" ;;
        esac
      done <<< "$all_ips"

      if [ -z "$resolved_ips" ]; then
        carranca_log warn "Network policy: could not resolve $local_host — skipping"
        continue
      fi
    fi

    while IFS= read -r ip; do
      [ -z "$ip" ] && continue
      local_rule="$ip:$local_port"
      if [ -z "$NETWORK_POLICY_RULES" ]; then
        NETWORK_POLICY_RULES="$local_rule"
      else
        NETWORK_POLICY_RULES="$NETWORK_POLICY_RULES,$local_rule"
      fi
    done <<< "$resolved_ips"
  done < <(carranca_config_get_list runtime.network.allow 2>/dev/null || true)

  if [ -n "$NETWORK_POLICY_RULES" ]; then
    # NET_ADMIN for iptables; SETUID+SETGID for privilege drop after iptables setup
    NETWORK_POLICY_FLAGS_ARR=(--cap-add NET_ADMIN --cap-add SETUID --cap-add SETGID -v "$CARRANCA_HOME/runtime/network-setup.sh:/usr/local/bin/network-setup.sh:ro")
    NETWORK_POLICY_ENV_ARR=(-e "NETWORK_POLICY_RULES=$NETWORK_POLICY_RULES" -e "NETWORK_POLICY_USER=$HOST_UID:$HOST_GID")
    NETWORK_POLICY_ENTRYPOINT_ARR=(--entrypoint /usr/local/bin/network-setup.sh)
    carranca_log info "Network policy: filtered (${NETWORK_POLICY_RULES})"
  else
    carranca_log warn "Network policy: no resolvable allow-list entries — falling back to full deny"
    NETWORK="false"
  fi
fi

CONTAINER_RUNTIME="$(carranca_runtime_cmd)"
LOGGER_CAP_FLAGS_ARR=()
_logger_cap_raw="$(carranca_runtime_logger_cap_flags)"
if [ -n "$_logger_cap_raw" ]; then
  read -ra LOGGER_CAP_FLAGS_ARR <<< "$_logger_cap_raw"
fi
AGENT_IDENTITY_FLAGS_ARR=()
_agent_id_raw="$(carranca_runtime_agent_identity_flags "$HOST_UID" "$HOST_GID")"
if [ -n "$_agent_id_raw" ]; then
  read -ra AGENT_IDENTITY_FLAGS_ARR <<< "$_agent_id_raw"
fi

# Degrade network policy for rootless Podman (cannot run iptables)
if [ "${#NETWORK_POLICY_FLAGS_ARR[@]}" -gt 0 ] && \
   [ "$CONTAINER_RUNTIME" = "podman" ] && carranca_runtime_is_rootless "$CONTAINER_RUNTIME"; then
  carranca_log warn "Network policy: rootless Podman cannot enforce allow-list — falling back to --network=none"
  DEGRADATION_WARNINGS="${DEGRADATION_WARNINGS}  - network: filtered -> none (rootless Podman cannot apply iptables)\n"
  NETWORK="false"
  NETWORK_MODE="none"
  NETWORK_POLICY_RULES=""
  NETWORK_POLICY_FLAGS_ARR=()
  NETWORK_POLICY_ENV_ARR=()
  NETWORK_POLICY_ENTRYPOINT_ARR=()
fi

# --- Volume config ---

CACHE_ENABLED="$(carranca_config_get_with_global volumes.cache)"
[ -z "$CACHE_ENABLED" ] && CACHE_ENABLED="true"

CACHE_VOLUME="carranca-cache-${REPO_ID}"
CACHE_DIR="$STATE_BASE/cache/$REPO_ID"

# Parse custom volume mounts
CUSTOM_VOLUME_FLAGS_ARR=()
while IFS= read -r mount; do
  [ -z "$mount" ] && continue
  # Expand ~ to $HOME in host path
  mount="${mount/#\~/$HOME}"
  CUSTOM_VOLUME_FLAGS_ARR+=(-v "$mount")
done < <(carranca_config_get_list_with_global volumes.extra 2>/dev/null || true)

# Build watched_paths env for the logger
WATCHED_PATHS_ENV=""
while IFS= read -r wp; do
  [ -z "$wp" ] && continue
  if [ -z "$WATCHED_PATHS_ENV" ]; then
    WATCHED_PATHS_ENV="$wp"
  else
    WATCHED_PATHS_ENV="$WATCHED_PATHS_ENV:$wp"
  fi
done < <(carranca_config_get_list watched_paths 2>/dev/null || true)

# --- Environment variables for agent ---

AGENT_ENV_FLAGS_ARR=()
if carranca_env_validate; then
  carranca_env_build_flags_array
  if [ "${#CARRANCA_ENV_FLAGS_ARR[@]}" -gt 0 ]; then
    AGENT_ENV_FLAGS_ARR=("${CARRANCA_ENV_FLAGS_ARR[@]}")
    local_env_count=$(( ${#CARRANCA_ENV_FLAGS_ARR[@]} / 2 ))
    carranca_log info "Environment: ${local_env_count} variable(s) configured"
  fi
fi

# --- Naming ---

PREFIX="$(carranca_session_prefix "$SESSION_ID")"
LOGGER_NAME="$(carranca_session_logger_name "$SESSION_ID")"
AGENT_CONTAINER_NAME="$(carranca_session_agent_name "$SESSION_ID")"
FIFO_VOLUME="$(carranca_session_fifo_volume "$SESSION_ID")"
LOGGER_IMAGE="$(carranca_session_logger_image "$SESSION_ID")"
AGENT_IMAGE="$(carranca_session_agent_image "$SESSION_ID")"
OBSERVER_NAME="$(carranca_session_observer_name "$SESSION_ID")"

carranca_log info "Starting carranca session $SESSION_ID"
carranca_log info "Repo: $REPO_NAME ($REPO_ID)"
carranca_log info "Runtime: $CONTAINER_RUNTIME"
carranca_log info "Log: $STATE_DIR/$SESSION_ID.jsonl"

# --- Create persistent cache (survives across sessions) ---
#
# Agents store auth, config, and session data in their home directory
# (e.g. ~/.claude/, ~/.codex/). We persist the container home across runs so agents
# don't lose credentials or context between sessions.

CACHE_FLAGS_ARR=()
if [ "$CACHE_ENABLED" = "true" ]; then
  mkdir -p "$CACHE_DIR/home"
  # Detect cache files with wrong ownership (e.g. created by Docker, now using
  # rootless Podman). These appear as nobody-owned inside --userns keep-id and
  # the agent cannot read or write credentials, config, etc.
  _misowned="$(find "$CACHE_DIR/home" -maxdepth 1 -not -user "$HOST_UID" -print -quit 2>/dev/null || true)"
  if [ -n "$_misowned" ]; then
    if chown -R "$HOST_UID:$HOST_GID" "$CACHE_DIR/home" 2>/dev/null; then
      carranca_log info "Fixed cache ownership for current runtime"
    else
      carranca_log warn "Cache has files owned by a different runtime (e.g. Docker)."
      carranca_log warn "The agent may not be able to persist credentials or config."
      carranca_log warn "To fix: sudo chown -R \$(id -u):\$(id -g) $CACHE_DIR/home"
      carranca_log warn "Or to reset: rm -rf $CACHE_DIR/home && mkdir -p $CACHE_DIR/home"
    fi
  fi
  CACHE_FLAGS_ARR=(-v "$CACHE_DIR/home:$AGENT_HOME")
  carranca_log info "Cache: $CACHE_DIR"
fi

# When read-only root FS is on and cache is off, agent home needs a writable tmpfs
if [ "$READ_ONLY" = "true" ] && [ "$CACHE_ENABLED" != "true" ]; then
  READ_ONLY_FLAGS_ARR+=(--tmpfs "$AGENT_HOME")
fi

EXTRA_GROUP_FLAGS_ARR=()
for gid in $HOST_GROUPS; do
  [ "$gid" = "$HOST_GID" ] && continue
  EXTRA_GROUP_FLAGS_ARR+=(--group-add "$gid")
done

SKILL_MOUNT_FLAGS_ARR=()
if [ -d "$WORKSPACE/.carranca/skills/carranca" ]; then
  SKILL_MOUNT_FLAGS_ARR+=(-v "$WORKSPACE/.carranca/skills/carranca:/carranca-skills:ro")
fi
if [ -d "$WORKSPACE/.carranca/skills/user" ]; then
  SKILL_MOUNT_FLAGS_ARR+=(-v "$WORKSPACE/.carranca/skills/user:/user-skills:ro")
fi

# When independent observer is active, the agent gets its own PID namespace
# and the logger doesn't need SYS_PTRACE (observer handles tracing).
PID_NS_FLAGS_ARR=()
PTRACE_CAP_FLAGS_ARR=()
if [ "$INDEPENDENT_OBSERVER" = "true" ]; then
  # Agent gets default PID namespace — no sharing with logger
  : # PID_NS_FLAGS_ARR stays empty
else
  if [ "$EXECVE_TRACING" = "true" ] || [ "$NETWORK_LOGGING" = "true" ]; then
    PID_NS_FLAGS_ARR=("--pid=container:$LOGGER_NAME")
  fi
  if [ "$EXECVE_TRACING" = "true" ]; then
    PTRACE_CAP_FLAGS_ARR=(--cap-add SYS_PTRACE)
  fi
fi

SECRETMON_CAP_FLAGS_ARR=()
if [ "${SECRET_MONITORING:-}" = "true" ]; then
  SECRETMON_CAP_FLAGS_ARR=(--cap-add SYS_ADMIN)
fi

NETWORK_FLAGS_ARR=()
if [ "$NETWORK" = "false" ]; then
  NETWORK_FLAGS_ARR=(--network=none)
fi

# --- Cleanup handler ---

SESSION_CLEANED_UP=0

_cleanup() {
  if [ "$SESSION_CLEANED_UP" -eq 1 ]; then
    return
  fi
  SESSION_CLEANED_UP=1
  if [ -n "${_CARRANCA_SUP_PID:-}" ]; then
    kill "$_CARRANCA_SUP_PID" 2>/dev/null || true
  fi
  carranca_log info "Stopping session..."
  carranca_session_stop "$SESSION_ID" "$STATE_DIR"
  if declare -F carranca_workspace_cleanup >/dev/null 2>&1; then
    carranca_workspace_cleanup 2>/dev/null || true
  fi
}
trap _cleanup SIGINT SIGTERM EXIT

if [ -n "$DEGRADATION_WARNINGS" ]; then
  carranca_log warn "Security features degraded in current runtime:"
  printf '%b' "$DEGRADATION_WARNINGS" >&2
fi

# --- Multi-agent orchestration (Phase 6.2) ---
# If orchestration config exists and multiple agents are configured,
# delegate to the orchestrator instead of single-agent mode.

ORCH_MODE_CONFIG="$(carranca_config_get orchestration.mode 2>/dev/null || true)"
AGENT_COUNT="$(carranca_config_agent_count)"

if [ -n "$ORCH_MODE_CONFIG" ] && [ "$AGENT_COUNT" -ge 2 ]; then
  source "$SCRIPT_DIR/lib/orchestrator.sh"
  carranca_log info "Orchestration: $ORCH_MODE_CONFIG ($AGENT_COUNT agents)"

  ORCH_EXIT=0
  carranca_orchestrate_session || ORCH_EXIT=$?
  carranca_workspace_cleanup 2>/dev/null || true
  exit "$ORCH_EXIT"
fi

carranca_log info "Agent: $SELECTED_AGENT_NAME ($AGENT_COMMAND)"

# --- Build images and create FIFO ---

carranca_lifecycle_build_images
carranca_lifecycle_create_fifo

# --- Start logger, wait for FIFO, start observer ---

carranca_lifecycle_start_logger
carranca_lifecycle_wait_fifo
carranca_lifecycle_start_observer

# --- Run agent interactively ---

carranca_log ok "Agent ready — entering interactive session"
echo ""

# Resolve agent container ID in background for resource sampler cgroup lookup
carranca_lifecycle_resolve_agent_id &

carranca_lifecycle_run_agent

# --- Post-agent checks and summary ---

carranca_lifecycle_post_agent
carranca_lifecycle_print_summary

exit "$AGENT_EXIT_CODE"
