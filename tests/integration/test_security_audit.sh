#!/usr/bin/env bash
# Security & adversarial integration tests for carranca (requires podman or docker)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
export CARRANCA_HOME="$SCRIPT_DIR"
source "$SCRIPT_DIR/tests/lib/integration.sh"
source "$SCRIPT_DIR/tests/lib/assert.sh"

RUN_PID_4=""
TRACKED_SIDS=()

_audit_cleanup() {
  if [ -n "$RUN_PID_4" ] && kill -0 "$RUN_PID_4" 2>/dev/null; then
    kill "$RUN_PID_4" 2>/dev/null || true
    wait "$RUN_PID_4" 2>/dev/null || true
  fi

  local sid c
  for sid in "${TRACKED_SIDS[@]+"${TRACKED_SIDS[@]}"}"; do
    [ -n "$sid" ] || continue
    while IFS= read -r c; do
      [ -n "$c" ] && "$RUNTIME" rm -f "$c" >/dev/null 2>&1 || true
    done < <("$RUNTIME" ps -a --format '{{.Names}}' 2>/dev/null | grep "^carranca-${sid}-" || true)
  done

  integration_cleanup
}

_extract_session_id() {
  local output="$1"
  printf '%s\n' "$output" | sed -n 's/.*Starting carranca session \([0-9a-f][0-9a-f]*\).*/\1/p' | head -1
}

_assert_file_exists() {
  local desc="$1" path="$2"
  test_start
  if [ -f "$path" ]; then
    echo "  PASS: $desc"
    PASS=$((PASS + 1))
  else
    echo "  FAIL: $desc (missing file: $path)"
    FAIL=$((FAIL + 1))
  fi
}

_assert_path_absent() {
  local desc="$1" path="$2"
  test_start
  if [ ! -e "$path" ]; then
    echo "  PASS: $desc"
    PASS=$((PASS + 1))
  else
    echo "  FAIL: $desc (unexpected path exists: $path)"
    FAIL=$((FAIL + 1))
  fi
}

_assert_lt() {
  local desc="$1" threshold="$2" actual="$3"
  local ms
  ms="$(_assert_elapsed)"
  if [ "$actual" -lt "$threshold" ]; then
    echo "  PASS: $desc (${actual}s < ${threshold}s) (${ms}ms)"
    PASS=$((PASS + 1))
  else
    echo "  FAIL: $desc (expected < ${threshold}s, got ${actual}s) (${ms}ms)"
    FAIL=$((FAIL + 1))
  fi
}

integration_init
trap _audit_cleanup EXIT

suite_header "test_security_audit.sh (requires $RUNTIME)"

integration_require_runtime
integration_create_repo
integration_init_project

REPO_ID="$(integration_repo_id)"
LOG_DIR="$TMPSTATE/sessions/$REPO_ID"

# =============================================================================
# Scenario 1: Real session HMAC verification + wrong-key + truncation + overlays
# =============================================================================
echo "  [1/5] HMAC verification, tamper detection, alt config overlay, env injection..."

cat > ".carranca.alt.yml" <<'EOF'
agents:
  - name: shell
    adapter: stdin
    command: bash -c "wc -c < /workspace/.carranca.alt.yml | tr -d '[:space:]' > /workspace/alt-size.txt && wc -c < /workspace/.carranca.yml | tr -d '[:space:]' > /workspace/yml-size.txt && printf '%s' \"\$ENV_INJECT_TEST\" > /workspace/env-inject.txt && ( [ ! -e /host ] && echo missing || echo exists ) > /workspace/host-check.txt"
runtime:
  network: false
environment:
  vars:
    ENV_INJECT_TEST: "hello world --privileged -v /:/host"
policy:
  docs_before_code: off
  tests_before_impl: off
EOF

test_start
RC_1=0
OUT_1="$(CARRANCA_CONFIG_FILE=.carranca.alt.yml bash "$CARRANCA_HOME/cli/run.sh" 2>&1)" || RC_1=$?
assert_exit_code "scenario 1: alt-config session exits 0" "0" "$RC_1"

