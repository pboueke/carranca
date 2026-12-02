#!/usr/bin/env bash
# Unit tests for cli/lib/config.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$SCRIPT_DIR/cli/lib/common.sh"
source "$SCRIPT_DIR/cli/lib/config.sh"
source "$SCRIPT_DIR/cli/lib/runtime.sh"

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$TEST_DIR/../lib/assert.sh"

suite_header "test_config.sh"

TMPDIR="$(mktemp -d)"
CONFIG="$TMPDIR/.carranca.yml"
cat > "$CONFIG" <<'EOF'
agents:
  - name: codex
    adapter: codex
    command: codex --model gpt-5.4
  - name: shell
    adapter: default
    command: bash -c "echo test"
runtime:
  engine: auto
  network: true                 # allow network access
  extra_flags: ""
  cap_add:
    - SYS_PTRACE
    - NET_ADMIN
policy:
  docs_before_code: warn
  tests_before_impl: off
volumes:
  cache: true                   # persist agent home
  extra:
    - ~/.ssh:/home/carranca/.ssh:ro
    - ~/docs:/reference:ro
watched_paths:
  - .env
  - secrets/
EOF

val="$(carranca_config_get runtime.network "$CONFIG")"
assert_eq "inline comment stripped from runtime.network" "true" "$val"

val="$(carranca_config_strip_value '"quoted-value"')"
assert_eq "strip value removes surrounding quotes" "quoted-value" "$val"

val="$(carranca_config_get volumes.cache "$CONFIG")"
assert_eq "inline comment stripped from volumes.cache" "true" "$val"

val="$(carranca_config_get policy.docs_before_code "$CONFIG")"
assert_eq "nested key 'policy.docs_before_code' reads correctly" "warn" "$val"

val="$(carranca_config_get policy.tests_before_impl "$CONFIG")"
assert_eq "nested key 'policy.tests_before_impl' reads correctly" "off" "$val"

val="$(carranca_config_get runtime.network "$CONFIG")"
assert_eq "nested key 'runtime.network' reads correctly" "true" "$val"

val="$(carranca_config_get runtime.engine "$CONFIG")"
assert_eq "nested key 'runtime.engine' reads correctly" "auto" "$val"

val="$(carranca_config_get nonexistent "$CONFIG")"
assert_eq "missing flat key returns empty" "" "$val"

val="$(carranca_config_get runtime.nonexistent "$CONFIG")"
assert_eq "missing nested key returns empty" "" "$val"

mapfile -t names < <(carranca_config_agent_names "$CONFIG")
assert_eq "agent names list has 2 items" "2" "${#names[@]}"
assert_eq "agent names[0]" "codex" "${names[0]}"
assert_eq "agent names[1]" "shell" "${names[1]}"

count="$(carranca_config_agent_count "$CONFIG")"
assert_eq "agent count reads correctly" "2" "$count"

index="$(carranca_config_agent_index shell "$CONFIG")"
assert_eq "agent index resolves by name" "1" "$index"

val="$(carranca_config_agent_field_by_index 0 name "$CONFIG")"
assert_eq "agent field by index reads name" "codex" "$val"

val="$(carranca_config_agent_field shell command "$CONFIG")"
assert_eq "agent field by name reads command" 'bash -c "echo test"' "$val"

val="$(carranca_config_default_agent_name "$CONFIG")"
assert_eq "default agent is first entry" "codex" "$val"

val="$(carranca_config_resolve_agent_name "" "$CONFIG")"
assert_eq "empty agent selection resolves to default" "codex" "$val"

val="$(carranca_config_resolve_agent_name shell "$CONFIG")"
assert_eq "named agent selection resolves directly" "shell" "$val"

val="$(carranca_config_agent_driver_for codex "$CONFIG")"
assert_eq "explicit codex adapter resolves to codex driver" "codex" "$val"

val="$(carranca_config_agent_driver_for shell "$CONFIG")"
assert_eq "default adapter resolves to stdin for custom command" "stdin" "$val"

