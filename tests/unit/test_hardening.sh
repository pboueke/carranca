#!/usr/bin/env bash
# Unit tests for hardening fixes — seccomp CLI flags, array flag passing,
# config sandbox & redaction, extra_flags enforcement, and base image digest pinning.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$TEST_DIR/../lib/assert.sh"
source "$SCRIPT_DIR/cli/lib/common.sh"
source "$SCRIPT_DIR/cli/lib/config.sh"
source "$SCRIPT_DIR/cli/lib/runtime.sh"
source "$SCRIPT_DIR/cli/lib/lifecycle.sh"

suite_header "test_hardening.sh"

TMPDIR="$(mktemp -d)"

# --- Test seccomp CLI flag generation (carranca_seccomp_build_flags_array) ---

echo ""
echo "--- seccomp CLI flags ---"

if [ "$(uname -s)" = "Linux" ]; then
  carranca_seccomp_build_flags_array "default" "$SCRIPT_DIR"
  assert_eq "seccomp default leaves SECCOMP_FLAGS_ARR empty" "0" "${#SECCOMP_FLAGS_ARR[@]}"

  carranca_seccomp_build_flags_array "strict" "$SCRIPT_DIR"
  assert_eq "seccomp strict sets 2 args" "2" "${#SECCOMP_FLAGS_ARR[@]}"
  assert_eq "seccomp strict arg 0" "--security-opt" "${SECCOMP_FLAGS_ARR[0]}"
  assert_eq "seccomp strict arg 1" "seccomp=$SCRIPT_DIR/runtime/security/seccomp-strict.json" "${SECCOMP_FLAGS_ARR[1]}"

  rc=0
  (carranca_seccomp_build_flags_array "strict" "$TMPDIR/missing-carranca-home" 2>/dev/null) || rc=$?
  assert_eq "seccomp strict dies when profile missing" "1" "$rc"

  carranca_seccomp_build_flags_array "unconfined" "$SCRIPT_DIR"
  assert_eq "seccomp unconfined sets 2 args" "2" "${#SECCOMP_FLAGS_ARR[@]}"
  assert_eq "seccomp unconfined arg 1" "seccomp=unconfined" "${SECCOMP_FLAGS_ARR[1]}"

  carranca_seccomp_build_flags_array "/custom/seccomp.json" "$SCRIPT_DIR"
  assert_eq "seccomp custom path sets 2 args" "2" "${#SECCOMP_FLAGS_ARR[@]}"
  assert_eq "seccomp custom path arg 1" "seccomp=/custom/seccomp.json" "${SECCOMP_FLAGS_ARR[1]}"
else
  echo "  SKIP: Linux-only seccomp flag tests"
fi

# --- Test lifecycle.sh with unset optional arrays under set -u ---

echo ""
echo "--- lifecycle.sh unset optional arrays ---"

(
  set -euo pipefail
  unset LOGGER_CAP_FLAGS_ARR PTRACE_CAP_FLAGS_ARR SECRETMON_CAP_FLAGS_ARR LOGGER_EXTRA_FLAGS_ARR
  unset AGENT_IDENTITY_FLAGS_ARR PID_NS_FLAGS_ARR CACHE_FLAGS_ARR CUSTOM_VOLUME_FLAGS_ARR
  unset SKILL_MOUNT_FLAGS_ARR EXTRA_GROUP_FLAGS_ARR SECCOMP_FLAGS_ARR APPARMOR_FLAGS_ARR
  unset CAP_DROP_FLAGS_ARR CAP_ADD_FLAGS_ARR NETWORK_FLAGS_ARR RESOURCE_LIMIT_FLAGS_ARR
  unset READ_ONLY_FLAGS_ARR FILESYSTEM_RO_FLAGS_ARR POLICY_HOOKS_FLAGS_ARR POLICY_HOOKS_ENV_ARR
  unset NETWORK_POLICY_FLAGS_ARR NETWORK_POLICY_ENV_ARR NETWORK_POLICY_ENTRYPOINT_ARR
  unset AGENT_ENV_FLAGS_ARR EXTRA_FLAGS_ARR

  _captured_file="$TMPDIR/lifecycle-calls.log"
  : > "$_captured_file"
  carranca_runtime_run() {
    printf '%s\n' "$*" >> "$_captured_file"
    return 0
  }

  LOGGER_NAME="test-logger"
  FIFO_VOLUME="test-fifo"
  WORKSPACE="$TMPDIR"
  STATE_DIR="$TMPDIR"
  SESSION_ID="abc12345"
  REPO_ID="repo1"
  REPO_NAME="testrepo"
  WATCHED_PATHS_ENV=""
  SELECTED_AGENT_NAME="codex"
  AGENT_ADAPTER="codex"
  CONTAINER_RUNTIME="podman"
  AGENT_CONTAINER_NAME="test-agent"
  HOST_GID="1000"
  LOGGER_IMAGE="test-logger-img"
  AGENT_HOME="/home/carranca"
  CARRANCA_EMPTY_DIR="$TMPDIR"
  AGENT_COMMAND="echo ok"
  AGENT_IMAGE="test-agent-img"

  carranca_lifecycle_start_logger
  carranca_lifecycle_run_agent
  [ "$(wc -l < "$_captured_file" | tr -d '[:space:]')" -eq 2 ]
)
rc=$?
assert_eq "lifecycle functions succeed with unset optional arrays under set -u" "0" "$rc"

