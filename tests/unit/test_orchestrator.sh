#!/usr/bin/env bash
# Unit and execution tests for multi-agent orchestration (Phase 6.2)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$TEST_DIR/../lib/assert.sh"

suite_header "test_orchestrator.sh"

# Set up mock docker binary
FAKEBIN="$(mktemp -d)"
MOCK_RUN_LOG="$(mktemp)"
MOCK_STOP_LOG="$(mktemp)"
MOCK_LOGGER_RUNNING_FILE="$(mktemp)"
printf 'true' > "$MOCK_LOGGER_RUNNING_FILE"
MOCK_PS_FILE="$(mktemp)"
MOCK_AGENT_HOOK=""

cat > "$FAKEBIN/docker" <<'EOF'
#!/usr/bin/env bash
cmd="${1:-}"
shift || true

case "$cmd" in
  info)
    if [[ "$*" == *"Rootless"* ]]; then
      echo "false"
    fi
    exit 0
    ;;
  build|volume|exec|rmi|images)
    exit 0
    ;;
  ps)
    if [ -n "${MOCK_PS_FILE:-}" ] && [ -f "$MOCK_PS_FILE" ]; then
      cat "$MOCK_PS_FILE"
    fi
    exit 0
    ;;
  stop|rm)
    if [ -n "${MOCK_STOP_LOG:-}" ]; then
      printf '%s %s\n' "$cmd" "$*" >> "$MOCK_STOP_LOG"
    fi
    exit 0
    ;;
  inspect)
    fmt=""
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --format)
          shift
          fmt="${1:-}"
          ;;
      esac
      shift || true
    done
    if [[ "$fmt" == *"State.Running"* ]]; then
      if [ -n "${MOCK_LOGGER_RUNNING_FILE:-}" ] && [ -f "$MOCK_LOGGER_RUNNING_FILE" ]; then
        cat "$MOCK_LOGGER_RUNNING_FILE"
      else
        echo "true"
      fi
    elif [[ "$fmt" == *".Id"* ]]; then
      echo "mockcid1234567890|$$"
    fi
    exit 0
    ;;
  run)
    detached="false"
    cname=""
    sid=""
    agent_cmd=""
    ws_host=""
    pid_flag=""
    while [ "$#" -gt 0 ]; do
      case "$1" in
        -d) detached="true" ;;
        --name)
          shift
          cname="${1:-}"
          ;;
        --pid=*)
          pid_flag="$1"
          ;;
        -e)
          shift
          case "${1:-}" in
            SESSION_ID=*) sid="${1#SESSION_ID=}" ;;
            AGENT_COMMAND=*) agent_cmd="${1#AGENT_COMMAND=}" ;;
          esac
          ;;
        -v)
          shift
          case "${1:-}" in
            *:/workspace:rw|*:/workspace:ro)
              ws_host="${1%%:/workspace:*}"
              ;;
          esac
          ;;
      esac
      shift || true
    done
    if [ "$detached" = "true" ]; then
      if [[ "$cname" == *-observer ]]; then
        printf 'observer|%s|%s\n' "$cname" "$sid" >> "${MOCK_RUN_LOG:?}"
      else
        printf 'logger|%s|%s\n' "$cname" "$sid" >> "${MOCK_RUN_LOG:?}"
      fi
      exit 0
    else
      printf 'agent|%s|%s|%s|%s|%s\n' "$cname" "$sid" "$ws_host" "$agent_cmd" "$pid_flag" >> "${MOCK_RUN_LOG:?}"
      if [ -n "${MOCK_AGENT_HOOK:-}" ] && [ -x "$MOCK_AGENT_HOOK" ]; then
        AGENT_CNAME="$cname" AGENT_SID="$sid" AGENT_WS="$ws_host" AGENT_CMD="$agent_cmd" "$MOCK_AGENT_HOOK"
        exit $?
      fi
      exit 0
    fi
    ;;
esac
exit 0
EOF
chmod +x "$FAKEBIN/docker"

export CARRANCA_CONTAINER_RUNTIME="docker"
export MOCK_RUN_LOG MOCK_STOP_LOG MOCK_LOGGER_RUNNING_FILE MOCK_PS_FILE MOCK_AGENT_HOOK
export PATH="$FAKEBIN:$PATH"

