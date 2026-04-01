#!/usr/bin/env bash
# Stage 5: Verify BGP session and route exchange

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../lib/common.sh"
source "${SCRIPT_DIR}/../lib/ssh.sh"
init

log_info "Stage 5: BGP Session Verification"

FAILURES=0

# Check BGP summary
BGP_SUMMARY=$(run_on_vsi "$L2VPN_PRIVATE_IP" "vtysh -c 'show bgp summary' 2>/dev/null")
log_info "BGP Summary:"
echo "$BGP_SUMMARY"

# Check if peer is established (PfxRcd is column 10, not the last column)
# The last column is the Description which may be empty, so $NF can land on it
PEER_STATE=$(echo "$BGP_SUMMARY" | grep "$TUNNEL_REMOTE_IP" | awk '{print $(NF-1)}')
if [[ "$PEER_STATE" =~ ^[0-9]+$ ]] && [[ "$PEER_STATE" -gt 0 ]]; then
  log_pass "BGP peer $TUNNEL_REMOTE_IP is Established (PfxRcd: $PEER_STATE)"
else
  log_fail "BGP peer $TUNNEL_REMOTE_IP is NOT Established (state: $PEER_STATE)"
  FAILURES=$((FAILURES + 1))
fi

# Check received routes
BGP_ROUTES=$(run_on_vsi "$L2VPN_PRIVATE_IP" "vtysh -c 'show ip route bgp' 2>/dev/null")
log_info "BGP Routes:"
echo "$BGP_ROUTES"

# Verify on-prem /32 routes are received
for VM_IP in "$VMWARE_VM_A_IP" "$VMWARE_VM_B_IP"; do
  if echo "$BGP_ROUTES" | grep -q "$VM_IP"; then
    log_pass "BGP route received: ${VM_IP}/32"
  else
    log_fail "BGP route NOT received: ${VM_IP}/32"
    FAILURES=$((FAILURES + 1))
  fi
done

if [[ "$FAILURES" -eq 0 ]]; then
  log_pass "Stage 5 PASSED: BGP session up, routes exchanged"
else
  log_fail "Stage 5 FAILED: $FAILURES check(s) failed"
  exit 1
fi