mapfile -t items < <(carranca_config_get_list volumes.extra "$CONFIG")
assert_eq "volumes.extra list has 2 items" "2" "${#items[@]}"
# shellcheck disable=SC2088
assert_eq "volumes.extra[0]" "~/.ssh:/home/carranca/.ssh:ro" "${items[0]}"
# shellcheck disable=SC2088
assert_eq "volumes.extra[1]" "~/docs:/reference:ro" "${items[1]}"

mapfile -t items < <(carranca_config_get_list watched_paths "$CONFIG")
assert_eq "watched_paths list has 2 items" "2" "${#items[@]}"
assert_eq "watched_paths[0]" ".env" "${items[0]}"
assert_eq "watched_paths[1]" "secrets/" "${items[1]}"

mapfile -t items < <(carranca_config_get_list runtime.cap_add "$CONFIG")
assert_eq "runtime.cap_add list has 2 items" "2" "${#items[@]}"
assert_eq "runtime.cap_add[0]" "SYS_PTRACE" "${items[0]}"
assert_eq "runtime.cap_add[1]" "NET_ADMIN" "${items[1]}"

cat > "$TMPDIR/no-caps.yml" <<'EOF'
agents:
  - name: codex
    adapter: codex
    command: codex
EOF
mapfile -t items < <(carranca_config_get_list runtime.cap_add "$TMPDIR/no-caps.yml" 2>/dev/null || true)
assert_eq "missing runtime.cap_add returns empty list" "0" "${#items[@]}"

cat > "$TMPDIR/opencode.yml" <<'EOF'
agents:
  - name: opencode
    adapter: opencode
    command: opencode
  - name: auto-opencode
    adapter: default
    command: opencode --fast
EOF

val="$(carranca_config_agent_driver_for opencode "$TMPDIR/opencode.yml")"
assert_eq "explicit opencode adapter resolves to opencode driver" "opencode" "$val"

val="$(carranca_config_agent_driver_for auto-opencode "$TMPDIR/opencode.yml")"
assert_eq "default adapter resolves to opencode driver for opencode command" "opencode" "$val"

cd "$TMPDIR"
rc=0; (carranca_config_validate 2>/dev/null) || rc=$?
assert_eq "validation passes for valid config" "0" "$rc"

cat > ".carranca.yml" <<'EOF'
agents:
  - name: codex
    adapter: codex
runtime:
  engine: auto
  network: true
EOF

rc=0; (carranca_config_validate 2>/dev/null) || rc=$?
assert_eq "validation fails when agents[name].command is missing" "1" "$rc"

cat > ".carranca.yml" <<'EOF'
runtime:
  engine: auto
  network: true
EOF

rc=0; (carranca_config_validate 2>/dev/null) || rc=$?
assert_eq "validation fails when agents is missing" "1" "$rc"

cat > ".carranca.yml" <<'EOF'
agents:
  - name: codex
    adapter: invalid
    command: codex
runtime:
  engine: auto
EOF

rc=0; (carranca_config_validate 2>/dev/null) || rc=$?
assert_eq "validation fails for unsupported agent adapter" "1" "$rc"

cat > ".carranca.yml" <<'EOF'
agents:
  - name: codex
    adapter: codex
    command: codex
  - name: codex
    adapter: codex
    command: codex --fast
runtime:
  engine: auto
EOF

rc=0; (carranca_config_validate 2>/dev/null) || rc=$?
assert_eq "validation fails for duplicate agent names" "1" "$rc"

rc=0; carranca_config_resolve_agent_name missing ".carranca.yml" >/dev/null 2>&1 || rc=$?
assert_eq "resolving an unknown agent fails" "1" "$rc"

cat > ".carranca.yml" <<'EOF'
agents:
  - name: codex
    adapter: codex
    command: codex
runtime:
  engine: nerdctl
EOF

rc=0; (carranca_config_validate 2>/dev/null) || rc=$?
assert_eq "validation fails for unsupported runtime.engine" "1" "$rc"