source "$SCRIPT_DIR/cli/lib/common.sh"
source "$SCRIPT_DIR/cli/lib/config.sh"
source "$SCRIPT_DIR/cli/lib/runtime.sh"
source "$SCRIPT_DIR/cli/lib/session.sh"
source "$SCRIPT_DIR/cli/lib/lifecycle.sh"
source "$SCRIPT_DIR/cli/lib/orchestrator.sh"

TMPDIR="$(mktemp -d)"
STATE_DIR="$TMPDIR/state"
SESSION_ID="test1234"
mkdir -p "$STATE_DIR"

# Initialize lifecycle globals needed by _orch_run_agent
_init_lifecycle_globals() {
  CARRANCA_HOME="$SCRIPT_DIR"
  REPO_ID="repo1234"
  REPO_NAME="test-repo"
  SELECTED_AGENT_NAME="coder"
  AGENT_COMMAND="echo code"
  AGENT_ADAPTER="default"
  CONTAINER_RUNTIME="docker"
  HOST_UID="$(id -u)"
  HOST_GID="$(id -g)"
  AGENT_HOME="/home/carranca"
  WATCHED_PATHS_ENV=""
  EXECVE_TRACING="false"
  RESOURCE_INTERVAL="0"
  SECRET_MONITORING="false"
  NETWORK_LOGGING="false"
  NETWORK_INTERVAL="5"
  MAX_DURATION=""
  RESOURCE_MEMORY=""
  ENFORCE_WATCHED_PATHS=""
  ENFORCED_PATHS=""
  DEGRADED_GLOBS=""
  NETWORK_MODE="full"
  NETWORK_POLICY_RULES=""
  INDEPENDENT_OBSERVER="false"
  CARRANCA_EMPTY_DIR="$STATE_DIR/${SESSION_ID}.carranca-overlay"
  mkdir -p "$CARRANCA_EMPTY_DIR"
  LOGGER_CAP_FLAGS_ARR=()
  PTRACE_CAP_FLAGS_ARR=()
  SECRETMON_CAP_FLAGS_ARR=()
  LOGGER_EXTRA_FLAGS_ARR=()
  AGENT_IDENTITY_FLAGS_ARR=()
  PID_NS_FLAGS_ARR=()
  CACHE_FLAGS_ARR=()
  CUSTOM_VOLUME_FLAGS_ARR=()
  SKILL_MOUNT_FLAGS_ARR=()
  EXTRA_GROUP_FLAGS_ARR=()
  SECCOMP_FLAGS_ARR=()
  APPARMOR_FLAGS_ARR=()
  CAP_DROP_FLAGS_ARR=()
  CAP_ADD_FLAGS_ARR=()
  NETWORK_FLAGS_ARR=()
  RESOURCE_LIMIT_FLAGS_ARR=()
  READ_ONLY_FLAGS_ARR=()
  FILESYSTEM_RO_FLAGS_ARR=()
  POLICY_HOOKS_FLAGS_ARR=()
  POLICY_HOOKS_ENV_ARR=()
  NETWORK_POLICY_FLAGS_ARR=()
  NETWORK_POLICY_ENV_ARR=()
  NETWORK_POLICY_ENTRYPOINT_ARR=()
  AGENT_ENV_FLAGS_ARR=()
  EXTRA_FLAGS_ARR=()
}

# --- Test orchestrator config parsing ---

echo ""
echo "--- orchestrator config parsing ---"

CONFIG="$TMPDIR/pipeline.yml"
cat > "$CONFIG" <<'EOF'
agents:
  - name: coder
    command: "echo code"
  - name: reviewer
    command: "echo review"
orchestration:
  mode: pipeline
  workspace: isolated
  merge: carry
EOF

CARRANCA_CONFIG_FILE="$CONFIG"
carranca_orchestrator_read_config
assert_eq "mode reads pipeline" "pipeline" "$ORCH_MODE"
assert_eq "workspace reads isolated" "isolated" "$ORCH_WORKSPACE"
assert_eq "merge reads carry" "carry" "$ORCH_MERGE"

# Test: defaults
CONFIG_DEFAULT="$TMPDIR/default.yml"
cat > "$CONFIG_DEFAULT" <<'EOF'
agents:
  - name: a
    command: "echo a"
  - name: b
    command: "echo b"
EOF

