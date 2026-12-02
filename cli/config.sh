#!/usr/bin/env bash
# carranca config — inspect the workspace and propose .carranca updates
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib/common.sh"
source "$SCRIPT_DIR/lib/config.sh"
source "$SCRIPT_DIR/lib/identity.sh"
source "$SCRIPT_DIR/lib/runtime.sh"
source "$SCRIPT_DIR/lib/env.sh"

CARRANCA_HOME="${CARRANCA_HOME:-$HOME/.local/share/carranca}"
STATE_BASE="${CARRANCA_STATE:-$HOME/.local/state/carranca}"

SKIP_CONFIRMATION=false
SELECTED_AGENT=""
USER_PROMPT=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    help)
      echo "Usage: carranca config [--agent <name>] [--prompt <text>] [--dangerously-skip-confirmation]"
      echo ""
      echo "  Inspect the current workspace and propose updates to .carranca.yml"
      echo "  and .carranca/Containerfile so the container has the repo's dev tools."
      echo ""
      echo "Options:"
      echo "  --agent <name>                    Use the named configured agent instead of the default first agent"
      echo "  --prompt <text>                   Pass a free-form request to the config agent"
      echo "  --dangerously-skip-confirmation  Apply proposed changes without prompting"
      exit 0
      ;;
    --agent)
      shift
      [ "$#" -gt 0 ] || carranca_die "Missing value for --agent"
      SELECTED_AGENT="$1"
      ;;
    --prompt)
      shift
      [ "$#" -gt 0 ] || carranca_die "Missing value for --prompt"
      USER_PROMPT="$1"
      ;;
    --dangerously-skip-confirmation)
      SKIP_CONFIRMATION=true
      ;;
    -h|--help)
      echo "Usage: carranca config [--agent <name>] [--prompt <text>] [--dangerously-skip-confirmation]"
      echo ""
      echo "  Inspect the current workspace and propose updates to .carranca.yml"
      echo "  and .carranca/Containerfile so the container has the repo's dev tools."
      echo ""
      echo "Options:"
      echo "  --agent <name>                    Use the named configured agent instead of the default first agent"
      echo "  --prompt <text>                   Pass a free-form request to the config agent"
      echo "  --dangerously-skip-confirmation  Apply proposed changes without prompting"
      exit 0
      ;;
    *)
      carranca_die "Unknown argument: $1"
      ;;
  esac
  shift
done

[ -f "$CARRANCA_CONFIG_FILE" ] || carranca_die "No $CARRANCA_CONFIG_FILE found. Run 'carranca init' first."
[ -f ".carranca/Containerfile" ] || carranca_die "No .carranca/Containerfile found. Run 'carranca init' first."
carranca_config_validate
carranca_runtime_require

REPO_ID="$(carranca_repo_id)"
REPO_NAME="$(carranca_repo_name)"
SESSION_ID="$(carranca_random_hex)"
WORKSPACE="$(realpath .)"
CONFIG_STATE_DIR="$STATE_BASE/config/$REPO_ID/$SESSION_ID"
PROPOSAL_DIR="$CONFIG_STATE_DIR/proposal"
AUDIT_LOG="$STATE_BASE/config/$REPO_ID/history.jsonl"
CONFIG_IMAGE="carranca-config-${SESSION_ID}"
PROMPT_FILE="$CONFIG_STATE_DIR/prompt.txt"
AGENT_NAME="$(carranca_config_resolve_agent_name "$SELECTED_AGENT")" || \
  carranca_die "Configured agent not found in $CARRANCA_CONFIG_FILE: ${SELECTED_AGENT:-<default>}"
