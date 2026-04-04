#!/usr/bin/env bash
# Pre-requisite checks for L2 unicast stretched network deployment
#
# Validates: CLI tools, IBM Cloud plugins, .env credentials,
# IBM Cloud auth, vCenter/NSX connectivity, Transit Gateway
#
# Usage:
#   bash scripts/build/00-check-prereqs.sh          # check all
#   bash scripts/build/00-check-prereqs.sh --vpc     # VPC-only (skip VMware checks)
#   bash scripts/build/00-check-prereqs.sh --vmware  # VMware-only (skip VPC checks)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../../lib/common.sh"

# ── Parse flags ──
CHECK_VPC=true
CHECK_VMWARE=true
for arg in "$@"; do
  case "$arg" in
    --vpc)    CHECK_VMWARE=false ;;
    --vmware) CHECK_VPC=false ;;
    --help|-h)
      echo "Usage: $0 [--vpc | --vmware]"
      echo "  --vpc     Only check VPC prerequisites"
      echo "  --vmware  Only check VMware prerequisites"
      exit 0
      ;;
  esac
done

PASS=0
FAIL=0
WARN=0

check_pass() { log_pass "$1"; PASS=$((PASS + 1)); }
check_fail() { log_fail "$1"; FAIL=$((FAIL + 1)); }
check_warn() { log_warn "$1"; WARN=$((WARN + 1)); }

# ═══════════════════════════════════════════════════
# 1. CLI tools
# ═══════════════════════════════════════════════════
log_info "── CLI tools ──"

check_cmd() {
  local cmd="$1" required="${2:-true}"
  if command -v "$cmd" &>/dev/null; then
    local version
    case "$cmd" in
      ibmcloud) version=$(ibmcloud --version 2>/dev/null | head -1) ;;
      jq)       version=$(jq --version 2>/dev/null) ;;
      govc)     version=$(govc version 2>/dev/null) ;;
      wg)       version=$(wg --version 2>/dev/null | head -1) ;;
      *)        version="found" ;;
    esac
    check_pass "$cmd — $version"
  elif [[ "$required" == "true" ]]; then
    check_fail "$cmd — not found (required)"
  else
    check_warn "$cmd — not found (optional)"
  fi
}

check_cmd jq
check_cmd ssh
check_cmd scp
check_cmd curl

if [[ "$CHECK_VPC" == "true" ]]; then
  check_cmd ibmcloud
fi

if [[ "$CHECK_VMWARE" == "true" ]]; then
  check_cmd govc
fi

# WireGuard tools (optional on Mac — only needed on the VSIs)
check_cmd wg false

# ═══════════════════════════════════════════════════
# 2. IBM Cloud CLI plugins
# ═══════════════════════════════════════════════════
if [[ "$CHECK_VPC" == "true" ]] && command -v ibmcloud &>/dev/null; then
  log_info "── IBM Cloud CLI plugins ──"

  installed_plugins=$(ibmcloud plugin list --output json 2>/dev/null || echo "[]")

  check_plugin() {
    local plugin_name="$1" install_name="${2:-$1}"
    if echo "$installed_plugins" | jq -e ".[] | select(.Name==\"$plugin_name\")" &>/dev/null; then
      local ver
      ver=$(echo "$installed_plugins" | jq -r ".[] | select(.Name==\"$plugin_name\") | .Version.Major, .Version.Minor, .Version.Build" | paste -sd '.' -)
      check_pass "plugin: $plugin_name (v${ver})"
    else
      check_fail "plugin: $plugin_name — not installed (run: ibmcloud plugin install $install_name)"
    fi
  }

  check_plugin "vpc-infrastructure"
  check_plugin "tg-cli" "tg"
fi

# ═══════════════════════════════════════════════════
# 3. Configuration files
# ═══════════════════════════════════════════════════
log_info "── Configuration files ──"

CONF_FILE="${PROJECT_ROOT}/scripts/build/00-vpc.conf"
if [[ -f "$CONF_FILE" ]]; then
  check_pass "00-vpc.conf found"
  source "$CONF_FILE"
else
  check_fail "00-vpc.conf not found at $CONF_FILE"
fi

# ═══════════════════════════════════════════════════
# 4. .env credentials
# ═══════════════════════════════════════════════════
log_info "── Credentials (.env) ──"

ENV_FILE="${PROJECT_ROOT}/.env"
if [[ -f "$ENV_FILE" ]]; then
  check_pass ".env file found"
  set -a
  # shellcheck disable=SC1090
  source "$ENV_FILE"
  set +a

  # VPC credentials
  if [[ "$CHECK_VPC" == "true" ]]; then
    if [[ -n "${IC_API_KEY:-}" ]]; then
      check_pass "IC_API_KEY — set (${#IC_API_KEY} chars)"
    else
      check_fail "IC_API_KEY — not set in .env"
    fi
  fi

  # VMware credentials
  if [[ "$CHECK_VMWARE" == "true" ]]; then
    for var in vCenter_IP_address vCenter_username vCenter_password \
               NSX_Manager_IP_address NSX_Manager_username NSX_Manager_password; do
      if [[ -n "${!var:-}" ]]; then
        # Mask the value — just confirm it's set
        check_pass "$var — set"
      else
        check_fail "$var — not set in .env"
      fi
    done
  fi