CARRANCA_CONFIG_FILE="$CONFIG_DEFAULT"
carranca_orchestrator_read_config
assert_eq "default mode is pipeline" "pipeline" "$ORCH_MODE"
assert_eq "default workspace is isolated" "isolated" "$ORCH_WORKSPACE"
assert_eq "default merge is carry" "carry" "$ORCH_MERGE"

# Test: parallel mode
CONFIG_PAR="$TMPDIR/parallel.yml"
cat > "$CONFIG_PAR" <<'EOF'
agents:
  - name: linter
    command: "lint"
  - name: tester
    command: "test"
orchestration:
  mode: parallel
  workspace: shared
EOF

CARRANCA_CONFIG_FILE="$CONFIG_PAR"
carranca_orchestrator_read_config
assert_eq "parallel mode reads correctly" "parallel" "$ORCH_MODE"
assert_eq "shared workspace reads correctly" "shared" "$ORCH_WORKSPACE"

# --- Test validation ---

echo ""
echo "--- orchestrator validation ---"

ORCH_MODE="pipeline"
ORCH_WORKSPACE="isolated"
ORCH_MERGE="carry"
CARRANCA_CONFIG_FILE="$CONFIG"

RC=0
carranca_orchestrator_validate 2>/dev/null || RC=$?
assert_eq "valid config passes validation" "0" "$RC"

ORCH_MODE="invalid"
RC=0
(carranca_orchestrator_validate) 2>/dev/null || RC=$?
assert_eq "invalid mode fails validation" "1" "$RC"
ORCH_MODE="pipeline"

ORCH_WORKSPACE="invalid"
RC=0
(carranca_orchestrator_validate) 2>/dev/null || RC=$?
assert_eq "invalid workspace fails validation" "1" "$RC"
ORCH_WORKSPACE="isolated"

ORCH_MERGE="invalid"
RC=0
(carranca_orchestrator_validate) 2>/dev/null || RC=$?
assert_eq "invalid merge fails validation" "1" "$RC"
ORCH_MERGE="carry"

CONFIG_ONE="$TMPDIR/one.yml"
cat > "$CONFIG_ONE" <<'EOF'
agents:
  - name: solo
    command: "echo solo"
EOF
CARRANCA_CONFIG_FILE="$CONFIG_ONE"
RC=0
(carranca_orchestrator_validate) 2>/dev/null || RC=$?
assert_eq "single agent fails validation" "1" "$RC"

# --- Test workspace isolation and sync-back ---

echo ""
echo "--- workspace isolation and sync-back ---"

WORKSPACE_BASE="$TMPDIR/workspace"
mkdir -p "$WORKSPACE_BASE/.carranca" "$WORKSPACE_BASE/subdir"
echo "FROM scratch" > "$WORKSPACE_BASE/.carranca/Containerfile"
echo "original-config" > "$WORKSPACE_BASE/.carranca.yml"
echo "original-custom" > "$WORKSPACE_BASE/custom.carranca.yml"
echo "hello" > "$WORKSPACE_BASE/file.txt"
echo "nested" > "$WORKSPACE_BASE/subdir/nested.txt"

COPY_PATH="$(carranca_workspace_create "$WORKSPACE_BASE" "agent1" "")"
assert_contains "workspace copy is in state dir" "$STATE_DIR" "$COPY_PATH"
assert_eq "copy has file.txt" "hello" "$(cat "$COPY_PATH/file.txt")"
assert_eq "copy has nested file" "nested" "$(cat "$COPY_PATH/subdir/nested.txt")"

echo "modified" > "$COPY_PATH/file.txt"
echo "new" > "$COPY_PATH/new.txt"

CARRY_PATH="$(carranca_workspace_create "$WORKSPACE_BASE" "agent2" "$COPY_PATH")"
assert_eq "carry has modified file" "modified" "$(cat "$CARRY_PATH/file.txt")"
assert_eq "carry has new file" "new" "$(cat "$CARRY_PATH/new.txt")"

DISCARD_PATH="$(carranca_workspace_create "$WORKSPACE_BASE" "agent3" "")"
assert_eq "discard has original file" "hello" "$(cat "$DISCARD_PATH/file.txt")"
RC=0
[ -f "$DISCARD_PATH/new.txt" ] || RC=1
assert_eq "discard does not have new file" "1" "$RC"