AGENT_COMMAND="$(carranca_config_agent_field "$AGENT_NAME" command)"
AGENT_ADAPTER="$(carranca_config_agent_field "$AGENT_NAME" adapter)"
AGENT_DRIVER="$(carranca_config_agent_driver_for "$AGENT_NAME")"
CONTAINER_RUNTIME="$(carranca_runtime_cmd)"
HOST_UID="$(id -u)"
HOST_GID="$(id -g)"
HOST_GROUPS="$(id -G)"
AGENT_HOME="/home/carranca"
AGENT_IDENTITY_FLAGS_ARR=()
_agent_id_raw="$(carranca_runtime_agent_identity_flags "$HOST_UID" "$HOST_GID")"
if [ -n "$_agent_id_raw" ]; then
  read -ra AGENT_IDENTITY_FLAGS_ARR <<< "$_agent_id_raw"
fi
NETWORK_MODE="$(carranca_config_network_mode)"
CACHE_ENABLED="$(carranca_config_get_with_global volumes.cache)"
CACHE_DIR="$STATE_BASE/cache/$REPO_ID"
USER_SKILLS_DIR="$CONFIG_STATE_DIR/user-skills"
CARRANCA_SKILLS_DIR="$CARRANCA_HOME/skills"

mkdir -p "$PROPOSAL_DIR"
mkdir -p "$USER_SKILLS_DIR"
mkdir -p "$(dirname "$AUDIT_LOG")"

trap 'carranca_runtime_rmi "$CONFIG_IMAGE" 2>/dev/null || true' EXIT

carranca_log info "Inspecting workspace for carranca config updates"
carranca_log info "Repo: $REPO_NAME ($REPO_ID)"
carranca_log info "Proposal dir: $PROPOSAL_DIR"
carranca_log info "Runtime: $CONTAINER_RUNTIME"
carranca_log info "Config agent: $AGENT_NAME"
carranca_log info "Config agent driver: ${AGENT_ADAPTER:-default} -> $AGENT_DRIVER"

[ -z "$CACHE_ENABLED" ] && CACHE_ENABLED="true"

CACHE_FLAGS_ARR=()
if [ "$CACHE_ENABLED" = "true" ]; then
  mkdir -p "$CACHE_DIR/home"
  _misowned="$(find "$CACHE_DIR/home" -maxdepth 1 -not -user "$HOST_UID" -print -quit 2>/dev/null || true)"
  if [ -n "$_misowned" ]; then
    if ! chown -R "$HOST_UID:$HOST_GID" "$CACHE_DIR/home" 2>/dev/null; then
      carranca_log warn "Cache has files owned by a different runtime (e.g. Docker)."
      carranca_log warn "To fix: sudo chown -R \$(id -u):\$(id -g) $CACHE_DIR/home"
      carranca_log warn "Or to reset: rm -rf $CACHE_DIR/home && mkdir -p $CACHE_DIR/home"
    fi
  fi
  CACHE_FLAGS_ARR=(-v "$CACHE_DIR/home:$AGENT_HOME")
fi

EXTRA_GROUP_FLAGS_ARR=()
for gid in $HOST_GROUPS; do
  [ "$gid" = "$HOST_GID" ] && continue
  EXTRA_GROUP_FLAGS_ARR+=(--group-add "$gid")
done

# Parse capability additions for the agent container
CAP_ADD_FLAGS_ARR=()
while IFS= read -r cap; do
  [ -z "$cap" ] && continue
  CAP_ADD_FLAGS_ARR+=(--cap-add "$cap")
done < <(carranca_config_get_list_with_global runtime.cap_add 2>/dev/null || true)

# --- Hardening flags (match carranca run sandbox) ---

# Capability drop (Phase 5.5)
CAP_DROP_ALL="$(carranca_config_get_with_global runtime.cap_drop_all)"
if [ -z "$CAP_DROP_ALL" ]; then CAP_DROP_ALL="true"; fi
CAP_DROP_FLAGS_ARR=()
if [ "$CAP_DROP_ALL" = "true" ]; then
  CAP_DROP_FLAGS_ARR=(--cap-drop ALL)
fi

