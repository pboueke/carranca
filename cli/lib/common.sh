#!/usr/bin/env bash
# carranca/cli/lib/common.sh — Shared utilities

# Colors (disabled if not a terminal)
if [ -t 1 ]; then
  _RED='\033[0;31m'
  _GREEN='\033[0;32m'
  _YELLOW='\033[0;33m'
  _BLUE='\033[0;34m'
  _NC='\033[0m'
else
  _RED='' _GREEN='' _YELLOW='' _BLUE='' _NC=''
fi

carranca_log() {
  local level="$1"; shift
  case "$level" in
    info)  printf "${_BLUE}[carranca]${_NC} %s\n" "$*" ;;
    warn)  printf "${_YELLOW}[carranca]${_NC} %s\n" "$*" >&2 ;;
    error) printf "${_RED}[carranca]${_NC} %s\n" "$*" >&2 ;;
    ok)    printf "${_GREEN}[carranca]${_NC} %s\n" "$*" ;;
  esac
}

carranca_die() {
  carranca_log error "$@"
  exit 1
}

carranca_require_cmd() {
  command -v "$1" >/dev/null 2>&1 || carranca_die "Required command not found: $1"
}

carranca_random_hex() {
  head -c 8 /dev/urandom | xxd -p
}

# Validate extra flags against an allowlist/denylist of container runtime flags.
# Returns 0 if all flags are safe, non-zero otherwise.
# Usage: carranca_validate_extra_flags "flag-source-name" "$FLAGS_STRING"
carranca_validate_extra_flags() {
  local source_name="$1"
  local flags_string="$2"

  [ -z "$flags_string" ] && return 0

  # Tokenize: split on whitespace, reassemble flag names (skip values)
  local -a tokens
  read -ra tokens <<< "$flags_string"

  local i=0
  while [ "$i" -lt "${#tokens[@]}" ]; do
    local token="${tokens[$i]}"

    # Skip non-flag tokens (values consumed by previous flag)
    case "$token" in
      -*) ;;  # it's a flag, check it
      *)  i=$((i + 1)); continue ;;
    esac

    # Extract flag name (strip =value if present)
    local flag_name="${token%%=*}"

    # --- Denylist: dangerous flags that could escape the sandbox ---
    case "$flag_name" in
      --privileged|--cap-add|--cap-drop|--security-opt|--device| \
      --pid|--ipc|--uts|--userns|--cgroupns|--network|--mount| \
      -v|--volume|--user)
        carranca_log error "$source_name: denied flag '$flag_name' — this flag can weaken container isolation"
        return 1
        ;;
    esac

    # --- Allowlist: only these prefixes are permitted ---
    case "$flag_name" in
      --env|-e)
        local env_spec=""
        if [ "$token" = "$flag_name" ]; then
          if [ $((i + 1)) -ge "${#tokens[@]}" ]; then
            carranca_log error "$source_name: flag '$flag_name' requires a value"
            return 1
          fi
          env_spec="${tokens[$((i + 1))]}"
          i=$((i + 1))
        else
          env_spec="${token#*=}"
        fi
        local env_name="${env_spec%%=*}"
        if [ -z "$env_name" ]; then
          carranca_log error "$source_name: empty environment variable name in '$flag_name'"
          return 1
        fi
        case "$env_name" in
          AGENT_COMMAND|SESSION_ID|POLICY_*|NETWORK_POLICY_*|CARRANCA_*| \
          LD_PRELOAD|LD_LIBRARY_PATH|PATH|HOME|BASH_ENV|ENV)
            carranca_log error "$source_name: denied environment variable '$env_name' in '$flag_name' — this variable affects runtime or loader behavior"
            return 1
            ;;
        esac
        ;;
      --label|--annotation|--hostname|--workdir)
        # Safe — skip the value token if flag has no =
        if [ "$token" = "$flag_name" ]; then
          i=$((i + 1))  # skip the next token (the value)
        fi
        ;;
      *)
        carranca_log error "$source_name: unknown flag '$flag_name' — not in the allowed set"
        carranca_log error "Allowed flags: --env, -e, --label, --annotation, --hostname, --workdir"
        return 1
        ;;
    esac

    i=$((i + 1))
  done

  return 0
}