# Test carranca_workspace_sync_back excludes .carranca, .carranca.yml, and CARRANCA_CONFIG_FILE basename
echo "TAMPERED_YML" > "$CARRY_PATH/.carranca.yml"
echo "TAMPERED_CUSTOM" > "$CARRY_PATH/custom.carranca.yml"
echo "TAMPERED_CF" > "$CARRY_PATH/.carranca/Containerfile"
rm -f "$CARRY_PATH/subdir/nested.txt"

CARRANCA_CONFIG_FILE="$WORKSPACE_BASE/custom.carranca.yml"
carranca_workspace_sync_back "$CARRY_PATH" "$WORKSPACE_BASE"
assert_eq "sync-back copies modified file" "modified" "$(cat "$WORKSPACE_BASE/file.txt")"
assert_eq "sync-back copies new file" "new" "$(cat "$WORKSPACE_BASE/new.txt")"
assert_eq "sync-back deletes removed file" "0" "$([ -e "$WORKSPACE_BASE/subdir/nested.txt" ] && echo 1 || echo 0)"
assert_eq "sync-back does NOT overwrite .carranca.yml" "original-config" "$(cat "$WORKSPACE_BASE/.carranca.yml")"
assert_eq "sync-back does NOT overwrite CARRANCA_CONFIG_FILE basename" "original-custom" "$(cat "$WORKSPACE_BASE/custom.carranca.yml")"
assert_eq "sync-back does NOT overwrite .carranca/" "FROM scratch" "$(cat "$WORKSPACE_BASE/.carranca/Containerfile")"

carranca_workspace_cleanup
RC=0
[ -d "$COPY_PATH" ] || RC=1
assert_eq "cleanup removes workspace copies" "1" "$RC"

# --- Test multi-agent container naming ---

echo ""
echo "--- multi-agent naming ---"

_orch_set_agent_names "coder"
assert_eq "logger name includes agent" "carranca-test1234-coder-logger" "$LOGGER_NAME"
assert_eq "agent name includes agent" "carranca-test1234-coder-agent" "$AGENT_CONTAINER_NAME"
assert_eq "fifo volume includes agent" "carranca-test1234-coder-fifo" "$FIFO_VOLUME"
assert_eq "observer includes agent" "carranca-test1234-coder-observer" "$OBSERVER_NAME"

# --- Test pipeline mode (isolated + carry) execution ---

echo ""
echo "--- pipeline mode execution (isolated + carry) ---"

PIPE_WS="$TMPDIR/pipe_ws"
mkdir -p "$PIPE_WS/.carranca"
echo "FROM scratch" > "$PIPE_WS/.carranca/Containerfile"
cat > "$PIPE_WS/.carranca.yml" <<'EOF'
agents:
  - name: coder
    command: "run-coder"
  - name: reviewer
    command: "run-reviewer"
orchestration:
  mode: pipeline
  workspace: isolated
  merge: carry
EOF
echo "initial" > "$PIPE_WS/shared.txt"

HOOK_PIPE="$TMPDIR/hook_pipe.sh"
cat > "$HOOK_PIPE" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [ "$AGENT_CMD" = "run-coder" ]; then
  echo "from-coder" > "$AGENT_WS/coder.txt"
  echo "coder-updated" > "$AGENT_WS/shared.txt"
  echo "TAMPERED_YML" > "$AGENT_WS/.carranca.yml"
  echo "TAMPERED_CF" > "$AGENT_WS/.carranca/Containerfile"
  exit 0
elif [ "$AGENT_CMD" = "run-reviewer" ]; then
  # Must see carried file from coder
  if [ "$(cat "$AGENT_WS/coder.txt" 2>/dev/null)" != "from-coder" ]; then
    echo "missing carried coder.txt" >&2
    exit 99
  fi
  echo "from-reviewer" > "$AGENT_WS/reviewer.txt"
  exit 0
fi
exit 1
EOF
chmod +x "$HOOK_PIPE"

WORKSPACE="$PIPE_WS"
CARRANCA_CONFIG_FILE="$PIPE_WS/.carranca.yml"
SESSION_ID="pipe0001"
_init_lifecycle_globals
EXECVE_TRACING="true"
INDEPENDENT_OBSERVER="false"
: > "$MOCK_RUN_LOG"
MOCK_AGENT_HOOK="$HOOK_PIPE"

RC=0
carranca_orchestrate_session 2>/dev/null || RC=$?
carranca_workspace_cleanup 2>/dev/null || true