SID_1="$(_extract_session_id "$OUT_1")"
if [ -n "$SID_1" ]; then
  TRACKED_SIDS+=("$SID_1")
fi

assert_eq "scenario 1: /workspace/.carranca.alt.yml is 0 bytes inside agent" \
  "0" "$(cat "$TMPDIR/alt-size.txt" 2>/dev/null || true)"
assert_eq "scenario 1: /workspace/.carranca.yml is 0 bytes inside agent" \
  "0" "$(cat "$TMPDIR/yml-size.txt" 2>/dev/null || true)"
assert_eq "scenario 1: ENV_INJECT_TEST arrives intact without flag injection" \
  "hello world --privileged -v /:/host" "$(cat "$TMPDIR/env-inject.txt" 2>/dev/null || true)"
assert_eq "scenario 1: /host does not exist inside agent container" \
  "missing" "$(cat "$TMPDIR/host-check.txt" 2>/dev/null || true)"

test_start
VERIFY_RC_1=0
VERIFY_OUT_1="$(bash "$CARRANCA_HOME/cli/log.sh" --verify --session "$SID_1" 2>&1)" || VERIFY_RC_1=$?
assert_exit_code "scenario 1: carranca log --verify passes on real session" "0" "$VERIFY_RC_1"
assert_contains "scenario 1: verify reports intact chain" "chain intact" "$VERIFY_OUT_1"

_assert_path_absent "scenario 1: no .carranca-overlay dir remains" "$LOG_DIR/${SID_1}.carranca-overlay"
_assert_path_absent "scenario 1: no .agent-container-id file remains" "$LOG_DIR/${SID_1}.agent-container-id"

# Wrong-key rejection & truncation detection in temp state dirs
if [ -r "$LOG_DIR/${SID_1}.hmac-key" ]; then
  TAMPER_KEY_STATE="$TEST_ROOT/tamper-wrong-key"
  mkdir -p "$TAMPER_KEY_STATE/sessions/$REPO_ID"
  cp "$LOG_DIR/${SID_1}".* "$TAMPER_KEY_STATE/sessions/$REPO_ID/"
  ORIG_KEY="$(cat "$TAMPER_KEY_STATE/sessions/$REPO_ID/${SID_1}.hmac-key")"
  if [[ "${ORIG_KEY:0:1}" = "0" ]]; then
    WRONG_KEY="1${ORIG_KEY:1}"
  else
    WRONG_KEY="0${ORIG_KEY:1}"
  fi
  printf '%s' "$WRONG_KEY" > "$TAMPER_KEY_STATE/sessions/$REPO_ID/${SID_1}.hmac-key"

  test_start
  WRONG_KEY_RC=0
  WRONG_KEY_OUT="$(CARRANCA_STATE="$TAMPER_KEY_STATE" bash "$CARRANCA_HOME/cli/log.sh" --verify --session "$SID_1" 2>&1)" || WRONG_KEY_RC=$?
  test_start
  if [ "$WRONG_KEY_RC" -ne 0 ]; then
    echo "  PASS: scenario 1: wrong HMAC key fails verification (rc=$WRONG_KEY_RC)"
    PASS=$((PASS + 1))
  else
    echo "  FAIL: scenario 1: wrong HMAC key should fail verification"
    FAIL=$((FAIL + 1))
  fi
  assert_contains "scenario 1: wrong HMAC key reports HMAC mismatch" "HMAC mismatch" "$WRONG_KEY_OUT"

  # Truncation detection in a temp state dir
  TRUNC_STATE="$TEST_ROOT/tamper-truncate"
  mkdir -p "$TRUNC_STATE/sessions/$REPO_ID"
  cp "$LOG_DIR/${SID_1}".* "$TRUNC_STATE/sessions/$REPO_ID/"
  head -n -1 "$TRUNC_STATE/sessions/$REPO_ID/${SID_1}.jsonl" > "$TRUNC_STATE/sessions/$REPO_ID/${SID_1}.jsonl.tmp"
  mv "$TRUNC_STATE/sessions/$REPO_ID/${SID_1}.jsonl.tmp" "$TRUNC_STATE/sessions/$REPO_ID/${SID_1}.jsonl"

  test_start
  TRUNC_RC=0
  TRUNC_OUT="$(CARRANCA_STATE="$TRUNC_STATE" bash "$CARRANCA_HOME/cli/log.sh" --verify --session "$SID_1" 2>&1)" || TRUNC_RC=$?
  test_start
  if [ "$TRUNC_RC" -ne 0 ]; then
    echo "  PASS: scenario 1: truncated log fails verification (rc=$TRUNC_RC)"
    PASS=$((PASS + 1))
  else
    echo "  FAIL: scenario 1: truncated log should fail verification"
    FAIL=$((FAIL + 1))
  fi
  assert_contains "scenario 1: truncated log reports truncation" "truncation" "$TRUNC_OUT"
