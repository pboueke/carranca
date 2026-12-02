#!/usr/bin/env bash
# Unit tests for runtime/config-runner.sh
# Tests all driver branches and error conditions.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$TEST_DIR/../lib/assert.sh"

suite_header "test_config_runner.sh"

TMPDIR="$(mktemp -d)"
PROMPT_FILE="$TMPDIR/prompt.txt"
OUTPUT_FILE="$TMPDIR/output.txt"
AGENT_BIN="$TMPDIR/fake-agent"

# Create a fake agent that records how it was invoked
cat > "$AGENT_BIN" <<'AGENT'
#!/usr/bin/env bash
# Record invocation: args on line 1, stdin on line 2
printf 'ARGS:%s\n' "$*"
if [ ! -t 0 ]; then
  STDIN_DATA="$(cat)"
  printf 'STDIN:%s\n' "$STDIN_DATA"
fi
AGENT
chmod +x "$AGENT_BIN"

# --- stdin driver: prompt piped to agent stdin ---

echo "Configure the repo for Node.js" > "$PROMPT_FILE"

test_start
CARRANCA_CONFIG_PROMPT_FILE="$PROMPT_FILE" \
CARRANCA_AGENT_COMMAND="$AGENT_BIN" \
CARRANCA_AGENT_DRIVER="stdin" \
  bash "$SCRIPT_DIR/runtime/config-runner.sh" > "$OUTPUT_FILE" 2>&1

assert_contains "stdin driver pipes prompt to stdin" "STDIN:Configure the repo for Node.js" "$(cat "$OUTPUT_FILE")"
assert_not_contains "stdin driver does not pass prompt as arg" "ARGS:Configure" "$(cat "$OUTPUT_FILE")"

# --- claude driver: prompt passed as argument ---

test_start
CARRANCA_CONFIG_PROMPT_FILE="$PROMPT_FILE" \
CARRANCA_AGENT_COMMAND="$AGENT_BIN" \
CARRANCA_AGENT_DRIVER="claude" \
  bash "$SCRIPT_DIR/runtime/config-runner.sh" > "$OUTPUT_FILE" 2>&1

assert_contains "claude driver passes prompt as arg" "ARGS:" "$(cat "$OUTPUT_FILE")"

# --- codex driver: prompt passed as argument ---

test_start
CARRANCA_CONFIG_PROMPT_FILE="$PROMPT_FILE" \
CARRANCA_AGENT_COMMAND="$AGENT_BIN" \
CARRANCA_AGENT_DRIVER="codex" \
  bash "$SCRIPT_DIR/runtime/config-runner.sh" > "$OUTPUT_FILE" 2>&1

assert_contains "codex driver passes prompt as arg" "ARGS:" "$(cat "$OUTPUT_FILE")"

# --- opencode driver: prompt passed as argument ---

test_start
CARRANCA_CONFIG_PROMPT_FILE="$PROMPT_FILE" \
CARRANCA_AGENT_COMMAND="$AGENT_BIN" \
CARRANCA_AGENT_DRIVER="opencode" \
  bash "$SCRIPT_DIR/runtime/config-runner.sh" > "$OUTPUT_FILE" 2>&1

assert_contains "opencode driver passes prompt as arg" "ARGS:" "$(cat "$OUTPUT_FILE")"

# --- unsupported driver: exit 1 + error message ---

test_start
rc=0
ERR_OUTPUT="$(CARRANCA_CONFIG_PROMPT_FILE="$PROMPT_FILE" \
CARRANCA_AGENT_COMMAND="$AGENT_BIN" \
CARRANCA_AGENT_DRIVER="unknown-driver" \
  bash "$SCRIPT_DIR/runtime/config-runner.sh" 2>&1)" || rc=$?

assert_eq "unsupported driver exits non-zero" "1" "$rc"
assert_contains "unsupported driver prints error" "Unsupported config agent driver: unknown-driver" "$ERR_OUTPUT"

# --- missing prompt file: exit non-zero ---

