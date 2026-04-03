#!/usr/bin/env bash
# Stage 2: Verify bridge FDB learning and forwarding

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../../lib/common.sh"
source "${SCRIPT_DIR}/../../lib/ssh.sh"
init

log_info "Stage 2: Bridge FDB Verification"

FAILURES=0

# Check IP forwarding is enabled
IP_FORWARD=$(run_on_vsi "$L2VPN_PRIVATE_IP" "sysctl -n net.ipv4.ip_forward")
if [[ "$IP_FORWARD" == "1" ]]; then
  log_pass "ip_forward = 1"
else
  log_fail "ip_forward = $IP_FORWARD (expected 1)"
  FAILURES=$((FAILURES + 1))
fi

# Check bridge is in forwarding state
BR_STATE=$(run_on_vsi "$L2VPN_PRIVATE_IP" "cat /sys/class/net/br0/operstate 2>/dev/null")
if [[ "$BR_STATE" == "up" ]]; then
  log_pass "br0 operstate: up"
else
  log_fail "br0 operstate: $BR_STATE (expected up)"
  FAILURES=$((FAILURES + 1))
fi

# Trigger MAC learning by pinging VMware VMs
log_info "Triggering MAC learning via ping"
run_on_vsi "$L2VPN_PRIVATE_IP" "ping -c 2 -W 3 ${VMWARE_VM_A_IP} 2>/dev/null" || true
run_on_vsi "$L2VPN_PRIVATE_IP" "ping -c 2 -W 3 ${VMWARE_VM_B_IP} 2>/dev/null" || true

# Check FDB has entries on vxlan0 (remote MACs learned)
FDB_COUNT=$(run_on_vsi "$L2VPN_PRIVATE_IP" "bridge fdb show dev vxlan0 | grep -v permanent | grep -v '00:00:00:00:00:00' | wc -l")
if [[ "$FDB_COUNT" -gt 0 ]]; then
  log_pass "Bridge FDB has $FDB_COUNT learned entries on vxlan0"
else
  log_warn "No dynamic FDB entries on vxlan0 yet (may need traffic to learn)"
fi

# Show FDB for debugging
FDB_ENTRIES=$(run_on_vsi "$L2VPN_PRIVATE_IP" "bridge fdb show dev vxlan0 | head -20")
log_info "FDB entries (vxlan0):"
echo "$FDB_ENTRIES"

if [[ "$FAILURES" -eq 0 ]]; then
  log_pass "Stage 2 PASSED: Bridge configured and forwarding"
else
  log_fail "Stage 2 FAILED: $FAILURES check(s) failed"
  exit 1
fi