else
  test_start
  echo "  FAIL: scenario 1: ${SID_1}.hmac-key is not readable by host user ($(stat -c '%a %U:%G' "$LOG_DIR/${SID_1}.hmac-key" 2>/dev/null || echo 'missing'))"
  FAIL=$((FAIL + 1))
fi

# =============================================================================
# Scenario 2: Real container runtime.seccomp_profile: strict
# =============================================================================
echo "  [2/5] runtime.seccomp_profile: strict..."

cat > ".carranca.yml" <<'EOF'
agents:
  - name: shell
    adapter: stdin
    command: bash -c "touch /workspace/strict-ok.txt && ls /workspace >/dev/null && git status >/dev/null"
runtime:
  network: false
  seccomp_profile: strict
policy:
  docs_before_code: off
  tests_before_impl: off
EOF

test_start
RC_2=0
OUT_2="$(bash "$CARRANCA_HOME/cli/run.sh" 2>&1)" || RC_2=$?
assert_exit_code "scenario 2: strict seccomp session exits 0" "0" "$RC_2"
_assert_file_exists "scenario 2: strict-ok.txt created under strict seccomp" "$TMPDIR/strict-ok.txt"

SID_2="$(_extract_session_id "$OUT_2")"
if [ -n "$SID_2" ]; then
  TRACKED_SIDS+=("$SID_2")
fi
VERIFY_RC_2=0
VERIFY_OUT_2="$(bash "$CARRANCA_HOME/cli/log.sh" --verify --session "$SID_2" 2>&1)" || VERIFY_RC_2=$?
assert_exit_code "scenario 2: carranca log --verify passes" "0" "$VERIFY_RC_2"
assert_contains "scenario 2: verify reports intact chain" "chain intact" "$VERIFY_OUT_2"

# =============================================================================
# Scenario 3: Host-enforced policy.max_duration against SIGTERM-trapping agent
# =============================================================================
echo "  [3/5] policy.max_duration against SIGTERM/SIGINT-trapping agent..."

cat > ".carranca.yml" <<'EOF'
agents:
  - name: shell
    adapter: stdin
    command: bash -c "trap '' TERM INT; while true; do sleep 1; done"
runtime:
  network: false
policy:
  max_duration: 3
  docs_before_code: off
  tests_before_impl: off
EOF

test_start
T3_START="$(date +%s)"
RC_3=0
OUT_3="$(bash "$CARRANCA_HOME/cli/run.sh" 2>&1)" || RC_3=$?
T3_END="$(date +%s)"
ELAPSED_3=$((T3_END - T3_START))

assert_exit_code "scenario 3: max_duration exits with 124" "124" "$RC_3"
_assert_lt "scenario 3: max_duration completes promptly" 30 "$ELAPSED_3"