# --- Global config fallback tests ---

GLOBAL_CONFIG="$TMPDIR/global-config.yml"
cat > "$GLOBAL_CONFIG" <<'EOF'
runtime:
  engine: podman
  network: false
  cap_add:
    - SYS_PTRACE
volumes:
  cache: false
  extra:
    - ~/global-mount:/data:ro
EOF

# Project config without runtime settings
PROJECT_CONFIG="$TMPDIR/project-no-runtime.yml"
cat > "$PROJECT_CONFIG" <<'EOF'
agents:
  - name: codex
    adapter: codex
    command: codex
EOF

# Override global config path for testing
CARRANCA_GLOBAL_CONFIG="$GLOBAL_CONFIG"
CARRANCA_CONFIG_FILE="$PROJECT_CONFIG"

val="$(carranca_config_get_with_global runtime.network)"
assert_eq "global fallback: runtime.network from global" "false" "$val"

val="$(carranca_config_get_with_global runtime.engine)"
assert_eq "global fallback: runtime.engine from global" "podman" "$val"

val="$(carranca_config_get_with_global volumes.cache)"
assert_eq "global fallback: volumes.cache from global" "false" "$val"

mapfile -t items < <(carranca_config_get_list_with_global runtime.cap_add)
assert_eq "global fallback: cap_add list from global" "1" "${#items[@]}"
assert_eq "global fallback: cap_add[0] from global" "SYS_PTRACE" "${items[0]}"

mapfile -t items < <(carranca_config_get_list_with_global volumes.extra)
assert_eq "global fallback: volumes.extra from global" "1" "${#items[@]}"

# Project config overrides global
PROJECT_WITH_RUNTIME="$TMPDIR/project-with-runtime.yml"
cat > "$PROJECT_WITH_RUNTIME" <<'EOF'
agents:
  - name: codex
    adapter: codex
    command: codex
runtime:
  network: true
  cap_add:
    - NET_ADMIN
volumes:
  cache: true
EOF

CARRANCA_CONFIG_FILE="$PROJECT_WITH_RUNTIME"

val="$(carranca_config_get_with_global runtime.network)"
assert_eq "project overrides global: runtime.network" "true" "$val"

mapfile -t items < <(carranca_config_get_list_with_global runtime.cap_add)
assert_eq "project overrides global: cap_add uses project list" "1" "${#items[@]}"
assert_eq "project overrides global: cap_add[0]" "NET_ADMIN" "${items[0]}"

val="$(carranca_config_get_with_global volumes.cache)"
assert_eq "project overrides global: volumes.cache" "true" "$val"

# Policy key absent from both configs returns empty
val="$(carranca_config_get_with_global policy.docs_before_code)"
assert_eq "policy key absent from both configs returns empty" "" "$val"

# Restore defaults for any subsequent tests
CARRANCA_CONFIG_FILE=".carranca.yml"
CARRANCA_GLOBAL_CONFIG="${CARRANCA_CONFIG_DIR:-$HOME/.config/carranca}/config.yml"

# --- Parser compatibility check tests ---

COMPAT_CONFIG="$TMPDIR/compat-test.yml"
cat > "$COMPAT_CONFIG" <<'EOF'
agents:
  - name: codex
    adapter: codex
    command: codex
runtime:
  network: true
EOF

# Save and force awk parser
_save_has_yq="$_CARRANCA_HAS_YQ"
_CARRANCA_HAS_YQ="no"

# Simple config should produce no warnings
compat_output="$(carranca_config_check_parser_compatibility "$COMPAT_CONFIG" 2>&1)"
assert_eq "simple config produces no parser warnings" "" "$compat_output"

# Config with multi-line strings should warn
cat > "$COMPAT_CONFIG" <<'EOF'
agents:
  - name: codex
    adapter: codex
    command: codex
runtime:
  extra_flags: |
    --gpus all
    --shm-size 2g