# Read-only root filesystem (Phase 5.4)
READ_ONLY="$(carranca_config_get_with_global runtime.read_only)"
if [ -z "$READ_ONLY" ]; then READ_ONLY="true"; fi
READ_ONLY_FLAGS_ARR=()
if [ "$READ_ONLY" = "true" ]; then
  READ_ONLY_FLAGS_ARR=(--read-only --tmpfs /tmp --tmpfs /var/tmp --tmpfs /run)
  if [ "$CACHE_ENABLED" != "true" ]; then
    READ_ONLY_FLAGS_ARR+=(--tmpfs "$AGENT_HOME")
  fi
fi

# Seccomp and AppArmor profiles (Phase 5.3)
SECCOMP_PROFILE="$(carranca_config_get_with_global runtime.seccomp_profile)"
if [ -z "$SECCOMP_PROFILE" ]; then SECCOMP_PROFILE="default"; fi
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

NETWORK_FLAGS_ARR=()
case "$NETWORK_MODE" in
  none)
    NETWORK_FLAGS_ARR=(--network=none)
    ;;
  filtered)
    carranca_log warn "Network policy: filtered mode not supported in carranca config — using --network=none"
    NETWORK_FLAGS_ARR=(--network=none)
    ;;
esac

# --- Environment variables for config agent ---

AGENT_ENV_FLAGS_ARR=()
if carranca_env_validate; then
  carranca_env_build_flags_array
  if [ "${#CARRANCA_ENV_FLAGS_ARR[@]}" -gt 0 ]; then
    AGENT_ENV_FLAGS_ARR=("${CARRANCA_ENV_FLAGS_ARR[@]}")
  fi
fi

USER_SKILLS_MOUNT="$USER_SKILLS_DIR"
if [ -d "$WORKSPACE/.carranca/skills/user" ]; then
  USER_SKILLS_MOUNT="$WORKSPACE/.carranca/skills/user"
fi

TTY_FLAGS_ARR=(-i)
if [ -t 0 ]; then
  TTY_FLAGS_ARR=(-it)
fi

cat > "$PROMPT_FILE" <<'EOF'
You are the carranca-bound configuration agent.

Mandatory instruction:
- Read and follow `/carranca-skills/confiskill/SKILL.md`.
- Also inspect any user-provided skills mounted under `/user-skills/`.

Task:
- Review the workspace at `/workspace`.
- Propose updates for `/workspace/.carranca.yml` and `/workspace/.carranca/Containerfile`.
- Do not modify `/workspace` directly.
- Write complete proposed files to:
  - `/proposal/.carranca.yml`
  - `/proposal/Containerfile`
- Write a concise explanation of the proposed changes to `/proposal/rationale.txt`.
- Write a short detected stack summary to `/proposal/detected-stack.txt`.

Constraints:
- Only propose changes to `.carranca.yml` and `.carranca/Containerfile`.
- Preserve the shell-wrapper contract in the Containerfile.
- If no changes are needed, still copy the current files into `/proposal` and explain why.
EOF

{
  echo ""
  echo "Execution context:"
  echo "- Selected config agent name: $AGENT_NAME"
  echo "- Selected config agent adapter: ${AGENT_ADAPTER:-default}"
  echo "- Selected config agent command: $AGENT_COMMAND"
} >> "$PROMPT_FILE"

if [ -n "$USER_PROMPT" ]; then
  {
    echo ""
    echo "Operator request:"
    echo "- $USER_PROMPT"
  } >> "$PROMPT_FILE"
fi