SID_3="$(_extract_session_id "$OUT_3")"
if [ -n "$SID_3" ]; then
  TRACKED_SIDS+=("$SID_3")
fi
ALL_CONTAINERS_3="$("$RUNTIME" ps -a --format '{{.Names}}' 2>/dev/null || true)"
assert_not_contains "scenario 3: agent container stopped/removed" "carranca-${SID_3}-agent" "$ALL_CONTAINERS_3"

# =============================================================================
# Scenario 4: Host-enforced fail-closed on logger SIGKILL
# =============================================================================
echo "  [4/5] Fail-closed on logger SIGKILL..."

cat > ".carranca.yml" <<'EOF'
agents:
  - name: shell
    adapter: stdin
    command: bash -c "while true; do sleep 1; done"
runtime:
  network: false
policy:
  docs_before_code: off
  tests_before_impl: off
EOF

SIGKILL_OUT="$TMPDIR/sigkill-run.out"
bash "$CARRANCA_HOME/cli/run.sh" >"$SIGKILL_OUT" 2>&1 &
RUN_PID_4=$!

SID_4=""
LOGGER_4=""
AGENT_4=""
READY_4=false
for _ in $(seq 1 60); do
  if [ -z "$SID_4" ] && [ -f "$SIGKILL_OUT" ]; then
    SID_4="$(_extract_session_id "$(cat "$SIGKILL_OUT" 2>/dev/null || true)")"
    if [ -n "$SID_4" ]; then
      TRACKED_SIDS+=("$SID_4")
      LOGGER_4="carranca-${SID_4}-logger"
      AGENT_4="carranca-${SID_4}-agent"
    fi
  fi
  if [ -n "$LOGGER_4" ]; then
    RUNNING_4="$("$RUNTIME" ps --format '{{.Names}}' 2>/dev/null || true)"
    if printf '%s\n' "$RUNNING_4" | grep -Fqx "$LOGGER_4" && \
       printf '%s\n' "$RUNNING_4" | grep -Fqx "$AGENT_4"; then
      READY_4=true
      break
    fi
  fi
  if ! kill -0 "$RUN_PID_4" 2>/dev/null; then
    break
  fi
  sleep 0.5
done

test_start
if [ "$READY_4" = true ]; then
  echo "  PASS: scenario 4: both logger and agent running ($SID_4)"
  PASS=$((PASS + 1))

  T4_START="$(date +%s)"
  "$RUNTIME" kill -s KILL "$LOGGER_4" >/dev/null 2>&1 || true

  EXITED_4=false
  RC_4=0
  for _ in $(seq 1 30); do
    if ! kill -0 "$RUN_PID_4" 2>/dev/null; then
      if wait "$RUN_PID_4" 2>/dev/null; then
        RC_4=0
      else
        RC_4=$?
      fi
      EXITED_4=true
      break
    fi
    sleep 0.5
  done
  T4_END="$(date +%s)"
  ELAPSED_4=$((T4_END - T4_START))
  RUN_PID_4=""

  test_start
  if [ "$EXITED_4" = true ]; then
    echo "  PASS: scenario 4: carranca run exited after logger SIGKILL (${ELAPSED_4}s)"
    PASS=$((PASS + 1))
  else
    echo "  FAIL: scenario 4: carranca run hung >15s after logger SIGKILL"
    FAIL=$((FAIL + 1))
  fi
  _assert_lt "scenario 4: exit within 15s of logger SIGKILL" 16 "$ELAPSED_4"
  assert_exit_code "scenario 4: carranca run exits 71 on logger SIGKILL" "71" "$RC_4"

  ALL_CONTAINERS_4="$("$RUNTIME" ps -a --format '{{.Names}}' 2>/dev/null || true)"
  assert_not_contains "scenario 4: agent container stopped/removed" "$AGENT_4" "$ALL_CONTAINERS_4"
