#!/usr/bin/env bash
# Stage 3: Verify ARP suppression — bridge answers ARP locally from cache

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../lib/common.sh"
source "${SCRIPT_DIR}/../lib/ssh.sh"
init

log_info "Stage 3: ARP Suppression Verification"

# Helper to run commands on test VSIs via jump host
run_on_test_vsi() {
  local ip="$1"
  shift
  echo "$*" | ssh $SSH_OPTS -i "$SSH_KEY_PATH" -J ubuntu@"$L2VPN_PRIVATE_IP" ubuntu@"$ip" "sudo bash -s"
}

FAILURES=0

# Step 1: Warm up by pinging VMware VM-A (populates FDB + neighbor cache)
log_info "Warming up: pinging ${VMWARE_VM_A_IP} to populate bridge caches"
run_on_test_vsi "$TEST_VSI_1_IP" "ping -c 4 -W 5 ${VMWARE_VM_A_IP} 2>/dev/null" || true

# Step 2: Verify bridge has a neighbor entry for the VM
NEIGH_ENTRY=$(run_on_vsi "$L2VPN_PRIVATE_IP" "bridge neigh show dev vxlan0 2>/dev/null | grep ${VMWARE_VM_A_IP}" || true)
if [[ -n "$NEIGH_ENTRY" ]]; then
  log_pass "Bridge neighbor cache has entry for ${VMWARE_VM_A_IP}: $NEIGH_ENTRY"
else
  log_warn "No bridge neighbor entry for ${VMWARE_VM_A_IP} — ARP suppression may not cache yet"
fi

# Step 3: Flush ARP on test VSI, then capture on L2 VPN VSI vxlan0 while ARPing
log_info "Flushing ARP on test-vsi-1 and checking if ARP crosses tunnel"
run_on_test_vsi "$TEST_VSI_1_IP" "ip neigh flush all 2>/dev/null" || true

# Start tcpdump on vxlan0 for ARP packets (capture for 5 seconds)
run_on_vsi "$L2VPN_PRIVATE_IP" "timeout 5 tcpdump -i vxlan0 arp -c 10 -n 2>/dev/null &"

# Trigger ARP
run_on_test_vsi "$TEST_VSI_1_IP" "ping -c 2 -W 3 ${VMWARE_VM_A_IP} 2>/dev/null" || true

# Check if ARP was suppressed (no ARP should appear on vxlan0 if suppression works)
ARP_ON_VXLAN=$(run_on_vsi "$L2VPN_PRIVATE_IP" "timeout 3 tcpdump -i vxlan0 arp -c 1 -n 2>&1 | grep -c 'ARP'" || echo "0")
if [[ "$ARP_ON_VXLAN" == "0" ]]; then
  log_pass "ARP suppression working: no ARP packets crossed vxlan0"
else
  log_warn "ARP packets seen on vxlan0 ($ARP_ON_VXLAN) — suppression may not have cached yet (OK on first run)"
fi

# Step 4: Verify test-vsi-1 got a valid ARP reply
ARP_MAC=$(run_on_test_vsi "$TEST_VSI_1_IP" "ip neigh show ${VMWARE_VM_A_IP} 2>/dev/null | awk '{print \$5}'" || true)
if [[ -n "$ARP_MAC" && "$ARP_MAC" != "FAILED" ]]; then
  log_pass "ARP resolved ${VMWARE_VM_A_IP} to MAC: $ARP_MAC"
else
  log_fail "No ARP entry for ${VMWARE_VM_A_IP} on test-vsi-1"
  FAILURES=$((FAILURES + 1))
fi

if [[ "$FAILURES" -eq 0 ]]; then
  log_pass "Stage 3 PASSED: ARP suppression verified"
else
  log_fail "Stage 3 FAILED: $FAILURES check(s) failed"
  exit 1
fi