# --- Redact policy-sensitive fields from .carranca.yml ---
# Allowlist approach: extract only the top-level sections the config agent needs
# (agents, runtime, volumes). Everything else (policy, watched_paths,
# observability, orchestration, and any future sections) is excluded by default.
# Within runtime, network allow-list details are stripped to prevent the agent
# from learning firewall rules.
REDACTED_CONFIG="$CONFIG_STATE_DIR/redacted-carranca.yml"
awk '
  # Track which top-level section we are in
  /^[a-zA-Z]/ {
    section = $0
    sub(/:.*/, "", section)
  }

  # Allowed top-level sections: agents, runtime, volumes
  /^agents:/ { allowed = 1 }
  /^runtime:/ { allowed = 1 }
  /^volumes:/ { allowed = 1 }

  # Disallowed top-level sections (explicit + catch-all for unknown)
  /^policy:/ { allowed = 0 }
  /^watched_paths:/ { allowed = 0 }
  /^observability:/ { allowed = 0 }
  /^orchestration:/ { allowed = 0 }

  # Any unrecognized top-level key: deny by default
  /^[a-zA-Z]/ && !/^(agents|runtime|volumes|policy|watched_paths|observability|orchestration):/ { allowed = 0 }

  # Within runtime: strip network allow-list details (agent should not see firewall rules)
  allowed && section == "runtime" && /^[ \t]+network:/ { in_network_block = 1 }
  allowed && section == "runtime" && in_network_block && /^[ \t]+(default|allow):/ { next }
  allowed && section == "runtime" && in_network_block && /^[ \t]+- / { next }
  allowed && section == "runtime" && /^  [a-zA-Z]/ && !/^[ \t]+network/ { in_network_block = 0 }

  allowed { print }
' "$CARRANCA_CONFIG_FILE" > "$REDACTED_CONFIG"

carranca_log info "Building agent image..."
carranca_runtime_build -q -t "$CONFIG_IMAGE" -f ".carranca/Containerfile" ".carranca" >/dev/null

carranca_log info "Generating proposal with the bound agent and confiskill..."
carranca_runtime_run "${TTY_FLAGS_ARR[@]}" --rm \
  --name "carranca-config-${SESSION_ID}" \
  ${AGENT_IDENTITY_FLAGS_ARR[@]+"${AGENT_IDENTITY_FLAGS_ARR[@]}"} \
  -v "$WORKSPACE:/workspace:ro" \
  -v "$REDACTED_CONFIG:/workspace/.carranca.yml:ro" \
  -v "$PROPOSAL_DIR:/proposal:rw" \
  -v "$PROMPT_FILE:/carranca-config/prompt.txt:ro" \
  -v "$CARRANCA_SKILLS_DIR:/carranca-skills:ro" \
  -v "$USER_SKILLS_MOUNT:/user-skills:ro" \
  -v "$CARRANCA_HOME/runtime/config-runner.sh:/tmp/carranca-config-runner.sh:ro" \
  -e "HOME=$AGENT_HOME" \
  -e "USER=carranca" \
  ${CACHE_FLAGS_ARR[@]+"${CACHE_FLAGS_ARR[@]}"} \
  ${EXTRA_GROUP_FLAGS_ARR[@]+"${EXTRA_GROUP_FLAGS_ARR[@]}"} \
  ${CAP_DROP_FLAGS_ARR[@]+"${CAP_DROP_FLAGS_ARR[@]}"} \
  ${CAP_ADD_FLAGS_ARR[@]+"${CAP_ADD_FLAGS_ARR[@]}"} \
  ${READ_ONLY_FLAGS_ARR[@]+"${READ_ONLY_FLAGS_ARR[@]}"} \
  ${SECCOMP_FLAGS_ARR[@]+"${SECCOMP_FLAGS_ARR[@]}"} \
  ${APPARMOR_FLAGS_ARR[@]+"${APPARMOR_FLAGS_ARR[@]}"} \
  ${AGENT_ENV_FLAGS_ARR[@]+"${AGENT_ENV_FLAGS_ARR[@]}"} \
  -e "CARRANCA_AGENT_COMMAND=$AGENT_COMMAND" \
  -e "CARRANCA_AGENT_DRIVER=$AGENT_DRIVER" \
  -e "CARRANCA_CONFIG_PROMPT_FILE=/carranca-config/prompt.txt" \
  ${NETWORK_FLAGS_ARR[@]+"${NETWORK_FLAGS_ARR[@]}"} \
  --entrypoint /bin/bash \
  "$CONFIG_IMAGE" /tmp/carranca-config-runner.sh