EOF

compat_output="$(carranca_config_check_parser_compatibility "$COMPAT_CONFIG" 2>&1)"
assert_contains "multi-line string warning emitted" "multi-line strings" "$compat_output"

# --- Fail-closed: security-critical keys without yq must abort ---

# Config with runtime.network.default (filtered network) should fail without yq
cat > "$COMPAT_CONFIG" <<'EOF'
agents:
  - name: codex
    adapter: codex
    command: codex
runtime:
  network:
    default: deny
    allow:
      - api.example.com:443
EOF

rc=0; carranca_config_check_parser_compatibility "$COMPAT_CONFIG" 2>/dev/null || rc=$?
assert_eq "security-critical network keys cause non-zero exit without yq" "1" "$rc"

compat_output="$(carranca_config_check_parser_compatibility "$COMPAT_CONFIG" 2>&1 || true)"
assert_contains "security-critical error message emitted for network keys" "Security configuration requires 'yq'" "$compat_output"

# Config with policy.resource_limits should fail without yq
cat > "$COMPAT_CONFIG" <<'EOF'
agents:
  - name: codex
    adapter: codex
    command: codex
runtime:
  network: true
policy:
  resource_limits:
    memory: 512m
    cpus: "2"
EOF

rc=0; carranca_config_check_parser_compatibility "$COMPAT_CONFIG" 2>/dev/null || rc=$?
assert_eq "security-critical resource_limits keys cause non-zero exit without yq" "1" "$rc"

# Config with policy.filesystem should fail without yq
cat > "$COMPAT_CONFIG" <<'EOF'
agents:
  - name: codex
    adapter: codex
    command: codex
runtime:
  network: true
policy:
  filesystem:
    enforce_watched_paths: true
EOF

rc=0; carranca_config_check_parser_compatibility "$COMPAT_CONFIG" 2>/dev/null || rc=$?
assert_eq "security-critical filesystem keys cause non-zero exit without yq" "1" "$rc"

# Config without security-critical keys should still pass (return 0)
cat > "$COMPAT_CONFIG" <<'EOF'
agents:
  - name: codex
    adapter: codex
    command: codex
runtime:
  network: true
  engine: auto
volumes:
  cache: true
EOF

rc=0; carranca_config_check_parser_compatibility "$COMPAT_CONFIG" 2>/dev/null || rc=$?
assert_eq "non-security config without yq still passes" "0" "$rc"

# Restore
_CARRANCA_HAS_YQ="$_save_has_yq"

# --- Parser parity test (only runs when yq is available) ---

if carranca_config_has_yq; then
  PARITY_CONFIG="$TMPDIR/parity.yml"
  cat > "$PARITY_CONFIG" <<'EOF'
agents:
  - name: codex
    adapter: codex
    command: codex --model gpt-5.4
runtime:
  engine: auto
  network: true
  cap_add:
    - SYS_PTRACE
    - NET_ADMIN
volumes:
  cache: true
  extra:
    - ~/.ssh:/home/carranca/.ssh:ro
watched_paths:
  - .env
  - secrets/