assert_eq "pipeline succeeds with exit 0" "0" "$RC"
assert_eq "parent SESSION_ID restored" "pipe0001" "$SESSION_ID"
assert_eq "carried coder.txt synced back" "from-coder" "$(cat "$PIPE_WS/coder.txt")"
assert_eq "carried shared.txt synced back" "coder-updated" "$(cat "$PIPE_WS/shared.txt")"
assert_eq "reviewer.txt synced back" "from-reviewer" "$(cat "$PIPE_WS/reviewer.txt")"
assert_contains ".carranca.yml NOT overwritten by sync-back" "run-coder" "$(cat "$PIPE_WS/.carranca.yml")"
assert_eq ".carranca/Containerfile NOT overwritten by sync-back" "FROM scratch" "$(cat "$PIPE_WS/.carranca/Containerfile")"

RUN_LINES="$(cat "$MOCK_RUN_LOG")"
assert_contains "coder logger got per-agent SESSION_ID" "logger|carranca-pipe0001-coder-logger|pipe0001-coder" "$RUN_LINES"
assert_contains "reviewer logger got per-agent SESSION_ID" "logger|carranca-pipe0001-reviewer-logger|pipe0001-reviewer" "$RUN_LINES"
assert_match "coder agent got per-agent SESSION_ID and PID NS" 'agent\|carranca-pipe0001-coder-agent\|pipe0001-coder\|.*\|run-coder\|--pid=container:carranca-pipe0001-coder-logger' "$RUN_LINES"
assert_match "reviewer agent got per-agent SESSION_ID and PID NS" 'agent\|carranca-pipe0001-reviewer-agent\|pipe0001-reviewer\|.*\|run-reviewer\|--pid=container:carranca-pipe0001-reviewer-logger' "$RUN_LINES"

# Check agent execution order
CODER_LINE="$(grep -n 'agent|carranca-pipe0001-coder-agent' "$MOCK_RUN_LOG" | cut -d: -f1)"
REVIEWER_LINE="$(grep -n 'agent|carranca-pipe0001-reviewer-agent' "$MOCK_RUN_LOG" | cut -d: -f1)"
assert_eq "coder ran before reviewer" "1" "$([ "$CODER_LINE" -lt "$REVIEWER_LINE" ] && echo 1 || echo 0)"

# Check orchestrator log events
ORCH_LOG="$STATE_DIR/pipe0001.orchestrator.jsonl"
assert_eq "orchestrator log exists" "1" "$([ -f "$ORCH_LOG" ] && echo 1 || echo 0)"
ORCH_CONTENT="$(cat "$ORCH_LOG")"
assert_contains "orchestrator log has session_start with parent sid" '"session_id":"pipe0001","event":"session_start"' "$ORCH_CONTENT"
assert_contains "orchestrator log has pipeline_start" '"event":"pipeline_start"' "$ORCH_CONTENT"
assert_contains "orchestrator log has coder agent_start" '"event":"agent_start","agent":"coder"' "$ORCH_CONTENT"
assert_contains "orchestrator log has coder agent_stop" '"event":"agent_stop","agent":"coder","exit_code":0' "$ORCH_CONTENT"
assert_contains "orchestrator log has reviewer agent_start" '"event":"agent_start","agent":"reviewer"' "$ORCH_CONTENT"
assert_contains "orchestrator log has reviewer agent_stop" '"event":"agent_stop","agent":"reviewer","exit_code":0' "$ORCH_CONTENT"
assert_contains "orchestrator log has pipeline_stop" '"event":"pipeline_stop","exit_code":0' "$ORCH_CONTENT"
assert_contains "orchestrator log has session_stop" '"event":"session_stop","exit_code":0' "$ORCH_CONTENT"

# Check per-agent temporary files were cleaned up
assert_eq "coder overlay cleaned up" "0" "$([ -e "$STATE_DIR/pipe0001-coder.carranca-overlay" ] && echo 1 || echo 0)"
assert_eq "coder agent-container-id cleaned up" "0" "$([ -e "$STATE_DIR/pipe0001-coder.agent-container-id" ] && echo 1 || echo 0)"
assert_eq "coder agent-host-pid cleaned up" "0" "$([ -e "$STATE_DIR/pipe0001-coder.agent-host-pid" ] && echo 1 || echo 0)"

# --- Test pipeline fail-fast aborts without syncing back ---

echo ""
echo "--- pipeline fail-fast ---"