# Populate SECCOMP_FLAGS_ARR based on runtime.seccomp_profile and CARRANCA_HOME.
# Leaves SECCOMP_FLAGS_ARR empty for "default" so the container runtime applies
# its stronger built-in allowlist seccomp profile.
# Usage: carranca_seccomp_build_flags_array <profile> <carranca_home>
carranca_seccomp_build_flags_array() {
  local profile="${1:-default}"
  local carranca_home="$2"
  SECCOMP_FLAGS_ARR=()

  if [ "$(uname -s)" = "Linux" ]; then
    case "$profile" in
      default)
        # Empty: Docker/Podman uses its built-in allowlist seccomp profile
        ;;
      strict)
        if [ ! -f "$carranca_home/runtime/security/seccomp-strict.json" ]; then
          carranca_die "Seccomp profile not found: $carranca_home/runtime/security/seccomp-strict.json (reinstall carranca)"
        fi
        SECCOMP_FLAGS_ARR=(--security-opt "seccomp=$carranca_home/runtime/security/seccomp-strict.json")
        ;;
      unconfined)
        SECCOMP_FLAGS_ARR=(--security-opt seccomp=unconfined)
        ;;
      /*)
        # Absolute path to custom profile
        SECCOMP_FLAGS_ARR=(--security-opt "seccomp=$profile")
        ;;
    esac
  else
    if [ "$profile" != "default" ] && [ "$profile" != "unconfined" ]; then
      carranca_log info "Seccomp profiles not supported on $(uname -s) — skipping"
    fi
  fi
}

# Parse and validate a runtime.network.allow entry.
# Supports: hostname:port, ipv4:port, and bracketed IPv6 [addr]:port.
# Rejects wildcard entries (*.*) and invalid ports (must be integer 1..65535).
# Sets globals: CARRANCA_NET_HOST, CARRANCA_NET_PORT, CARRANCA_NET_IS_IPV6 ("true"|"false").
carranca_network_parse_allow_entry() {
  local entry="$1"
  CARRANCA_NET_HOST=""
  CARRANCA_NET_PORT=""
  CARRANCA_NET_IS_IPV6="false"

  case "$entry" in
    \*.*)
      carranca_die "Network policy: wildcard entry '$entry' is not supported — wildcard hostnames cannot be enforced by IP-based iptables rules (resolving the apex domain does not match subdomains); specify exact hostnames like 'api.anthropic.com:443'"
      ;;
    \[*)
      if [[ "$entry" =~ ^\[([^\]]+)\]:(.*)$ ]]; then
        local ipv6_addr="${BASH_REMATCH[1]}"
        local port="${BASH_REMATCH[2]}"
        if [[ "$ipv6_addr" != *:* ]] || ! [[ "$ipv6_addr" =~ ^[0-9a-fA-F:.]+$ ]]; then
          carranca_die "Network policy: invalid IPv6 address '[$ipv6_addr]' in allow-list entry '$entry'"
        fi
        CARRANCA_NET_HOST="[$ipv6_addr]"
        CARRANCA_NET_PORT="$port"
        CARRANCA_NET_IS_IPV6="true"
      else
        carranca_die "Network policy: invalid IPv6 allow-list entry '$entry' — expected [addr]:port"
      fi
      ;;
    *)
      if [[ "$entry" != *:* ]]; then
        carranca_die "Network policy: invalid allow-list entry '$entry' — expected host:port"
      fi
      local host="${entry%%:*}"
      local port="${entry#*:}"
      if [[ "$host" == \** ]] || [[ "$host" == *\*.* ]]; then
        carranca_die "Network policy: wildcard entry '$entry' is not supported — wildcard hostnames cannot be enforced by IP-based iptables rules (resolving the apex domain does not match subdomains); specify exact hostnames like 'api.anthropic.com:443'"
      fi
      if [[ "$port" == *:* ]]; then
        carranca_die "Network policy: invalid allow-list entry '$entry' — IPv6 addresses must use bracket notation [addr]:port"
      fi
      if [ -z "$host" ]; then
        carranca_die "Network policy: missing hostname in allow-list entry '$entry'"
      fi
      CARRANCA_NET_HOST="$host"
      CARRANCA_NET_PORT="$port"
      ;;
  esac

  if ! [[ "$CARRANCA_NET_PORT" =~ ^[0-9]{1,5}$ ]] || \
     [ "$((10#$CARRANCA_NET_PORT))" -lt 1 ] || \
     [ "$((10#$CARRANCA_NET_PORT))" -gt 65535 ]; then
    carranca_die "Network policy: invalid port '$CARRANCA_NET_PORT' in allow-list entry '$entry' — must be an integer between 1 and 65535"
  fi
}