# --- Setup mock podman for real cli/config.sh and cli/run.sh tests ---

MOCK_BIN="$TMPDIR/mock-bin"
mkdir -p "$MOCK_BIN"
MOCK_LOG_DIR="$TMPDIR/mock-logs"
mkdir -p "$MOCK_LOG_DIR"

cat > "$MOCK_BIN/podman" <<'EOF'
#!/usr/bin/env bash
cmd="${1:-}"
shift || true
case "$cmd" in
  info)
    if [ "${1:-}" = "--format" ]; then
      echo "false"
    fi
    exit 0
    ;;
  build|volume|exec|stop|rm|rmi)
    exit 0
    ;;
  inspect)
    if [[ "$*" == *"State.Running"* ]]; then
      echo "true"
    else
      echo "deadbeef1234|9999"
    fi
    exit 0
    ;;
  run)
    # Distinguish config/agent/logger run by --name
    run_name="unknown"
    args=("$@")
    i=0
    while [ "$i" -lt "${#args[@]}" ]; do
      if [ "${args[$i]}" = "--name" ] && [ $((i + 1)) -lt "${#args[@]}" ]; then
        run_name="${args[$((i + 1))]}"
        break
      fi
      i=$((i + 1))
    done
    out_file="${MOCK_LOG_DIR}/${run_name}.args"
    if [[ "$run_name" == *-logger ]]; then
      out_file="${MOCK_LOG_DIR}/logger.args"
    elif [[ "$run_name" == carranca-config-* ]]; then
      out_file="${MOCK_LOG_DIR}/config.args"
    else
      out_file="${MOCK_LOG_DIR}/agent.args"
    fi
    printf '%s\n' "$@" > "$out_file"
    exit 0
    ;;
esac
exit 0
EOF
chmod +x "$MOCK_BIN/podman"

# --- Test real cli/config.sh hardening, seccomp, env array, and redaction ---

echo ""
echo "--- real cli/config.sh hardening & redaction ---"

REPO_DIR="$TMPDIR/repo"
mkdir -p "$REPO_DIR/.carranca"
touch "$REPO_DIR/.carranca/Containerfile"

ENV_INJECT="$TMPDIR/.env.hardening"
cat > "$ENV_INJECT" <<'EOF'
SAFE_WITH_SPACE="hello world"
INJECT_TEST="x --privileged -v /:/host"
EOF

cat > "$REPO_DIR/.carranca.yml" <<EOF
agents:
  - name: codex
    adapter: codex
    command: codex --quiet
  - name: claude
    adapter: claude
    command: claude --dp

runtime:
  engine: podman
  network:
    default: deny
    allow:
      - "api.anthropic.com:443"
      - "registry.npmjs.org:443"
  cap_drop_all: true
  read_only: true
  seccomp_profile: default

environment:
  env_file: $ENV_INJECT

volumes:
  cache: false

policy:
  docs_before_code: enforce
  tests_before_impl: warn
  max_duration: 1800
  resource_limits:
    memory: 2g
    cpus: "2.0"
    pids: 256
  filesystem:
    enforce_watched_paths: true

watched_paths:
  - .env
  - secrets/

observability:
  execve_tracing: true
  network_logging: true

orchestration:
  mode: pipeline
  workspace: isolated

secrets:
  api_key: sk-12345
