#!/usr/bin/env bash
# Stage 1: Verify VXLAN tunnel and bridge connectivity

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../../lib/common.sh"
source "${SCRIPT_DIR}/../../lib/ssh.sh"
init

log_info "Stage 1: WireGuard + VXLAN Bridge Connectivity"

FAILURES=0

# Verify wg0 interface exists on VPC side
WG_EXISTS=$(run_on_vsi "$L2VPN_PRIVATE_IP" "ip link show wg0 2>/dev/null | wc -l")
if [[ "$WG_EXISTS" -gt 0 ]]; then
  log_pass "wg0 interface exists on L2 VPN VSI"
else
  log_fail "wg0 interface does NOT exist on L2 VPN VSI"
  FAILURES=$((FAILURES + 1))
fi

# Verify WireGuard has a peer configured
WG_PEERS=$(run_on_vsi "$L2VPN_PRIVATE_IP" "wg show wg0 peers 2>/dev/null | wc -l" || echo "0")
if [[ "$WG_PEERS" -gt 0 ]]; then
  log_pass "WireGuard has $WG_PEERS peer(s) configured"
else
  log_fail "WireGuard has no peers configured"
  FAILURES=$((FAILURES + 1))
fi

# Ping WireGuard tunnel endpoint (VMware side)
WG_PING=$(run_on_vsi "$L2VPN_PRIVATE_IP" "ping -c 4 -W 5 $WG_VMW_IP_PLAIN 2>&1" || true)
WG_LOSS=$(echo "$WG_PING" | grep -oE '[0-9]+% packet loss' | grep -oE '^[0-9]+')
if [[ "$WG_LOSS" == "0" ]]; then
  log_pass "WireGuard tunnel ping to $WG_VMW_IP_PLAIN: 0% loss"
else
  log_fail "WireGuard tunnel ping to $WG_VMW_IP_PLAIN: ${WG_LOSS}% loss"
  FAILURES=$((FAILURES + 1))
fi

# Verify vxlan0 interface exists on VPC side
VXLAN_EXISTS=$(run_on_vsi "$L2VPN_PRIVATE_IP" "ip link show vxlan0 2>/dev/null | wc -l")
if [[ "$VXLAN_EXISTS" -gt 0 ]]; then
  log_pass "vxlan0 interface exists on L2 VPN VSI"
else
  log_fail "vxlan0 interface does NOT exist on L2 VPN VSI"
  FAILURES=$((FAILURES + 1))
fi

# Verify VXLAN runs over WireGuard IPs (not underlay)
VXLAN_REMOTE=$(run_on_vsi "$L2VPN_PRIVATE_IP" "ip -d link show vxlan0 2>/dev/null | grep -oE 'remote [0-9.]+' | awk '{print \$2}'" || true)
if [[ "$VXLAN_REMOTE" == "$WG_VMW_IP_PLAIN" ]]; then
  log_pass "VXLAN remote is WireGuard IP ($VXLAN_REMOTE)"
else
  log_fail "VXLAN remote is '$VXLAN_REMOTE', expected WireGuard IP '$WG_VMW_IP_PLAIN'"
  FAILURES=$((FAILURES + 1))
fi

# Verify br0 bridge exists on VPC side
BR_EXISTS=$(run_on_vsi "$L2VPN_PRIVATE_IP" "ip link show br0 2>/dev/null | wc -l")
if [[ "$BR_EXISTS" -gt 0 ]]; then
  log_pass "br0 bridge exists on L2 VPN VSI"
else
  log_fail "br0 bridge does NOT exist on L2 VPN VSI"
  FAILURES=$((FAILURES + 1))
fi

# Verify neigh_suppress is enabled (need -d for detailed output)
if run_on_vsi "$L2VPN_PRIVATE_IP" "bridge -d link show dev vxlan0 2>/dev/null | grep -q 'neigh_suppress on'"; then
  log_pass "neigh_suppress enabled on vxlan0"
else
  log_fail "neigh_suppress NOT enabled on vxlan0"
  FAILURES=$((FAILURES + 1))
fi

# Verify vxlan0 is part of br0
VXLAN_MASTER=$(run_on_vsi "$L2VPN_PRIVATE_IP" "ip link show vxlan0 | grep -oE 'master [^ ]+' | awk '{print \$2}'")
if [[ "$VXLAN_MASTER" == "br0" ]]; then
  log_pass "vxlan0 is attached to br0"
else
  log_fail "vxlan0 master is '$VXLAN_MASTER', expected 'br0'"
  FAILURES=$((FAILURES + 1))
fi

if [[ "$FAILURES" -eq 0 ]]; then
  log_pass "Stage 1 PASSED: WireGuard tunnel up, VXLAN bridge configured"
else
  log_fail "Stage 1 FAILED: $FAILURES check(s) failed"
  exit 1
fi
