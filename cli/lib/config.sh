#!/usr/bin/env bash
# carranca/cli/lib/config.sh — YAML config parsing and validation

CARRANCA_CONFIG_FILE="${CARRANCA_CONFIG_FILE:-.carranca.yml}"
CARRANCA_GLOBAL_CONFIG="${CARRANCA_CONFIG_DIR:-$HOME/.config/carranca}/config.yml"

_CARRANCA_HAS_YQ=""

carranca_config_has_yq() {
  if [ -z "$_CARRANCA_HAS_YQ" ]; then
    if command -v yq >/dev/null 2>&1 && \
       [ "$(printf 'a: 1\n' | yq eval '.a' - 2>/dev/null || true)" = "1" ]; then
      _CARRANCA_HAS_YQ="yes"
    else
      _CARRANCA_HAS_YQ="no"
    fi
  fi
  [ "$_CARRANCA_HAS_YQ" = "yes" ]
}

carranca_config_strip_value() {
  local val="$1"

  if [[ "$val" == \"*\" && ${#val} -ge 2 ]]; then
    val="${val:1:${#val}-2}"
  elif [[ "$val" == \'*\' && ${#val} -ge 2 ]]; then
    val="${val:1:${#val}-2}"
  fi
  printf '%s' "$val"
}

# Read a value from YAML using yq.
# Supports arbitrarily nested keys (e.g., runtime.network, policy.docs_before_code).
_carranca_config_get_yq() {
  local key="$1"
  local file="${2:-$CARRANCA_CONFIG_FILE}"
  local yq_path val

  [ -f "$file" ] || return 1

  # Convert dot-notation to yq path: runtime.network → .runtime.network
  yq_path=".${key}"
  val="$(yq eval "$yq_path" "$file" 2>/dev/null)"

  # yq returns "null" for missing keys
  if [ "$val" = "null" ] || [ -z "$val" ]; then
    return 0
  fi

  printf '%s' "$val"
}

# Read a YAML list using yq.
_carranca_config_get_list_yq() {
  local key="$1"
  local file="${2:-$CARRANCA_CONFIG_FILE}"
  local yq_path

  [ -f "$file" ] || return 1

  yq_path=".${key}"

  # Check if the path exists and is an array
  local node_type
  node_type="$(yq eval "$yq_path | type" "$file" 2>/dev/null || true)"
  if [ "$node_type" != "!!seq" ]; then
    return 0
  fi

  yq eval "$yq_path | .[]" "$file" 2>/dev/null
}

# Read a value from .carranca.yml using grep/awk.
# Supports flat keys (network) and one-level nested keys (runtime.network).
# When yq is available, uses yq for full YAML support.
carranca_config_get() {
  local key="$1"
  local file="${2:-$CARRANCA_CONFIG_FILE}"

  [ -f "$file" ] || return 1

  if carranca_config_has_yq; then
    _carranca_config_get_yq "$key" "$file"
    return
  fi

  # Fallback: awk parser (supports flat and one-level nested keys)
  local val
  if [[ "$key" == *.* ]]; then
    local parent="${key%%.*}"
    local child="${key#*.}"
    val="$(awk -v parent="$parent" -v child="$child" '
      $0 ~ "^"parent":" { in_section=1; next }
      in_section && /^[^ ]/ { in_section=0 }
      in_section && $1 == child":" {
        gsub(/^[[:space:]]*[^:]+:[[:space:]]*/, "")
        sub(/[[:space:]]+#.*$/, "")
        print; exit
      }
    ' "$file")"
  else
    val="$(awk -v key="$key" '
      $1 == key":" {
        gsub(/^[[:space:]]*[^:]+:[[:space:]]*/, "")
        sub(/[[:space:]]+#.*$/, "")
        print; exit
      }
    ' "$file")"
  fi

  carranca_config_strip_value "$val"
}

# Read list items (lines starting with "- ") under a YAML section.
# Supports one-level nested sections (e.g., volumes.extra).
# Outputs one item per line, stripped of the "- " prefix and surrounding quotes.
# When yq is available, uses yq for full YAML support.
carranca_config_get_list() {
  local key="$1"
  local file="${2:-$CARRANCA_CONFIG_FILE}"

  [ -f "$file" ] || return 1

  if carranca_config_has_yq; then
    _carranca_config_get_list_yq "$key" "$file"
    return
  fi

  # Fallback: awk parser
  local parent child
  if [[ "$key" == *.* ]]; then
    parent="${key%%.*}"
    child="${key#*.}"
  else
    parent="$key"
    child=""
  fi

  awk -v parent="$parent" -v child="$child" '
    BEGIN { in_parent=0; in_child=0 }
    $0 ~ "^"parent":" { in_parent=1; next }
    in_parent && /^[^ #]/ { in_parent=0; in_child=0 }
    in_parent && child != "" && $0 ~ "^  "child":" { in_child=1; next }
    in_parent && child != "" && in_child && /^  [^ #-]/ { in_child=0 }
    in_parent && child == "" && /^  - / {
      sub(/^[[:space:]]*- [[:space:]]*/, "")
      gsub(/^["'\''"]|["'\''"]$/, "")
      print
    }
    in_parent && in_child && /^    - / {
      sub(/^[[:space:]]*- [[:space:]]*/, "")
      gsub(/^["'\''"]|["'\''"]$/, "")
      print
    }
  ' "$file"
}

# Warn about YAML features that the awk fallback parser cannot handle.
# Called during config validation when yq is not available.
carranca_config_check_parser_compatibility() {
  local file="${1:-$CARRANCA_CONFIG_FILE}"

  # If yq is available, no compatibility concerns
  carranca_config_has_yq && return 0

  [ -f "$file" ] || return 0

  local issues=0

  # Check for multi-line strings (| or >)
  if grep -qE '^[[:space:]]+[a-zA-Z_]+:[[:space:]]*[|>]' "$file" 2>/dev/null; then
    carranca_log warn "Config uses multi-line strings (| or >) which the built-in parser cannot handle. Install yq for full YAML support."
    issues=$((issues + 1))
  fi

  # Check for YAML anchors (&) and aliases (*)
  if grep -qE '(&[a-zA-Z_]+|<<:[[:space:]]*\*[a-zA-Z_]+)' "$file" 2>/dev/null; then
    carranca_log warn "Config uses YAML anchors/aliases which the built-in parser cannot handle. Install yq for full YAML support."
    issues=$((issues + 1))
  fi

  # Check for deeply nested keys (3+ levels of indentation with values)
  if grep -qE '^[[:space:]]{6,}[a-zA-Z_]+:' "$file" 2>/dev/null; then
    carranca_log warn "Config uses deep nesting (3+ levels) which the built-in parser may not handle correctly. Install yq for full YAML support."
    issues=$((issues + 1))
  fi

  # Fail closed: security-critical nested keys require yq for correct parsing.
  # The awk fallback cannot reliably parse 2+-level nesting; misparse here
  # could silently weaken network isolation, filesystem, or resource policies.
  local security_key_prefixes=(
    "runtime.network.default"
    "runtime.network.allow"
    "policy.filesystem."
    "policy.resource_limits."
  )
  local yaml_prefixes=(
    "network:"       # under runtime: → network: → default:/allow:
    "filesystem:"    # under policy: → filesystem:
    "resource_limits:" # under policy: → resource_limits:
  )
  local found_security_keys=0
  local prefix
  for prefix in "${yaml_prefixes[@]}"; do
    if grep -qE "^[[:space:]]+${prefix}" "$file" 2>/dev/null; then
      # Confirm parent context to reduce false positives
      case "$prefix" in
        "network:")
          # Only flag if there are nested keys under runtime.network (default/allow)
          if grep -qE '^[[:space:]]+(default|allow):' "$file" 2>/dev/null; then
            found_security_keys=1
            break
          fi
          ;;
        *)
          found_security_keys=1
          break
          ;;
      esac
    fi
  done

  if [ "$found_security_keys" -eq 1 ]; then
    carranca_log error "ERROR: Security configuration requires 'yq' for correct parsing. Install yq or flatten the config. Refusing to proceed with potentially incorrect security settings."
    return 1
  fi

  return 0
}

# Read a config value with global fallback.
# Project config (.carranca.yml) takes precedence over global config.
# Only runtime.* and volumes.* keys are eligible for global fallback.
carranca_config_get_with_global() {
  local key="$1"
  local val

  # Always try project config first
  val="$(carranca_config_get "$key" "$CARRANCA_CONFIG_FILE" 2>/dev/null || true)"
  if [ -n "$val" ]; then
    printf '%s' "$val"
    return 0
  fi

  # Fall back to global only for runtime.* and volumes.* keys
  case "$key" in
    runtime.*|volumes.*|observability.*|policy.*)
      val="$(carranca_config_get "$key" "$CARRANCA_GLOBAL_CONFIG" 2>/dev/null || true)"
      if [ -n "$val" ]; then
        printf '%s' "$val"
        return 0
      fi
      ;;
  esac

  return 0
}

# Read a config list with global fallback.
# If the project config has the list, use it entirely. Otherwise fall back to global.
carranca_config_get_list_with_global() {
  local key="$1"
  local items

  # Try project config first
  items="$(carranca_config_get_list "$key" "$CARRANCA_CONFIG_FILE" 2>/dev/null || true)"
  if [ -n "$items" ]; then
    printf '%s\n' "$items"
    return 0
  fi

  # Fall back to global only for runtime.*, volumes.*, observability.*, and policy.* keys
  case "$key" in
    runtime.*|volumes.*|observability.*|policy.*)
      items="$(carranca_config_get_list "$key" "$CARRANCA_GLOBAL_CONFIG" 2>/dev/null || true)"
      if [ -n "$items" ]; then
        printf '%s\n' "$items"
        return 0
      fi
      ;;
  esac

  return 0
}

carranca_config_agent_names() {
  local file="${1:-$CARRANCA_CONFIG_FILE}"

  [ -f "$file" ] || return 1

  if carranca_config_has_yq; then
    yq eval '(.agents // [])[] | .name // ""' "$file" 2>/dev/null
    return
  fi

  awk '
    /^agents:/ { in_agents=1; next }
    in_agents && /^[^ ]/ { in_agents=0 }
    !in_agents { next }

    /^  - / {
      line=$0
      sub(/^  -[[:space:]]*/, "", line)
      if (line ~ /^name:[[:space:]]*/) {
        sub(/^name:[[:space:]]*/, "", line)
        sub(/[[:space:]]+#.*$/, "", line)
        gsub(/^["'\''"]|["'\''"]$/, "", line)
        print line
      }
      next
    }

    /^    name:/ {
      line=$0
      sub(/^    name:[[:space:]]*/, "", line)
      sub(/[[:space:]]+#.*$/, "", line)
      gsub(/^["'\''"]|["'\''"]$/, "", line)
      print line
    }
  ' "$file"
}

carranca_config_agent_count() {
  local file="${1:-$CARRANCA_CONFIG_FILE}"
  local count=0

  while IFS= read -r _name; do
    count=$((count + 1))
  done < <(carranca_config_agent_names "$file")

  printf '%s' "$count"
}

carranca_config_agent_index() {
  local agent_name="$1"
  local file="${2:-$CARRANCA_CONFIG_FILE}"
  local idx=0
  local name

  while IFS= read -r name; do
    if [ "$name" = "$agent_name" ]; then
      printf '%s' "$idx"
      return 0
    fi
    idx=$((idx + 1))
  done < <(carranca_config_agent_names "$file")

  return 1
}

carranca_config_agent_field_by_index() {
  local index="$1"
  local field="$2"
  local file="${3:-$CARRANCA_CONFIG_FILE}"
  local val

  [ -f "$file" ] || return 1

  if carranca_config_has_yq; then
    val="$(yq eval ".agents[$index].$field" "$file" 2>/dev/null)"
    if [ "$val" != "null" ] && [ -n "$val" ]; then
      printf '%s' "$val"
    fi
    return 0
  fi

  val="$(awk -v target="$index" -v field="$field" '
    /^agents:/ { in_agents=1; next }
    in_agents && /^[^ ]/ { in_agents=0 }
    !in_agents { next }

    /^  - / {
      current_idx += 1
      line=$0
      sub(/^  -[[:space:]]*/, "", line)
      if (current_idx - 1 == target && line ~ ("^" field ":[[:space:]]*")) {
        sub(("^" field ":[[:space:]]*"), "", line)
        sub(/[[:space:]]+#.*$/, "", line)
        print line
        exit
      }
      next
    }

    current_idx - 1 == target && $0 ~ ("^    " field ":[[:space:]]*") {
      line=$0
      sub(("^    " field ":[[:space:]]*"), "", line)
      sub(/[[:space:]]+#.*$/, "", line)
      print line
      exit
    }
  ' "$file")"

  carranca_config_strip_value "$val"
}

carranca_config_agent_field() {
  local agent_name="$1"
  local field="$2"
  local file="${3:-$CARRANCA_CONFIG_FILE}"
  local index

  index="$(carranca_config_agent_index "$agent_name" "$file")" || return 1
  carranca_config_agent_field_by_index "$index" "$field" "$file"
}

carranca_config_default_agent_name() {
  local file="${1:-$CARRANCA_CONFIG_FILE}"
  carranca_config_agent_names "$file" | head -1
}

carranca_config_resolve_agent_name() {
  local requested_name="${1:-}"
  local file="${2:-$CARRANCA_CONFIG_FILE}"
  local resolved_name

  if [ -n "$requested_name" ]; then
    carranca_config_agent_index "$requested_name" "$file" >/dev/null 2>&1 || return 1
    printf '%s' "$requested_name"
    return 0
  fi

  resolved_name="$(carranca_config_default_agent_name "$file")"
  [ -n "$resolved_name" ] || return 1
  printf '%s' "$resolved_name"
}

carranca_config_agent_driver_for() {
  local agent_name="$1"
  local file="${2:-$CARRANCA_CONFIG_FILE}"
  local adapter agent_command cmd

  adapter="$(carranca_config_agent_field "$agent_name" adapter "$file")"
  agent_command="$(carranca_config_agent_field "$agent_name" command "$file")"
  cmd="${agent_command%% *}"

  case "$adapter" in
    ""|default)
      case "$cmd" in
        claude) printf '%s' "claude" ;;
        codex) printf '%s' "codex" ;;
        opencode) printf '%s' "opencode" ;;
        *) printf '%s' "stdin" ;;
      esac
      ;;
    claude|codex|opencode|stdin)
      printf '%s' "$adapter"
      ;;
    *)
      return 1
      ;;
  esac
}

# Helper: inspect a single config file for network mode.
# Prints "filtered", "none", or "full" and returns 0 if runtime.network is
# configured in $file; returns 1 if runtime.network is absent.
_carranca_config_network_mode_file() {
  local file="$1"
  local net_default net_val

  [ -f "$file" ] || return 1

  net_default="$(carranca_config_get runtime.network.default "$file" 2>/dev/null || true)"
  if [ "$net_default" = "deny" ]; then
    printf '%s' "filtered"
    return 0
  fi

  net_val="$(carranca_config_get runtime.network "$file" 2>/dev/null || true)"
  case "$net_val" in
    false)
      printf '%s' "none"
      return 0
      ;;
    "")
      if [ -n "$net_default" ]; then
        printf '%s' "full"
        return 0
      fi
      return 1
      ;;
    *)
      printf '%s' "full"
      return 0
      ;;
  esac
}