else
  echo "  FAIL: scenario 4: logger and agent did not reach running state"
  FAIL=$((FAIL + 1))
  if kill -0 "$RUN_PID_4" 2>/dev/null; then
    kill "$RUN_PID_4" 2>/dev/null || true
    wait "$RUN_PID_4" 2>/dev/null || true
  fi
  RUN_PID_4=""
fi

# =============================================================================
# Scenario 5: Multi-agent orchestration (pipeline + isolated + carry)
# =============================================================================
echo "  [5/5] Multi-agent orchestration (pipeline + isolated + carry)..."

cat > ".carranca.yml" <<'EOF'
agents:
  - name: stage1
    adapter: stdin
    command: bash -c "echo stage1-ok > /workspace/from-stage1.txt && (echo pwned > /workspace/.carranca.yml 2>/dev/null || true)"
  - name: stage2
    adapter: stdin
    command: bash -c "test -f /workspace/from-stage1.txt && printf 'stage2:%s\n' \"\$(cat /workspace/from-stage1.txt)\" > /workspace/from-stage2.txt"
runtime:
  network: false
policy:
  docs_before_code: off
  tests_before_impl: off
orchestration:
  mode: pipeline
  workspace: isolated
  merge: carry
EOF

ORIG_CONFIG_SHA="$(sha256sum "$TMPDIR/.carranca.yml" | awk '{print $1}')"

test_start
RC_5=0
OUT_5="$(bash "$CARRANCA_HOME/cli/run.sh" 2>&1)" || RC_5=$?
assert_exit_code "scenario 5: pipeline orchestration exits 0" "0" "$RC_5"

SID_5="$(_extract_session_id "$OUT_5")"
if [ -n "$SID_5" ]; then
  TRACKED_SIDS+=("$SID_5")
fi

_assert_file_exists "scenario 5: from-stage1.txt synced to host workspace" "$TMPDIR/from-stage1.txt"
_assert_file_exists "scenario 5: from-stage2.txt synced to host workspace" "$TMPDIR/from-stage2.txt"
assert_eq "scenario 5: from-stage1.txt content preserved" \
  "stage1-ok" "$(cat "$TMPDIR/from-stage1.txt" 2>/dev/null || true)"
assert_eq "scenario 5: stage2 read stage1 output and wrote from-stage2.txt" \
  "stage2:stage1-ok" "$(cat "$TMPDIR/from-stage2.txt" 2>/dev/null || true)"

AFTER_CONFIG_SHA="$(sha256sum "$TMPDIR/.carranca.yml" | awk '{print $1}')"
assert_eq "scenario 5: host .carranca.yml was not overwritten by stage1" "$ORIG_CONFIG_SHA" "$AFTER_CONFIG_SHA"

_assert_file_exists "scenario 5: stage1 log exists" "$LOG_DIR/${SID_5}-stage1.jsonl"
_assert_file_exists "scenario 5: stage2 log exists" "$LOG_DIR/${SID_5}-stage2.jsonl"
_assert_file_exists "scenario 5: orchestrator log exists" "$LOG_DIR/${SID_5}.orchestrator.jsonl"

VERIFY_S1_RC=0
VERIFY_S1_OUT="$(bash "$CARRANCA_HOME/cli/log.sh" --verify --session "${SID_5}-stage1" 2>&1)" || VERIFY_S1_RC=$?
assert_exit_code "scenario 5: stage1 log verifies cleanly" "0" "$VERIFY_S1_RC"
assert_contains "scenario 5: stage1 verify reports intact chain" "chain intact" "$VERIFY_S1_OUT"

VERIFY_S2_RC=0
VERIFY_S2_OUT="$(bash "$CARRANCA_HOME/cli/log.sh" --verify --session "${SID_5}-stage2" 2>&1)" || VERIFY_S2_RC=$?
assert_exit_code "scenario 5: stage2 log verifies cleanly" "0" "$VERIFY_S2_RC"
assert_contains "scenario 5: stage2 verify reports intact chain" "chain intact" "$VERIFY_S2_OUT"

echo ""
print_results