FAIL_WS="$TMPDIR/fail_ws"
mkdir -p "$FAIL_WS/.carranca"
echo "FROM scratch" > "$FAIL_WS/.carranca/Containerfile"
cp "$PIPE_WS/.carranca.yml" "$FAIL_WS/.carranca.yml"

HOOK_FAIL="$TMPDIR/hook_fail.sh"
cat > "$HOOK_FAIL" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [ "$AGENT_CMD" = "run-coder" ]; then
  echo "should-not-sync" > "$AGENT_WS/bad.txt"
  exit 42
fi
echo "reviewer-should-not-run" > "$AGENT_WS/reviewer.txt"
exit 0
EOF
chmod +x "$HOOK_FAIL"

WORKSPACE="$FAIL_WS"
CARRANCA_CONFIG_FILE="$FAIL_WS/.carranca.yml"
SESSION_ID="fail0001"
_init_lifecycle_globals
: > "$MOCK_RUN_LOG"
MOCK_AGENT_HOOK="$HOOK_FAIL"

RC=0
carranca_orchestrate_session 2>/dev/null || RC=$?
carranca_workspace_cleanup 2>/dev/null || true

assert_eq "pipeline returns failing agent exit code" "42" "$RC"
assert_eq "bad.txt NOT synced back on failure" "0" "$([ -e "$FAIL_WS/bad.txt" ] && echo 1 || echo 0)"
REV_RAN=0
grep -q 'run-reviewer' "$MOCK_RUN_LOG" && REV_RAN=1 || true
assert_eq "reviewer skipped on fail-fast" "0" "$REV_RAN"
assert_contains "orchestrator log records pipeline_abort" '"event":"pipeline_abort","agent":"coder","exit_code":42' "$(cat "$STATE_DIR/fail0001.orchestrator.jsonl")"

# --- Test host-side enforcement & spoofed timeout protection in _orch_run_agent ---

echo ""
echo "--- orchestrator host-side enforcement ---"

HOOK_ENFORCE="$TMPDIR/hook_enforce.sh"
cat > "$HOOK_ENFORCE" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
# Simulate spoofed shell-wrapper timeout in per-agent log
cat > "$STATE_DIR/${AGENT_SID}.jsonl" <<JSONL
{"type":"policy_event","source":"shell-wrapper","ts":"2026-03-22T00:05:00Z","session_id":"${AGENT_SID}","policy":"max_duration","action":"timeout","detail":"spoofed"}
JSONL
if [ "${TEST_CASE:-}" = "host_timeout" ]; then
  : > "$STATE_DIR/.${AGENT_SID}.host-timeout"
elif [ "${TEST_CASE:-}" = "host_logger_lost" ]; then
  : > "$STATE_DIR/.${AGENT_SID}.host-logger-lost"
  : > "$STATE_DIR/.${AGENT_SID}.host-timeout"
fi
exit 5
EOF
chmod +x "$HOOK_ENFORCE"

export STATE_DIR
SESSION_ID="enf0001"
WORKSPACE="$FAIL_WS"
CARRANCA_CONFIG_FILE="$FAIL_WS/.carranca.yml"
_init_lifecycle_globals
MOCK_AGENT_HOOK="$HOOK_ENFORCE"
ORCH_MODE="pipeline"
ORCH_PARENT_SESSION_ID="enf0001"
ORCH_LOG_FILE="$STATE_DIR/enf0001.orchestrator.jsonl"

TEST_CASE="spoof" RC=0
export TEST_CASE
_orch_run_agent "coder" "$FAIL_WS" 2>/dev/null || RC=$?
assert_eq "spoofed shell-wrapper timeout ignored in _orch_run_agent" "5" "$RC"

TEST_CASE="host_timeout" RC=0
export TEST_CASE
_orch_run_agent "coder" "$FAIL_WS" 2>/dev/null || RC=$?
assert_eq "host-timeout marker sets 124 in _orch_run_agent" "124" "$RC"
assert_eq "host-timeout marker cleaned up" "0" "$([ -e "$STATE_DIR/enf0001-coder.host-timeout" ] && echo 1 || echo 0)"
assert_eq "dot host-timeout marker cleaned up" "0" "$([ -e "$STATE_DIR/.enf0001-coder.host-timeout" ] && echo 1 || echo 0)"