EOF

CFG_STATE="$TMPDIR/cfg-state"
mkdir -p "$CFG_STATE"

# cli/config.sh exits 1 after podman run because mock podman doesn't write /proposal files
rc=0
(
  cd "$REPO_DIR"
  PATH="$MOCK_BIN:$PATH" \
  CARRANCA_HOME="$SCRIPT_DIR" \
  CARRANCA_STATE="$CFG_STATE" \
  CARRANCA_CONTAINER_RUNTIME="podman" \
  MOCK_LOG_DIR="$MOCK_LOG_DIR" \
  bash "$SCRIPT_DIR/cli/config.sh" >/dev/null 2>&1
) || rc=$?

config_args="$(cat "$MOCK_LOG_DIR/config.args")"
assert_contains "config.sh passes --cap-drop" "--cap-drop" "$config_args"
assert_contains "config.sh passes --read-only" "--read-only" "$config_args"
assert_not_contains "config.sh default seccomp does NOT pass seccomp-agent.json" "seccomp-agent.json" "$config_args"

# Verify env var with flag-injection string stayed a single arg (no bare --privileged line)
has_bare_priv=0
grep -Fxq -- "--privileged" "$MOCK_LOG_DIR/config.args" && has_bare_priv=1 || true
assert_eq "config.sh env injection did NOT split --privileged into a separate flag" "0" "$has_bare_priv"
has_intact_inject=0
grep -Fxq -- "INJECT_TEST=x --privileged -v /:/host" "$MOCK_LOG_DIR/config.args" && has_intact_inject=1 || true
assert_eq "config.sh passes INJECT_TEST as single intact element" "1" "$has_intact_inject"

# Verify real redacted-carranca.yml generated by cli/config.sh
REDACTED_FILE="$(find "$CFG_STATE" -name 'redacted-carranca.yml' | head -n 1)"
REDACTED_CONTENT="$(cat "$REDACTED_FILE")"
assert_contains "redacted: agents section present" "agents:" "$REDACTED_CONTENT"
assert_contains "redacted: runtime section present" "runtime:" "$REDACTED_CONTENT"
assert_contains "redacted: volumes section present" "volumes:" "$REDACTED_CONTENT"
assert_contains "redacted: network key present" "network:" "$REDACTED_CONTENT"
assert_not_contains "redacted: no policy section" "policy:" "$REDACTED_CONTENT"
assert_not_contains "redacted: no watched_paths section" "watched_paths:" "$REDACTED_CONTENT"
assert_not_contains "redacted: no observability section" "observability:" "$REDACTED_CONTENT"
assert_not_contains "redacted: no orchestration section" "orchestration:" "$REDACTED_CONTENT"
assert_not_contains "redacted: no unknown secrets section" "api_key" "$REDACTED_CONTENT"
assert_not_contains "redacted: no network default deny" "default: deny" "$REDACTED_CONTENT"
assert_not_contains "redacted: no network allow entries" "api.anthropic.com" "$REDACTED_CONTENT"

# Test strict seccomp in cli/config.sh
if [ "$(uname -s)" = "Linux" ]; then
  sed 's/seccomp_profile: default/seccomp_profile: strict/' "$REPO_DIR/.carranca.yml" > "$REPO_DIR/.carranca.strict.yml"
  mv "$REPO_DIR/.carranca.strict.yml" "$REPO_DIR/.carranca.yml"
  rm -f "$MOCK_LOG_DIR/config.args"
  (
    cd "$REPO_DIR"
    PATH="$MOCK_BIN:$PATH" \
    CARRANCA_HOME="$SCRIPT_DIR" \
    CARRANCA_STATE="$CFG_STATE" \
    CARRANCA_CONTAINER_RUNTIME="podman" \
    MOCK_LOG_DIR="$MOCK_LOG_DIR" \
    bash "$SCRIPT_DIR/cli/config.sh" >/dev/null 2>&1
  ) || true
  strict_cfg_args="$(cat "$MOCK_LOG_DIR/config.args")"
  assert_contains "config.sh strict seccomp passes seccomp-strict.json" "seccomp=$SCRIPT_DIR/runtime/security/seccomp-strict.json" "$strict_cfg_args"
fi

# --- Test real cli/run.sh hardening, seccomp, extra_flags, and env arrays ---

echo ""
echo "--- real cli/run.sh hardening ---"