EOF

  # Test scalar values
  _CARRANCA_HAS_YQ="yes"
  yq_val="$(_carranca_config_get_yq runtime.network "$PARITY_CONFIG")"
  _CARRANCA_HAS_YQ="no"
  awk_val="$(carranca_config_get runtime.network "$PARITY_CONFIG")"
  assert_eq "parser parity: runtime.network" "$yq_val" "$awk_val"

  _CARRANCA_HAS_YQ="yes"
  yq_val="$(_carranca_config_get_yq runtime.engine "$PARITY_CONFIG")"
  _CARRANCA_HAS_YQ="no"
  awk_val="$(carranca_config_get runtime.engine "$PARITY_CONFIG")"
  assert_eq "parser parity: runtime.engine" "$yq_val" "$awk_val"

  _CARRANCA_HAS_YQ="yes"
  yq_val="$(_carranca_config_get_yq runtime.network "$GLOBAL_CONFIG")"
  assert_eq "yq parser preserves boolean false values" "false" "$yq_val"

  # Test list values
  _CARRANCA_HAS_YQ="yes"
  mapfile -t yq_items < <(_carranca_config_get_list_yq runtime.cap_add "$PARITY_CONFIG")
  _CARRANCA_HAS_YQ="no"
  mapfile -t awk_items < <(carranca_config_get_list runtime.cap_add "$PARITY_CONFIG")
  assert_eq "parser parity: cap_add count" "${#yq_items[@]}" "${#awk_items[@]}"
  assert_eq "parser parity: cap_add[0]" "${yq_items[0]}" "${awk_items[0]}"
  assert_eq "parser parity: cap_add[1]" "${yq_items[1]}" "${awk_items[1]}"

  _CARRANCA_HAS_YQ="$_save_has_yq"
else
  echo "  SKIP: parser parity tests (yq not installed)"
fi

# --- Edge case: both configs missing ---
_save_config="$CARRANCA_CONFIG_FILE"
_save_global="$CARRANCA_GLOBAL_CONFIG"
CARRANCA_CONFIG_FILE="/tmp/nonexistent-project-$$.yml"
CARRANCA_GLOBAL_CONFIG="/tmp/nonexistent-global-$$.yml"

val="$(carranca_config_get_with_global runtime.network)"
assert_eq "both configs missing: scalar returns empty" "" "$val"

items="$(carranca_config_get_list_with_global runtime.cap_add 2>/dev/null || true)"
assert_eq "both configs missing: list returns empty" "" "$items"

CARRANCA_CONFIG_FILE="$_save_config"
CARRANCA_GLOBAL_CONFIG="$_save_global"

# --- Test carranca_config_validate_values ---

VALIDATE_CONFIG="$TMPDIR/validate.yml"

# Valid network boolean
cat > "$VALIDATE_CONFIG" <<'EOF'
agents:
  - name: codex
    command: codex
runtime:
  network: true
EOF
rc=0; carranca_config_validate_values "$VALIDATE_CONFIG" 2>/dev/null || rc=$?
assert_eq "validate_values accepts valid network boolean" "0" "$rc"

# Invalid network string (run in subshell — carranca_die calls exit)
cat > "$VALIDATE_CONFIG" <<'EOF'
agents:
  - name: codex
    command: codex
runtime:
  network: maybe
EOF
rc=0; (carranca_config_validate_values "$VALIDATE_CONFIG" 2>/dev/null) || rc=$?
assert_eq "validate_values rejects invalid network value" "1" "$rc"

# Invalid max_duration
cat > "$VALIDATE_CONFIG" <<'EOF'
agents:
  - name: codex
    command: codex
policy:
  max_duration: -5
EOF
rc=0; (carranca_config_validate_values "$VALIDATE_CONFIG" 2>/dev/null) || rc=$?
assert_eq "validate_values rejects negative max_duration" "1" "$rc"

# Invalid cap_add entry
cat > "$VALIDATE_CONFIG" <<'EOF'
agents:
  - name: codex
    command: codex
runtime:
  cap_add:
    - invalid_lowercase
EOF
rc=0; (carranca_config_validate_values "$VALIDATE_CONFIG" 2>/dev/null) || rc=$?
assert_eq "validate_values rejects lowercase cap_add" "1" "$rc"

# --- Test CARRANCA_CONFIG_FILE env var override ---

ENV_OVERRIDE_CONFIG="$TMPDIR/custom-config.yml"
cat > "$ENV_OVERRIDE_CONFIG" <<'EOF'
agents:
  - name: custom-agent
    adapter: stdin
    command: echo hello
runtime:
  network: false
EOF

_save_config="$CARRANCA_CONFIG_FILE"
CARRANCA_CONFIG_FILE="$ENV_OVERRIDE_CONFIG"

val="$(carranca_config_get runtime.network)"
assert_eq "env override: reads from custom config file" "false" "$val"

