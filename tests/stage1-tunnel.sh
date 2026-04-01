#!/usr/bin/env bash
# Stage 1: Verify VXLAN tunnel and bridge connectivity

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../lib/common.sh"
source "${SCRIPT_DIR}/../lib/ssh.sh"
init

log_info "Stage 1: VXLAN + Bridge Connectivity"

FAILURES=0

# Verify vxlan0 interface exists on VPC side
VXLAN_EXISTS=$(run_on_vsi "$L2VPN_PRIVATE_IP" "ip link show vxlan0 2>/dev/null | wc -l")
if [[ "$VXLAN_EXISTS" -gt 0 ]]; then
  log_pass "vxlan0 interface exists on L2 VPN VSI"
else
  log_fail "vxlan0 interface does NOT exist on L2 VPN VSI"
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

# Verify neigh_suppress is enabled
NEIGH_SUPPRESS=$(run_on_vsi "$L2VPN_PRIVATE_IP" "bridge link show dev vxlan0 2>/dev/null | grep -c 'neigh_suppress on'" || echo "0")
if [[ "$NEIGH_SUPPRESS" -gt 0 ]]; then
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

# Ping VMware L2 VPN Host from VPC side (via bridge)
PING_RESULT=$(run_on_vsi "$L2VPN_PRIVATE_IP" "ping -c 4 -W 5 $VMWARE_L2VPN_HOST_IP 2>&1" || true)
LOSS=$(echo "$PING_RESULT" | grep -oE '[0-9]+% packet loss' | grep -oE '^[0-9]+')

if [[ "$LOSS" == "0" ]]; then
  log_pass "Ping to VMware L2 VPN Host ($VMWARE_L2VPN_HOST_IP): 0% loss"
else
  log_fail "Ping to VMware L2 VPN Host ($VMWARE_L2VPN_HOST_IP): ${LOSS}% loss"
  FAILURES=$((FAILURES + 1))
fi

if [[ "$FAILURES" -eq 0 ]]; then
  log_pass "Stage 1 PASSED: VXLAN bridge is up and reachable"
else
  log_fail "Stage 1 FAILED: $FAILURES check(s) failed"
  exit 1
fi