RUN_REPO="$TMPDIR/run-repo"
mkdir -p "$RUN_REPO/.carranca"
touch "$RUN_REPO/.carranca/Containerfile"

cat > "$RUN_REPO/.carranca.yml" <<EOF
agents:
  - name: codex
    adapter: codex
    command: echo ok
runtime:
  engine: podman
  network: true
  seccomp_profile: default
  cap_drop_all: true
  read_only: true
environment:
  env_file: $ENV_INJECT
volumes:
  cache: false
EOF

RUN_STATE="$TMPDIR/run-state"
mkdir -p "$RUN_STATE"

rc=0
(
  cd "$RUN_REPO"
  PATH="$MOCK_BIN:$PATH" \
  CARRANCA_HOME="$SCRIPT_DIR" \
  CARRANCA_STATE="$RUN_STATE" \
  CARRANCA_CONTAINER_RUNTIME="podman" \
  MOCK_LOG_DIR="$MOCK_LOG_DIR" \
  bash "$SCRIPT_DIR/cli/run.sh" >/dev/null 2>&1
) || rc=$?
assert_eq "cli/run.sh succeeds with mocked podman" "0" "$rc"

agent_args="$(cat "$MOCK_LOG_DIR/agent.args")"
assert_contains "run.sh passes --cap-drop" "--cap-drop" "$agent_args"
assert_contains "run.sh passes --read-only" "--read-only" "$agent_args"
assert_not_contains "run.sh default seccomp does NOT pass seccomp-agent.json" "seccomp-agent.json" "$agent_args"

has_bare_priv_run=0
grep -Fxq -- "--privileged" "$MOCK_LOG_DIR/agent.args" && has_bare_priv_run=1 || true
assert_eq "run.sh env injection did NOT split --privileged into a separate flag" "0" "$has_bare_priv_run"
has_intact_inject_run=0
grep -Fxq -- "INJECT_TEST=x --privileged -v /:/host" "$MOCK_LOG_DIR/agent.args" && has_intact_inject_run=1 || true
assert_eq "run.sh passes INJECT_TEST as single intact element" "1" "$has_intact_inject_run"

# Test extra_flags rejection in real cli/run.sh (--user 0:0 without --trust-repo-flags)
cat > "$RUN_REPO/.carranca.yml" <<EOF
agents:
  - name: codex
    adapter: codex
    command: echo ok
runtime:
  engine: podman
  extra_flags: "--user 0:0"
EOF
rc=0
err_out="$(
  cd "$RUN_REPO"
  PATH="$MOCK_BIN:$PATH" \
  CARRANCA_HOME="$SCRIPT_DIR" \
  CARRANCA_STATE="$RUN_STATE" \
  CARRANCA_CONTAINER_RUNTIME="podman" \
  MOCK_LOG_DIR="$MOCK_LOG_DIR" \
  bash "$SCRIPT_DIR/cli/run.sh" 2>&1
)" || rc=$?
assert_eq "run.sh rejects --user 0:0 in extra_flags" "1" "$rc"
assert_contains "run.sh --user rejection mentions --trust-repo-flags" "--trust-repo-flags" "$err_out"

# --- Test base image digest pinning ---

echo ""
echo "--- base image digest pinning ---"

LOGGER_CF="$(cat "$SCRIPT_DIR/runtime/Containerfile.logger")"
assert_contains "logger: ARG ALPINE_IMAGE present" "ARG ALPINE_IMAGE=" "$LOGGER_CF"
assert_contains "logger: FROM references ALPINE_IMAGE (builder)" '${ALPINE_IMAGE} AS builder' "$LOGGER_CF"
assert_contains "logger: FROM references ALPINE_IMAGE (runtime)" '${ALPINE_IMAGE}' "$LOGGER_CF"
assert_contains "logger: digest pinned" "@sha256:" "$LOGGER_CF"

TEMPLATE_CF="$(cat "$SCRIPT_DIR/templates/Containerfile")"
assert_contains "template: ARG ALPINE_IMAGE with digest" "ARG ALPINE_IMAGE=" "$TEMPLATE_CF"
assert_contains "template: digest pinned" "@sha256:" "$TEMPLATE_CF"
assert_contains "template: FROM references ALPINE_IMAGE" '${ALPINE_IMAGE}' "$TEMPLATE_CF"

rm -rf "$TMPDIR"

echo ""
print_results