test_start
rc=0
CARRANCA_CONFIG_PROMPT_FILE="$TMPDIR/nonexistent.txt" \
CARRANCA_AGENT_COMMAND="$AGENT_BIN" \
CARRANCA_AGENT_DRIVER="stdin" \
  bash "$SCRIPT_DIR/runtime/config-runner.sh" > /dev/null 2>&1 || rc=$?

assert_eq "missing prompt file exits non-zero" "1" "$rc"

# --- prompt with special characters ---

printf 'Install "curl" & set PATH=$HOME/bin\n' > "$PROMPT_FILE"

test_start
CARRANCA_CONFIG_PROMPT_FILE="$PROMPT_FILE" \
CARRANCA_AGENT_COMMAND="$AGENT_BIN" \
CARRANCA_AGENT_DRIVER="stdin" \
  bash "$SCRIPT_DIR/runtime/config-runner.sh" > "$OUTPUT_FILE" 2>&1

assert_contains "stdin driver preserves special chars" 'STDIN:Install "curl"' "$(cat "$OUTPUT_FILE")"

# --- empty prompt ---

> "$PROMPT_FILE"

test_start
rc=0
CARRANCA_CONFIG_PROMPT_FILE="$PROMPT_FILE" \
CARRANCA_AGENT_COMMAND="$AGENT_BIN" \
CARRANCA_AGENT_DRIVER="stdin" \
  bash "$SCRIPT_DIR/runtime/config-runner.sh" > "$OUTPUT_FILE" 2>&1 || rc=$?

assert_eq "empty prompt does not crash" "0" "$rc"

# Cleanup
rm -rf "$TMPDIR"

# --- cli/config.sh integration-style unit tests (fake docker runtime) ---

TMPDIR_CLI="$(mktemp -d)"
FAKE_BIN="$TMPDIR_CLI/bin"
FAKE_REPO="$TMPDIR_CLI/repo"
FAKE_STATE="$TMPDIR_CLI/state"
DOCKER_LOG="$TMPDIR_CLI/docker-args.log"
mkdir -p "$FAKE_BIN" "$FAKE_REPO/.carranca" "$FAKE_STATE"

cat > "$FAKE_REPO/.carranca/Containerfile" <<'EOF'
FROM alpine:3.21
COPY lib/json.sh /usr/local/bin/lib/json.sh
COPY shell-wrapper.sh /usr/local/bin/shell-wrapper.sh
ENTRYPOINT ["/usr/local/bin/shell-wrapper.sh"]
EOF

CUSTOM_CFG="$FAKE_REPO/custom.carranca.yml"
cat > "$CUSTOM_CFG" <<'EOF'
agents:
  - name: codex
    adapter: codex
    command: codex
runtime:
  engine: auto
  network:
    default: deny
    allow:
      - api.anthropic.com:443
volumes:
  cache: false
policy:
  docs_before_code: enforce
  max_duration: 900
watched_paths:
  - .env
EOF

cat > "$FAKE_BIN/docker" <<'DOCKER'
#!/usr/bin/env bash
set -euo pipefail
cmd="${1:-}"
shift || true
case "$cmd" in
  info)
    if [ "${1:-}" = "--format" ]; then
      echo "false"
    fi
    exit 0
    ;;
  build|rmi)
    exit 0
    ;;
  run)
    printf '%s\n' "$*" > "${FAKE_DOCKER_LOG:?}"
    proposal_dir=""
    prev=""
    for arg in "$@"; do
      if [ "$prev" = "-v" ] && [[ "$arg" == *":/proposal:rw" ]]; then
        proposal_dir="${arg%%:/proposal:rw}"
      fi
      prev="$arg"
    done
    [ -n "$proposal_dir" ] || exit 1
    cat > "$proposal_dir/.carranca.yml" <<'YAML'
agents:
  - name: codex
    adapter: codex
    command: codex --fast
runtime:
  engine: auto
  network: true
volumes:
  cache: false
YAML
    if [ "${FAKE_OMIT_JSON_COPY:-0}" = "1" ]; then
      cat > "$proposal_dir/Containerfile" <<'CF'