[ -f "$PROPOSAL_DIR/.carranca.yml" ] || carranca_die "Configurator did not produce a proposed .carranca.yml"
[ -f "$PROPOSAL_DIR/Containerfile" ] || carranca_die "Configurator did not produce a proposed Containerfile"
[ -f "$PROPOSAL_DIR/rationale.txt" ] || carranca_die "Configurator did not produce a rationale"
[ -f "$PROPOSAL_DIR/detected-stack.txt" ] || carranca_die "Configurator did not produce a detected stack summary"

MERGED_CONFIG="$CONFIG_STATE_DIR/merged-carranca.yml"
carranca_config_merge_proposal "$CARRANCA_CONFIG_FILE" "$PROPOSAL_DIR/.carranca.yml" "$MERGED_CONFIG" || \
  carranca_die "Failed to merge proposed config with $CARRANCA_CONFIG_FILE"

carranca_config_validate "$MERGED_CONFIG" >/dev/null
grep -q 'COPY lib/json.sh /usr/local/bin/lib/json.sh' "$PROPOSAL_DIR/Containerfile" || \
  carranca_die "Proposed Containerfile is invalid: missing lib/json.sh copy step"
grep -q 'COPY shell-wrapper.sh /usr/local/bin/shell-wrapper.sh' "$PROPOSAL_DIR/Containerfile" || \
  carranca_die "Proposed Containerfile is invalid: missing shell-wrapper copy step"
grep -q 'ENTRYPOINT \["/usr/local/bin/shell-wrapper.sh"\]' "$PROPOSAL_DIR/Containerfile" || \
  carranca_die "Proposed Containerfile is invalid: missing shell-wrapper entrypoint"

CONFIG_DIFF="$(diff -u "$CARRANCA_CONFIG_FILE" "$MERGED_CONFIG" || true)"
CONTAINER_DIFF="$(diff -u .carranca/Containerfile "$PROPOSAL_DIR/Containerfile" || true)"

echo ""
echo "Detected workspace profile:"
cat "$PROPOSAL_DIR/detected-stack.txt"
echo ""
echo "Rationale:"
cat "$PROPOSAL_DIR/rationale.txt"

if [ -z "$CONFIG_DIFF$CONTAINER_DIFF" ]; then
  echo ""
  carranca_log ok "No configuration changes proposed."
  printf '{"type":"config_event","event":"no_changes","ts":"%s","repo_id":"%s","session_id":"%s"}\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)" "$REPO_ID" "$SESSION_ID" >> "$AUDIT_LOG"
  exit 0
fi

echo ""
echo "Proposed changes:"
if [ -n "$CONFIG_DIFF" ]; then
  echo "$CONFIG_DIFF"
fi
if [ -n "$CONTAINER_DIFF" ]; then
  echo "$CONTAINER_DIFF"
fi

if [ "$SKIP_CONFIRMATION" = true ]; then
  carranca_log warn "WARNING: applying configurator-generated changes without user confirmation (--dangerously-skip-confirmation)"
  printf '{"type":"config_event","event":"confirmation_bypassed","ts":"%s","repo_id":"%s","session_id":"%s"}\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)" "$REPO_ID" "$SESSION_ID" >> "$AUDIT_LOG"
else
  echo ""
  printf 'Apply these changes? [y/N] '
  read -r reply
  case "$reply" in
    y|Y|yes|YES)
      ;;
    *)
      carranca_log info "No changes applied."
      printf '{"type":"config_event","event":"proposal_rejected","ts":"%s","repo_id":"%s","session_id":"%s"}\n' \
        "$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)" "$REPO_ID" "$SESSION_ID" >> "$AUDIT_LOG"
      exit 0
      ;;
  esac
fi

cp "$MERGED_CONFIG" "$CARRANCA_CONFIG_FILE"
cp "$PROPOSAL_DIR/Containerfile" ".carranca/Containerfile"

carranca_log ok "Applied configurator proposal."
printf '{"type":"config_event","event":"applied","ts":"%s","repo_id":"%s","session_id":"%s"}\n' \
  "$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)" "$REPO_ID" "$SESSION_ID" >> "$AUDIT_LOG"