else
  check_fail ".env file not found at $ENV_FILE"
fi

# ═══════════════════════════════════════════════════
# 5. SSH key
# ═══════════════════════════════════════════════════
log_info "── SSH key ──"

SSH_KEY="${PROJECT_ROOT}/state/l2ext_key"
if [[ -f "$SSH_KEY" ]]; then
  check_pass "SSH private key found (state/l2ext_key)"
  if [[ -f "${SSH_KEY}.pub" ]]; then
    check_pass "SSH public key found (state/l2ext_key.pub)"
  else
    check_warn "SSH public key missing — regenerate with: ssh-keygen -y -f state/l2ext_key > state/l2ext_key.pub"
  fi
  # Check permissions
  perms=$(stat -f '%Lp' "$SSH_KEY" 2>/dev/null || stat -c '%a' "$SSH_KEY" 2>/dev/null)
  if [[ "$perms" == "600" ]]; then
    check_pass "SSH key permissions correct (600)"
  else
    check_warn "SSH key permissions are $perms — should be 600 (run: chmod 600 state/l2ext_key)"
  fi
else
  check_warn "SSH key not found — run: bash scripts/build/02-generate-ssh-key.sh"
fi

# ═══════════════════════════════════════════════════
# 6. IBM Cloud authentication
# ═══════════════════════════════════════════════════
if [[ "$CHECK_VPC" == "true" ]] && command -v ibmcloud &>/dev/null && [[ -n "${IC_API_KEY:-}" ]]; then
  log_info "── IBM Cloud authentication ──"

  if ibmcloud login --apikey "$IC_API_KEY" -r "${REGION:-eu-de}" -q &>/dev/null; then
    check_pass "IBM Cloud login successful (region: ${REGION:-eu-de})"

    # Resource group
    if ibmcloud target -g "${RESOURCE_GROUP:-l2ext-rg}" -q &>/dev/null; then
      check_pass "Resource group '${RESOURCE_GROUP:-l2ext-rg}' accessible"
    else
      check_warn "Resource group '${RESOURCE_GROUP:-l2ext-rg}' not found — will be created by script 03"
    fi

    # Transit Gateway
    if [[ -n "${TGW_NAME:-}" ]]; then
      TGW_ID=$(ibmcloud tg gateways --output json 2>/dev/null | jq -r ".[] | select(.name==\"${TGW_NAME}\") | .id" || true)
      if [[ -n "$TGW_ID" ]]; then
        check_pass "Transit Gateway '${TGW_NAME}' found ($TGW_ID)"
      else
        check_fail "Transit Gateway '${TGW_NAME}' not found — must exist before deployment"
      fi
    fi
  else
    check_fail "IBM Cloud login failed — check IC_API_KEY"
  fi
fi

# ═══════════════════════════════════════════════════
# 7. VMware connectivity
# ═══════════════════════════════════════════════════
if [[ "$CHECK_VMWARE" == "true" ]] && [[ -n "${vCenter_IP_address:-}" ]]; then
  log_info "── VMware connectivity ──"

  # vCenter API reachable
  vc_http=$(curl -sk -o /dev/null -w "%{http_code}" --connect-timeout 5 "https://${vCenter_IP_address}/rest" 2>/dev/null || echo "000")
  if [[ "$vc_http" != "000" ]]; then
    check_pass "vCenter API reachable (https://${vCenter_IP_address} — HTTP $vc_http)"
  else
    check_fail "vCenter API unreachable (https://${vCenter_IP_address}) — check VPN connection"
  fi

  # NSX Manager API reachable
  if [[ -n "${NSX_Manager_IP_address:-}" ]]; then
    nsx_http=$(curl -sk -o /dev/null -w "%{http_code}" --connect-timeout 5 "https://${NSX_Manager_IP_address}/api/v1/cluster/status" 2>/dev/null || echo "000")
    if [[ "$nsx_http" != "000" ]]; then
      check_pass "NSX Manager reachable (https://${NSX_Manager_IP_address} — HTTP $nsx_http)"
    else
      check_fail "NSX Manager unreachable (https://${NSX_Manager_IP_address}) — check VPN connection"
    fi
  fi

  # govc auth test
  if command -v govc &>/dev/null && [[ -n "${vCenter_username:-}" ]]; then
    export GOVC_URL="https://${vCenter_IP_address}"
    export GOVC_USERNAME="${vCenter_username}"
    export GOVC_PASSWORD="${vCenter_password}"
    export GOVC_INSECURE=1
    if govc about &>/dev/null; then
      check_pass "govc authentication successful"
    else
      check_fail "govc authentication failed — check vCenter credentials"
    fi
  fi
fi

# ═══════════════════════════════════════════════════
# Summary
# ═══════════════════════════════════════════════════
echo ""
log_info "═══════════════════════════════════════════"
log_info "Results: ${PASS} passed, ${FAIL} failed, ${WARN} warnings"
log_info "═══════════════════════════════════════════"

if [[ "$FAIL" -gt 0 ]]; then
  log_error "Fix the failures above before running the build scripts"
  exit 1
else
  log_pass "All prerequisite checks passed"
fi