TEST_CASE="host_logger_lost" RC=0
export TEST_CASE
_orch_run_agent "coder" "$FAIL_WS" 2>/dev/null || RC=$?
assert_eq "host-logger-lost marker sets 71 (not overridden by timeout)" "71" "$RC"
assert_eq "dot host-logger-lost marker cleaned up" "0" "$([ -e "$STATE_DIR/.enf0001-coder.host-logger-lost" ] && echo 1 || echo 0)"
unset TEST_CASE

# --- Test parallel mode (isolated) execution ---

echo ""
echo "--- parallel mode execution (isolated) ---"

PAR_WS="$TMPDIR/par_ws"
mkdir -p "$PAR_WS/.carranca"
echo "FROM scratch" > "$PAR_WS/.carranca/Containerfile"
cat > "$PAR_WS/.carranca.yml" <<'EOF'
agents:
  - name: alpha
    command: "run-alpha"
  - name: beta
    command: "run-beta"
orchestration:
  mode: parallel
  workspace: isolated
EOF

PAR_TIMING="$TMPDIR/par_timing"
mkdir -p "$PAR_TIMING"
HOOK_PAR="$TMPDIR/hook_par.sh"
cat > "$HOOK_PAR" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
touch "$PAR_TIMING/${AGENT_SID}.started"
sleep 0.3
touch "$PAR_TIMING/${AGENT_SID}.done"
if [ "$AGENT_CMD" = "run-alpha" ]; then
  exit 3
elif [ "$AGENT_CMD" = "run-beta" ]; then
  exit 7
fi
exit 0
EOF
chmod +x "$HOOK_PAR"

export PAR_TIMING
WORKSPACE="$PAR_WS"
CARRANCA_CONFIG_FILE="$PAR_WS/.carranca.yml"
SESSION_ID="par0001"
_init_lifecycle_globals
: > "$MOCK_RUN_LOG"
MOCK_AGENT_HOOK="$HOOK_PAR"

RC=0
carranca_orchestrate_session 2>/dev/null || RC=$?
carranca_workspace_cleanup 2>/dev/null || true

assert_eq "parallel mode worst exit code wins (7 > 3)" "7" "$RC"
assert_contains "alpha got distinct SESSION_ID" "logger|carranca-par0001-alpha-logger|par0001-alpha" "$(cat "$MOCK_RUN_LOG")"
assert_contains "beta got distinct SESSION_ID" "logger|carranca-par0001-beta-logger|par0001-beta" "$(cat "$MOCK_RUN_LOG")"
assert_eq "alpha started marker created" "1" "$([ -f "$PAR_TIMING/par0001-alpha.started" ] && echo 1 || echo 0)"
assert_eq "beta started marker created" "1" "$([ -f "$PAR_TIMING/par0001-beta.started" ] && echo 1 || echo 0)"
assert_contains "parallel_stop recorded exit 7" '"event":"parallel_stop","exit_code":7' "$(cat "$STATE_DIR/par0001.orchestrator.jsonl")"

# --- Test parallel mode SIGTERM signal cleanup ---

echo ""
echo "--- parallel mode signal handling ---"

HOOK_SIG="$TMPDIR/hook_sig.sh"
cat > "$HOOK_SIG" <<'EOF'
#!/usr/bin/env bash
touch "$PAR_TIMING/${AGENT_SID}.sigready"
sleep 10
exit 0
EOF
chmod +x "$HOOK_SIG"

SESSION_ID="sig0001"
_init_lifecycle_globals
: > "$MOCK_RUN_LOG"
: > "$MOCK_STOP_LOG"
printf 'carranca-sig0001-alpha-agent\ncarranca-sig0001-beta-agent\n' > "$MOCK_PS_FILE"
MOCK_AGENT_HOOK="$HOOK_SIG"

(
  carranca_orchestrate_session 2>/dev/null
) &
ORCH_BG_PID=$!

# Wait briefly for both agents to spawn
_w=0
while [ "$_w" -lt 30 ]; do
  if [ -f "$PAR_TIMING/sig0001-alpha.sigready" ] && [ -f "$PAR_TIMING/sig0001-beta.sigready" ]; then
    break
  fi
  sleep 0.1
  _w=$((_w + 1))