name="$(carranca_config_agent_names)"
assert_eq "env override: reads agent from custom config" "custom-agent" "$name"

CARRANCA_CONFIG_FILE="$_save_config"

# --- Test Python-like fake yq rejection & awk fallback ---

FAKE_YQ_BIN="$TMPDIR/fake-yq-bin"
mkdir -p "$FAKE_YQ_BIN"
cat > "$FAKE_YQ_BIN/yq" <<'EOF'
#!/usr/bin/env bash
# Simulate kislyuk Python yq which does not support Go yq v4 `eval`
if [ "${1:-}" = "eval" ]; then
  echo "usage: yq [options] jq_filter [file ...]" >&2
  exit 2
fi
exit 0
EOF
chmod +x "$FAKE_YQ_BIN/yq"

_save_path="$PATH"
_save_has_yq="$_CARRANCA_HAS_YQ"
PATH="$FAKE_YQ_BIN:$PATH"
_CARRANCA_HAS_YQ=""

rc=0
carranca_config_has_yq || rc=$?
assert_eq "Python-like yq causes carranca_config_has_yq to return false" "1" "$rc"
assert_eq "Python-like yq sets _CARRANCA_HAS_YQ=no" "no" "$_CARRANCA_HAS_YQ"

PYTHON_YQ_CFG="$TMPDIR/python-yq.yml"
cat > "$PYTHON_YQ_CFG" <<'EOF'
agents:
  - name: codex
    command: codex
runtime:
  network: true
EOF

val="$(carranca_config_get runtime.network "$PYTHON_YQ_CFG")"
assert_eq "awk fallback works cleanly when Python-like yq is on PATH" "true" "$val"

PATH="$_save_path"
_CARRANCA_HAS_YQ="$_save_has_yq"

# --- Test 4-space indented agents with Go yq v4 ---

if carranca_config_has_yq; then
  FOUR_SPACE_CONFIG="$TMPDIR/four-space.yml"
  cat > "$FOUR_SPACE_CONFIG" <<'EOF'
agents:
    - name: indented-codex
      adapter: codex
      command: codex --model gpt-5.4
    - name: indented-shell
      adapter: stdin
      command: bash
runtime:
    engine: auto
EOF

  mapfile -t fs_names < <(carranca_config_agent_names "$FOUR_SPACE_CONFIG")
  assert_eq "4-space agents count with yq" "2" "${#fs_names[@]}"
  assert_eq "4-space agents[0] with yq" "indented-codex" "${fs_names[0]}"
  assert_eq "4-space agents[1] with yq" "indented-shell" "${fs_names[1]}"

  fs_cmd="$(carranca_config_agent_field indented-codex command "$FOUR_SPACE_CONFIG")"
  assert_eq "4-space agent field with yq" "codex --model gpt-5.4" "$fs_cmd"
fi

# --- Test policy.max_duration: 0 passes validation ---

cat > "$VALIDATE_CONFIG" <<'EOF'
agents:
  - name: codex
    command: codex
policy:
  max_duration: 0
EOF
rc=0; (carranca_config_validate_values "$VALIDATE_CONFIG" 2>/dev/null) || rc=$?
assert_eq "validate_values accepts max_duration: 0" "0" "$rc"

# --- Test standalone sourcing of config.sh + carranca_config_validate ---

STANDALONE_CFG="$TMPDIR/standalone.yml"
cat > "$STANDALONE_CFG" <<'EOF'
agents:
  - name: codex
    adapter: codex
    command: codex
runtime:
  engine: podman
  network: true
EOF
rc=0
bash -c '
  source "$1/cli/lib/common.sh"
  source "$1/cli/lib/config.sh"
  carranca_config_validate "$2" 2>/dev/null
' _ "$SCRIPT_DIR" "$STANDALONE_CFG" || rc=$?
assert_eq "standalone config.sh validate works without pre-sourcing runtime.sh" "0" "$rc"