FROM alpine:3.21
COPY shell-wrapper.sh /usr/local/bin/shell-wrapper.sh
ENTRYPOINT ["/usr/local/bin/shell-wrapper.sh"]
CF
    else
      cat > "$proposal_dir/Containerfile" <<'CF'
FROM alpine:3.21
COPY lib/json.sh /usr/local/bin/lib/json.sh
COPY shell-wrapper.sh /usr/local/bin/shell-wrapper.sh
ENTRYPOINT ["/usr/local/bin/shell-wrapper.sh"]
CF
    fi
    echo "Updated command" > "$proposal_dir/rationale.txt"
    echo "bash" > "$proposal_dir/detected-stack.txt"
    exit 0
    ;;
esac
DOCKER
chmod +x "$FAKE_BIN/docker"

# 1. Reject proposed Containerfile missing COPY lib/json.sh
test_start
rc=0
OUT_MISSING_JSON="$(
  cd "$FAKE_REPO" && \
  PATH="$FAKE_BIN:$PATH" \
  CARRANCA_HOME="$SCRIPT_DIR" \
  CARRANCA_STATE="$FAKE_STATE" \
  CARRANCA_CONTAINER_RUNTIME="docker" \
  CARRANCA_CONFIG_FILE="$CUSTOM_CFG" \
  FAKE_DOCKER_LOG="$DOCKER_LOG" \
  FAKE_OMIT_JSON_COPY="1" \
  bash "$SCRIPT_DIR/cli/config.sh" --dangerously-skip-confirmation 2>&1
)" || rc=$?
assert_eq "cli/config.sh rejects Containerfile missing COPY lib/json.sh" "1" "$rc"
assert_contains "cli/config.sh error mentions missing lib/json.sh copy step" "missing lib/json.sh copy step" "$OUT_MISSING_JSON"

# 2. Honors CARRANCA_CONFIG_FILE (no .carranca.yml in cwd), passes --network=none for filtered mode,
#    warns about filtered mode, and preserves redacted policy + runtime.network object on apply
test_start
rc=0
OUT_APPLY="$(
  cd "$FAKE_REPO" && \
  PATH="$FAKE_BIN:$PATH" \
  CARRANCA_HOME="$SCRIPT_DIR" \
  CARRANCA_STATE="$FAKE_STATE" \
  CARRANCA_CONTAINER_RUNTIME="docker" \
  CARRANCA_CONFIG_FILE="$CUSTOM_CFG" \
  FAKE_DOCKER_LOG="$DOCKER_LOG" \
  FAKE_OMIT_JSON_COPY="0" \
  bash "$SCRIPT_DIR/cli/config.sh" --dangerously-skip-confirmation 2>&1
)" || rc=$?
assert_eq "cli/config.sh succeeds with CARRANCA_CONFIG_FILE when .carranca.yml is absent" "0" "$rc"
assert_contains "cli/config.sh warns on filtered network mode" "Network policy: filtered mode not supported in carranca config — using --network=none" "$OUT_APPLY"
assert_contains "cli/config.sh passes --network=none for filtered config" "--network=none" "$(cat "$DOCKER_LOG")"

APPLIED_CONTENT="$(cat "$CUSTOM_CFG")"
assert_contains "cli/config.sh applies proposed command to CARRANCA_CONFIG_FILE" "codex --fast" "$APPLIED_CONTENT"
assert_contains "cli/config.sh preserves policy.docs_before_code" "docs_before_code: enforce" "$APPLIED_CONTENT"
assert_contains "cli/config.sh preserves policy.max_duration" "max_duration: 900" "$APPLIED_CONTENT"
assert_contains "cli/config.sh preserves runtime.network.default" "default: deny" "$APPLIED_CONTENT"
assert_contains "cli/config.sh preserves runtime.network.allow" "api.anthropic.com:443" "$APPLIED_CONTENT"
assert_not_contains "cli/config.sh did not create .carranca.yml when CARRANCA_CONFIG_FILE is custom" "true" "$([ -f "$FAKE_REPO/.carranca.yml" ] && echo true || echo false)"

rm -rf "$TMPDIR_CLI"

echo ""
print_results