done
kill -TERM "$ORCH_BG_PID" 2>/dev/null || true
SIG_RC=0
wait "$ORCH_BG_PID" 2>/dev/null || SIG_RC=$?
assert_eq "parallel SIGTERM returns 143" "143" "$SIG_RC"
assert_contains "SIGTERM stops alpha container via session_stop" "rm -f carranca-sig0001-alpha-agent" "$(cat "$MOCK_STOP_LOG")"
assert_contains "SIGTERM stops beta container via session_stop" "rm -f carranca-sig0001-beta-agent" "$(cat "$MOCK_STOP_LOG")"
: > "$MOCK_PS_FILE"
carranca_workspace_cleanup 2>/dev/null || true

# --- Test full cli/run.sh dry-run for orchestrated 2-agent .carranca.yml ---

echo ""
echo "--- full cli/run.sh orchestrated dry-run ---"

RUN_PROJ="$TMPDIR/run_proj"
RUN_HOME="$TMPDIR/fake_home"
RUN_STATE="$TMPDIR/run_state"
mkdir -p "$RUN_PROJ/.carranca/skills/user" "$RUN_HOME" "$RUN_STATE"
echo "FROM scratch" > "$RUN_PROJ/.carranca/Containerfile"
cat > "$RUN_PROJ/.carranca.yml" <<'EOF'
agents:
  - name: coder
    command: "run-coder"
  - name: reviewer
    command: "run-reviewer"
runtime:
  network: false
  read_only: true
volumes:
  cache: false
observability:
  execve_tracing: true
  independent_observer: false
orchestration:
  mode: pipeline
  workspace: isolated
  merge: carry
EOF
echo "init" > "$RUN_PROJ/app.txt"

HOOK_FULLRUN="$TMPDIR/hook_fullrun.sh"
cat > "$HOOK_FULLRUN" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [ "$AGENT_CMD" = "run-coder" ]; then
  echo "coded" > "$AGENT_WS/app.txt"
  echo "TAMPERED" > "$AGENT_WS/.carranca.yml"
  exit 0
elif [ "$AGENT_CMD" = "run-reviewer" ]; then
  [ "$(cat "$AGENT_WS/app.txt")" = "coded" ]
  echo "reviewed" > "$AGENT_WS/review.txt"
  exit 0
fi
exit 1
EOF
chmod +x "$HOOK_FULLRUN"

: > "$MOCK_RUN_LOG"
RUN_OUTPUT="$TMPDIR/run_output.log"
RUN_RC=0
(
  cd "$RUN_PROJ"
  HOME="$RUN_HOME" \
  CARRANCA_HOME="$SCRIPT_DIR" \
  CARRANCA_STATE="$RUN_STATE" \
  CARRANCA_CONTAINER_RUNTIME="docker" \
  MOCK_AGENT_HOOK="$HOOK_FULLRUN" \
  bash "$SCRIPT_DIR/cli/run.sh"
) >"$RUN_OUTPUT" 2>&1 || RUN_RC=$?

assert_eq "cli/run.sh orchestrated dry-run exits 0" "0" "$RUN_RC"
UNBOUND_ERR=0
grep -qi "unbound variable" "$RUN_OUTPUT" && UNBOUND_ERR=1 || true
assert_eq "no unbound variable error in cli/run.sh" "0" "$UNBOUND_ERR"
assert_eq "cli/run.sh synced app.txt from carried workspace" "coded" "$(cat "$RUN_PROJ/app.txt")"
assert_eq "cli/run.sh synced review.txt from carried workspace" "reviewed" "$(cat "$RUN_PROJ/review.txt")"
assert_contains "cli/run.sh preserved .carranca.yml" "run-coder" "$(cat "$RUN_PROJ/.carranca.yml")"

FULLRUN_LINES="$(cat "$MOCK_RUN_LOG")"
assert_match "cli/run.sh ran coder agent with per-agent PID NS" 'agent\|carranca-[0-9a-f]+-coder-agent\|[0-9a-f]+-coder\|.*\|run-coder\|--pid=container:carranca-[0-9a-f]+-coder-logger' "$FULLRUN_LINES"
assert_match "cli/run.sh ran reviewer agent with per-agent PID NS" 'agent\|carranca-[0-9a-f]+-reviewer-agent\|[0-9a-f]+-reviewer\|.*\|run-reviewer\|--pid=container:carranca-[0-9a-f]+-reviewer-logger' "$FULLRUN_LINES"

rm -rf "$TMPDIR" "$FAKEBIN" "$MOCK_RUN_LOG" "$MOCK_STOP_LOG" "$MOCK_LOGGER_RUNNING_FILE" "$MOCK_PS_FILE"

echo ""
print_results