# --- Test carranca_config_network_mode global config fallback ---

_save_config="$CARRANCA_CONFIG_FILE"
_save_global="$CARRANCA_GLOBAL_CONFIG"

NET_PROJ="$TMPDIR/net-proj.yml"
NET_GLOBAL_FALSE="$TMPDIR/net-global-false.yml"
NET_GLOBAL_FILTERED="$TMPDIR/net-global-filtered.yml"

cat > "$NET_PROJ" <<'EOF'
agents:
  - name: codex
    command: codex
EOF
cat > "$NET_GLOBAL_FALSE" <<'EOF'
runtime:
  network: false
EOF
cat > "$NET_GLOBAL_FILTERED" <<'EOF'
runtime:
  network:
    default: deny
    allow:
      - api.anthropic.com:443
EOF

CARRANCA_CONFIG_FILE="$NET_PROJ"
CARRANCA_GLOBAL_CONFIG="$NET_GLOBAL_FALSE"
assert_eq "network_mode falls back to global runtime.network: false" "none" "$(carranca_config_network_mode)"

if carranca_config_has_yq; then
  CARRANCA_GLOBAL_CONFIG="$NET_GLOBAL_FILTERED"
  assert_eq "network_mode falls back to global runtime.network.default: deny" "filtered" "$(carranca_config_network_mode)"
fi

# Project override beats global
NET_PROJ_TRUE="$TMPDIR/net-proj-true.yml"
cat > "$NET_PROJ_TRUE" <<'EOF'
agents:
  - name: codex
    command: codex
runtime:
  network: true
EOF
CARRANCA_CONFIG_FILE="$NET_PROJ_TRUE"
CARRANCA_GLOBAL_CONFIG="$NET_GLOBAL_FALSE"
assert_eq "network_mode project runtime.network: true overrides global false" "full" "$(carranca_config_network_mode)"

CARRANCA_CONFIG_FILE="$_save_config"
CARRANCA_GLOBAL_CONFIG="$_save_global"

# --- Test carranca_config_merge_proposal (yq and awk fallback) ---

ORIG_MERGE="$TMPDIR/orig-merge.yml"
PROP_MERGE="$TMPDIR/prop-merge.yml"

cat > "$ORIG_MERGE" <<'EOF'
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
      - registry.npmjs.org:443
  seccomp_profile: default
volumes:
  cache: true
policy:
  docs_before_code: enforce
  max_duration: 600
watched_paths:
  - .env
  - secrets/
observability:
  independent_observer: true
environment:
  passthrough:
    - OPENAI_API_KEY
custom_section:
  keep_me: yes
EOF

cat > "$PROP_MERGE" <<'EOF'
agents:
  - name: codex
    adapter: codex
    command: codex --model o3
  - name: claude
    adapter: claude
    command: claude
runtime:
  engine: podman
  network: true
  seccomp_profile: default
volumes:
  cache: false
policy:
  docs_before_code: off
  max_duration: 999999
injected_bad_section:
  foo: bar
EOF