# Detect network config mode: "full", "none", or "filtered".
# "full"     — runtime.network: true (or absent)
# "none"     — runtime.network: false
# "filtered" — runtime.network.default: deny with allow-list
# When called without an explicit file argument, falls back to $CARRANCA_GLOBAL_CONFIG.
carranca_config_network_mode() {
  if [ "$#" -gt 0 ] && [ -n "$1" ]; then
    _carranca_config_network_mode_file "$1" || printf '%s' "full"
    return 0
  fi

  _carranca_config_network_mode_file "$CARRANCA_CONFIG_FILE" && return 0
  _carranca_config_network_mode_file "$CARRANCA_GLOBAL_CONFIG" && return 0
  printf '%s' "full"
}

# Validate configuration values for correctness and safety.
# Called after structural validation to catch bad values early.
carranca_config_validate_values() {
  local file="${1:-$CARRANCA_CONFIG_FILE}"

  # --- runtime.network: must be true, false, or an object (has sub-keys) ---
  local net_val
  net_val="$(carranca_config_get runtime.network "$file" 2>/dev/null || true)"
  if [ -n "$net_val" ]; then
    case "$net_val" in
      true|false) ;;  # valid booleans
      *)
        # Check if it's an object form (has sub-keys like .default)
        local net_default
        net_default="$(carranca_config_get runtime.network.default "$file" 2>/dev/null || true)"
        if [ -z "$net_default" ]; then
          carranca_die "Invalid runtime.network value '$net_val' in $file — must be 'true', 'false', or an object with sub-keys (e.g., runtime.network.default: deny)"
        fi
        ;;
    esac
  fi

  # --- policy.max_duration: must be a non-negative integer (0 = no limit) ---
  local max_dur
  max_dur="$(carranca_config_get policy.max_duration "$file" 2>/dev/null || true)"
  if [ -n "$max_dur" ]; then
    if ! [[ "$max_dur" =~ ^[0-9]+$ ]]; then
      carranca_die "Invalid policy.max_duration value '$max_dur' in $file — must be a non-negative integer (seconds, 0 = no limit)"
    fi
  fi

  # --- runtime.cap_add: entries must be valid Linux capability names ---
  local cap
  while IFS= read -r cap; do
    [ -z "$cap" ] && continue
    if ! [[ "$cap" =~ ^[A-Z_]+$ ]]; then
      carranca_die "Invalid runtime.cap_add entry '$cap' in $file — must be a valid Linux capability name (e.g., SYS_PTRACE, NET_ADMIN)"
    fi
  done < <(carranca_config_get_list runtime.cap_add "$file" 2>/dev/null || true)

  # --- runtime.seccomp_profile: if a path, must point to an existing file ---
  local seccomp
  seccomp="$(carranca_config_get runtime.seccomp_profile "$file" 2>/dev/null || true)"
  if [ -n "$seccomp" ] && [ "$seccomp" != "default" ] && [ "$seccomp" != "strict" ] && [ "$seccomp" != "unconfined" ]; then
    if [ ! -f "$seccomp" ]; then
      carranca_die "runtime.seccomp_profile points to a non-existent file: $seccomp"
    fi
  fi

  # --- runtime.apparmor_profile: if a path (contains /), must point to an existing file ---
  local apparmor
  apparmor="$(carranca_config_get runtime.apparmor_profile "$file" 2>/dev/null || true)"
  if [ -n "$apparmor" ] && [ "$apparmor" != "unconfined" ]; then
    case "$apparmor" in
      /*)
        # Absolute path — must exist as a file
        if [ ! -f "$apparmor" ]; then
          carranca_die "runtime.apparmor_profile points to a non-existent file: $apparmor"
        fi
        ;;
    esac
  fi
}

carranca_config_validate() {
  local file="${1:-$CARRANCA_CONFIG_FILE}"
  local count name command adapter network engine
  declare -A seen_names=()

  [ -f "$file" ] || carranca_die "Config file not found: $file"

  count="$(carranca_config_agent_count "$file")"
  if [ "$count" -eq 0 ]; then
    carranca_die "Missing required config: agents in $file"
  fi

  while IFS= read -r name; do
    [ -n "$name" ] || carranca_die "Invalid agent entry in $file: missing agents[].name"
    if [ -n "${seen_names[$name]+x}" ]; then
      carranca_die "Duplicate agent name in $file: $name"
    fi
    seen_names["$name"]=1

    command="$(carranca_config_agent_field "$name" command "$file")"
    if [ -z "$command" ]; then
      carranca_die "Missing required config: agents[$name].command in $file"
    fi

    adapter="$(carranca_config_agent_field "$name" adapter "$file")"
    if [ -z "$adapter" ]; then
      carranca_log warn "No agents[$name].adapter set in $file, using 'default'"
    elif ! carranca_config_agent_driver_for "$name" "$file" >/dev/null 2>&1; then
      carranca_die "Unsupported agents[$name].adapter in $file: $adapter (expected default, claude, codex, opencode, or stdin)"
    fi
  done < <(carranca_config_agent_names "$file")

  network="$(carranca_config_get runtime.network "$file")"
  if [ -z "$network" ]; then
    carranca_log warn "No runtime.network setting in $file, defaulting to 'true'"
  fi

  engine="$(carranca_config_get runtime.engine "$file")"
  if [ -n "$engine" ]; then
    if ! declare -F carranca_runtime_validate_engine >/dev/null 2>&1; then
      # shellcheck source=runtime.sh
      source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/runtime.sh"
    fi
    if ! carranca_runtime_validate_engine "$engine"; then
      carranca_die "Unsupported runtime.engine in $file: $engine (expected auto, docker, or podman)"
    fi
  fi

  if ! carranca_config_check_parser_compatibility "$file"; then
    carranca_die "Config parser compatibility check failed — aborting"
  fi

  carranca_config_validate_values "$file"

  # Validate environment section if env.sh is loaded
  if declare -F carranca_env_validate >/dev/null 2>&1; then
    carranca_env_validate "$file" || carranca_die "Environment configuration validation failed"
  fi
}

# Merge a config agent proposal with the original config file.
# Takes allowed sections (agents, runtime, volumes) from proposed_yml,
# preserves all other top-level sections from original_yml (policy,
# watched_paths, observability, orchestration, environment, etc.), and
# preserves original runtime.network if it was an object (default/allow).
# Usage: carranca_config_merge_proposal <original_yml> <proposed_yml> <output_yml>
carranca_config_merge_proposal() {
  local original_yml="$1"
  local proposed_yml="$2"
  local output_yml="$3"

  [ -f "$original_yml" ] || return 1
  [ -f "$proposed_yml" ] || return 1
  [ -n "$output_yml" ] || return 1

  mkdir -p "$(dirname "$output_yml")"
  local tmp_out
  tmp_out="$(mktemp "$(dirname "$output_yml")/.merge.XXXXXX")"

  if carranca_config_has_yq; then
    local orig_net_type
    orig_net_type="$(yq eval '.runtime.network | type' "$original_yml" 2>/dev/null || true)"

    if [ "$orig_net_type" = "!!map" ]; then
      if ! yq eval-all '
        (select(fileIndex == 0) | .runtime.network) as $net |
        (select(fileIndex == 0) | del(.agents, .runtime, .volumes)) as $kept |
        (select(fileIndex == 1) | pick(["agents", "runtime", "volumes"])) as $allowed |
        ($allowed *+ $kept) | .runtime.network = $net
      ' "$original_yml" "$proposed_yml" > "$tmp_out"; then
        rm -f "$tmp_out"
        return 1
      fi
    else
      if ! yq eval-all '
        (select(fileIndex == 0) | del(.agents, .runtime, .volumes)) as $kept |
        (select(fileIndex == 1) | pick(["agents", "runtime", "volumes"])) as $allowed |
        ($allowed *+ $kept)
      ' "$original_yml" "$proposed_yml" > "$tmp_out"; then
        rm -f "$tmp_out"
        return 1
      fi
    fi
  else
    if ! awk '
      function emit_net_block(    i) {
        for (i = 1; i <= net_count; i++) {
          print net_block[i]
        }
      }

      # Pass 1: read original_yml
      NR == FNR {
        if ($0 ~ /^[a-zA-Z_][a-zA-Z0-9_]*:/) {
          orig_sec = $0
          sub(/:.*/, "", orig_sec)
          orig_in_runtime = (orig_sec == "runtime")
          orig_in_net = 0
          orig_keep = (orig_sec != "agents" && orig_sec != "runtime" && orig_sec != "volumes")
        }

        if (orig_keep) {
          kept_lines[++kept_count] = $0
        }

        if (orig_in_runtime) {
          if (!orig_in_net && $0 ~ /^[[:space:]]+network:[[:space:]]*(#.*)?$/) {
            orig_in_net = 1
            match($0, /^[[:space:]]*/)
            net_indent_len = RLENGTH
            net_block[++net_count] = $0
            next
          }
          if (orig_in_net) {
            if ($0 !~ /^[[:space:]]*$/) {
              match($0, /^[[:space:]]*/)
              if (RLENGTH <= net_indent_len) {
                orig_in_net = 0
              } else {
                if ($0 ~ /^[[:space:]]+(default|allow):/) {
                  has_orig_net_obj = 1
                }
                net_block[++net_count] = $0
              }
            }
          }
        }
        next
      }

      # Pass 2: read proposed_yml
      {
        if ($0 ~ /^[a-zA-Z_][a-zA-Z0-9_]*:/) {
          if (prop_sec == "runtime" && has_orig_net_obj && !injected_net) {
            emit_net_block()
            injected_net = 1
          }
          prop_sec = $0
          sub(/:.*/, "", prop_sec)
          prop_keep = (prop_sec == "agents" || prop_sec == "runtime" || prop_sec == "volumes")
          prop_in_net = 0
          if (prop_sec == "runtime") {
            saw_prop_runtime = 1
          }
        }

        if (!prop_keep) {
          next
        }

        if (prop_sec == "runtime") {
          if (!prop_in_net && $0 ~ /^[[:space:]]+network:/) {
            if (has_orig_net_obj) {
              prop_in_net = 1
              match($0, /^[[:space:]]*/)
              prop_net_indent = RLENGTH
              emit_net_block()
              injected_net = 1
              next
            }
          }
          if (prop_in_net) {
            if ($0 !~ /^[[:space:]]*$/) {
              match($0, /^[[:space:]]*/)
              if (RLENGTH <= prop_net_indent) {
                prop_in_net = 0
              } else {
                next
              }
            } else {
              next
            }
          }
        }

        print $0
      }

      END {
        if (has_orig_net_obj && !injected_net) {
          if (!saw_prop_runtime) {
            print "runtime:"
          }
          emit_net_block()
        }
        for (i = 1; i <= kept_count; i++) {
          print kept_lines[i]
        }
      }
    ' "$original_yml" "$proposed_yml" > "$tmp_out"; then
      rm -f "$tmp_out"
      return 1
    fi
  fi

  mv -f "$tmp_out" "$output_yml"
}