_verify_merged_config() {
  local label="$1"
  local merged="$2"

  assert_eq "$label: proposed agent[0] command kept" "codex --model o3" "$(carranca_config_agent_field codex command "$merged")"
  assert_eq "$label: proposed agent[1] added" "claude" "$(carranca_config_agent_field claude command "$merged")"
  assert_eq "$label: proposed runtime.engine kept" "podman" "$(carranca_config_get runtime.engine "$merged")"
  assert_eq "$label: proposed volumes.cache kept" "false" "$(carranca_config_get volumes.cache "$merged")"

  assert_eq "$label: original policy.docs_before_code preserved" "enforce" "$(carranca_config_get policy.docs_before_code "$merged")"
  assert_eq "$label: original policy.max_duration preserved" "600" "$(carranca_config_get policy.max_duration "$merged")"

  mapfile -t wp < <(carranca_config_get_list watched_paths "$merged")
  assert_eq "$label: original watched_paths count preserved" "2" "${#wp[@]}"
  assert_eq "$label: original watched_paths[1] preserved" "secrets/" "${wp[1]}"

  assert_eq "$label: original observability preserved" "true" "$(carranca_config_get observability.independent_observer "$merged")"

  mapfile -t ep < <(carranca_config_get_list environment.passthrough "$merged")
  assert_eq "$label: original environment.passthrough preserved" "OPENAI_API_KEY" "${ep[0]}"
  assert_eq "$label: original custom_section preserved" "yes" "$(carranca_config_get custom_section.keep_me "$merged")"
  assert_eq "$label: disallowed injected section dropped" "" "$(carranca_config_get injected_bad_section.foo "$merged")"

  local merged_content
  merged_content="$(cat "$merged")"
  assert_contains "$label: original runtime.network.default preserved" "default: deny" "$merged_content"
  assert_contains "$label: original runtime.network allowlist preserved" "api.anthropic.com:443" "$merged_content"
  assert_not_contains "$label: agent network: true did not overwrite allowlist" "network: true" "$merged_content"
}

if carranca_config_has_yq; then
  MERGED_YQ="$TMPDIR/merged-yq.yml"
  carranca_config_merge_proposal "$ORIG_MERGE" "$PROP_MERGE" "$MERGED_YQ"
  _verify_merged_config "merge(yq)" "$MERGED_YQ"

  # Boolean runtime.network in original can be updated by proposal
  ORIG_BOOL="$TMPDIR/orig-bool.yml"
  PROP_BOOL="$TMPDIR/prop-bool.yml"
  MERGED_BOOL="$TMPDIR/merged-bool.yml"
  cat > "$ORIG_BOOL" <<'EOF'
agents:
  - name: codex
    command: codex
runtime:
  network: true
policy:
  max_duration: 300
EOF
  cat > "$PROP_BOOL" <<'EOF'
agents:
  - name: codex
    command: codex
runtime:
  network: false
EOF
  carranca_config_merge_proposal "$ORIG_BOOL" "$PROP_BOOL" "$MERGED_BOOL"
  assert_eq "merge(yq): boolean runtime.network update kept" "false" "$(carranca_config_get runtime.network "$MERGED_BOOL")"
  assert_eq "merge(yq): policy preserved on boolean config" "300" "$(carranca_config_get policy.max_duration "$MERGED_BOOL")"
fi

# Force awk fallback for merge test
_save_has_yq="$_CARRANCA_HAS_YQ"
_CARRANCA_HAS_YQ="no"
MERGED_AWK="$TMPDIR/merged-awk.yml"
carranca_config_merge_proposal "$ORIG_MERGE" "$PROP_MERGE" "$MERGED_AWK"
_verify_merged_config "merge(awk)" "$MERGED_AWK"

ORIG_BOOL_AWK="$TMPDIR/orig-bool-awk.yml"
PROP_BOOL_AWK="$TMPDIR/prop-bool-awk.yml"
MERGED_BOOL_AWK="$TMPDIR/merged-bool-awk.yml"
cat > "$ORIG_BOOL_AWK" <<'EOF'
agents:
  - name: codex
    command: codex
runtime:
  network: true
policy:
  max_duration: 300
EOF
cat > "$PROP_BOOL_AWK" <<'EOF'
agents:
  - name: codex
    command: codex
runtime:
  network: false
EOF
carranca_config_merge_proposal "$ORIG_BOOL_AWK" "$PROP_BOOL_AWK" "$MERGED_BOOL_AWK"
assert_eq "merge(awk): boolean runtime.network update kept" "false" "$(carranca_config_get runtime.network "$MERGED_BOOL_AWK")"
assert_eq "merge(awk): policy preserved on boolean config" "300" "$(carranca_config_get policy.max_duration "$MERGED_BOOL_AWK")"
_CARRANCA_HAS_YQ="$_save_has_yq"

rm -rf "$TMPDIR"

echo ""
print_results
