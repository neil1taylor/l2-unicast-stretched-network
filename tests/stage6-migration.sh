#!/usr/bin/env bash
# Stage 6: Full VM migration simulation
# Tests: VMware VMs ping → shut down VM-A → provision VSI with same IP → verify connectivity

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../lib/common.sh"
source "${SCRIPT_DIR}/../lib/ibmcloud.sh"
source "${SCRIPT_DIR}/../lib/ssh.sh"
source "${SCRIPT_DIR}/../lib/vcenter.sh"
init

NO_CLEANUP=false
if [[ "${1:-}" == "--no-cleanup" ]]; then
  NO_CLEANUP=true
fi

ic_login

log_info "Stage 6: VM Migration Simulation"

# Validate required config
for var in VMWARE_VM_A_NAME VMWARE_VM_A_IP VMWARE_VM_B_IP VMWARE_L2VPN_HOST_IP; do
  if [[ -z "${!var:-}" ]]; then
    log_error "$var not set in config/vpc.conf"
    exit 1
  fi
done

FAILURES=0

# ───────────────────────────────────────────────────────────
# Step 1: Baseline — verify both VMware VMs are reachable
# ───────────────────────────────────────────────────────────
log_info "Step 1: Baseline connectivity"

for VM_IP in "$VMWARE_VM_A_IP" "$VMWARE_VM_B_IP"; do
  RESULT=$(run_on_vsi "$TEST_VSI_1_IP" "ping -c 4 -W 5 $VM_IP 2>&1" || true)
  LOSS=$(echo "$RESULT" | grep -oP '[0-9]+(?=% packet loss)')
  if [[ "$LOSS" == "0" ]]; then
    log_pass "Baseline: test-vsi-1 → $VM_IP: reachable"
  else
    log_fail "Baseline: test-vsi-1 → $VM_IP: ${LOSS}% loss"
    FAILURES=$((FAILURES + 1))
  fi
done

# Verify BGP routes for both VMs
for VM_IP in "$VMWARE_VM_A_IP" "$VMWARE_VM_B_IP"; do
  ROUTE=$(run_on_vsi "$L2VPN_PRIVATE_IP" "vtysh -c 'show ip route ${VM_IP}/32' 2>/dev/null" || true)
  if echo "$ROUTE" | grep -q "bgp"; then
    log_pass "Baseline: BGP route for ${VM_IP}/32 present"
  else
    log_warn "Baseline: No BGP route for ${VM_IP}/32 (may use static)"
  fi
done

if [[ "$FAILURES" -gt 0 ]]; then
  log_fail "Baseline failed — cannot proceed with migration test"
  exit 1
fi

# ───────────────────────────────────────────────────────────
# Step 2: Power off VMware VM-A via vCenter API
# ───────────────────────────────────────────────────────────
log_info "Step 2: Powering off VMware VM-A ($VMWARE_VM_A_NAME)"
vc_get_session
VM_A_ID=$(vc_find_vm "$VMWARE_VM_A_NAME")
vc_power_off "$VM_A_ID"

# ───────────────────────────────────────────────────────────
# Step 3: Withdraw BGP /32 route on VMware side
# ───────────────────────────────────────────────────────────
log_info "Step 3: Withdrawing ${VMWARE_VM_A_IP}/32 from VMware-side BGP"
run_on_vmware "vtysh -c 'conf t' -c 'router bgp ${BGP_REMOTE_AS}' -c 'address-family ipv4 unicast' -c 'no network ${VMWARE_VM_A_IP}/32' -c 'end'"

# Wait for BGP convergence
sleep 5

# Verify route is withdrawn on VPC side
ROUTE_CHECK=$(run_on_vsi "$L2VPN_PRIVATE_IP" "vtysh -c 'show ip route ${VMWARE_VM_A_IP}/32' 2>/dev/null" || true)
if echo "$ROUTE_CHECK" | grep -q "Network not in table"; then
  log_pass "Route ${VMWARE_VM_A_IP}/32 withdrawn from VPC-side routing"
else
  log_warn "Route ${VMWARE_VM_A_IP}/32 may still be present — BGP may need more time"
  sleep 10
fi

# ───────────────────────────────────────────────────────────
# Step 4: Provision migrated VSI in VPC with same IP
# ───────────────────────────────────────────────────────────
log_info "Step 4: Provisioning migrated VSI with IP ${VMWARE_VM_A_IP}"

IMAGE_ID=$(ic_get_image_id "$L2VPN_IMAGE_NAME")

MIGRATED_VSI_NAME="migrated-vm-a"
MIGRATED_VSI_ID=$(ic_ensure_instance "$MIGRATED_VSI_NAME" "$VPC_ID" "$ZONE" "$L2VPN_PROFILE" "$SUBNET_A_ID" "$IMAGE_ID" "$SSH_KEY_ID")
save_state "MIGRATED_VSI_ID" "$MIGRATED_VSI_ID"

ic_wait_running "$MIGRATED_VSI_ID"

MIGRATED_VSI_IP=$(ic_get_private_ip "$MIGRATED_VSI_ID")
save_state "MIGRATED_VSI_IP" "$MIGRATED_VSI_IP"
log_info "Migrated VSI private IP: $MIGRATED_VSI_IP"

wait_for_ssh "$MIGRATED_VSI_IP"

# Add the migrated IP as a secondary address if VPC assigned a different IP
if [[ "$MIGRATED_VSI_IP" != "$VMWARE_VM_A_IP" ]]; then
  log_info "Adding ${VMWARE_VM_A_IP}/24 as secondary IP on migrated VSI"
  run_on_vsi "$MIGRATED_VSI_IP" "ip addr add ${VMWARE_VM_A_IP}/24 dev \$(ip -o link show | awk -F': ' '/^[0-9]+: e/{print \$2}' | head -1) 2>/dev/null || true"
fi

# Advertise the migrated IP via VPC-side BGP
log_info "Advertising ${VMWARE_VM_A_IP}/32 via VPC-side BGP"
run_on_vsi "$L2VPN_PRIVATE_IP" "vtysh -c 'conf t' -c 'router bgp ${BGP_LOCAL_AS}' -c 'address-family ipv4 unicast' -c 'network ${VMWARE_VM_A_IP}/32' -c 'end'"

# Also add a local route on L2 VPN VSI pointing to the migrated VSI
run_on_vsi "$L2VPN_PRIVATE_IP" "ip route replace ${VMWARE_VM_A_IP}/32 via ${MIGRATED_VSI_IP} 2>/dev/null || true"

# Send GARP from migrated VSI
log_info "Sending gratuitous ARP for ${VMWARE_VM_A_IP}"
run_on_vsi "$MIGRATED_VSI_IP" "arping -c 3 -A -I \$(ip -o link show | awk -F': ' '/^[0-9]+: e/{print \$2}' | head -1) ${VMWARE_VM_A_IP} 2>/dev/null" || true

# Wait for convergence
sleep 5

# ───────────────────────────────────────────────────────────
# Step 5: Verify post-migration connectivity
# ───────────────────────────────────────────────────────────
log_info "Step 5: Post-migration connectivity checks"

# Test 1: VPC test-vsi-1 → migrated IP (should reach VPC VSI now)
RESULT=$(run_on_vsi "$TEST_VSI_1_IP" "ping -c 5 -W 5 ${VMWARE_VM_A_IP} 2>&1" || true)
LOSS=$(echo "$RESULT" | grep -oP '[0-9]+(?=% packet loss)')
if [[ "$LOSS" == "0" ]]; then
  log_pass "Post-migration: test-vsi-1 → ${VMWARE_VM_A_IP}: reachable (0% loss)"
else
  log_fail "Post-migration: test-vsi-1 → ${VMWARE_VM_A_IP}: ${LOSS}% loss"
  FAILURES=$((FAILURES + 1))
fi

# Test 2: VMware VM-B → migrated IP (should reach VPC VSI via tunnel)
RESULT=$(run_on_vmware "ping -c 5 -W 5 ${VMWARE_VM_A_IP} 2>&1" || true)
LOSS=$(echo "$RESULT" | grep -oP '[0-9]+(?=% packet loss)')
if [[ "$LOSS" == "0" ]]; then
  log_pass "Post-migration: VMware → ${VMWARE_VM_A_IP}: reachable via tunnel (0% loss)"
else
  log_fail "Post-migration: VMware → ${VMWARE_VM_A_IP}: ${LOSS}% loss"
  FAILURES=$((FAILURES + 1))
fi

# Test 3: Migrated VSI → VMware VM-B (should work via tunnel)
RESULT=$(run_on_vsi "$MIGRATED_VSI_IP" "ping -c 5 -W 5 ${VMWARE_VM_B_IP} 2>&1" || true)
LOSS=$(echo "$RESULT" | grep -oP '[0-9]+(?=% packet loss)')
if [[ "$LOSS" == "0" ]]; then
  log_pass "Post-migration: migrated VSI → ${VMWARE_VM_B_IP}: reachable (0% loss)"
else
  log_fail "Post-migration: migrated VSI → ${VMWARE_VM_B_IP}: ${LOSS}% loss"
  FAILURES=$((FAILURES + 1))
fi

# Test 4: VMware VM-B still reachable from VPC
RESULT=$(run_on_vsi "$TEST_VSI_1_IP" "ping -c 5 -W 5 ${VMWARE_VM_B_IP} 2>&1" || true)
LOSS=$(echo "$RESULT" | grep -oP '[0-9]+(?=% packet loss)')
if [[ "$LOSS" == "0" ]]; then
  log_pass "Post-migration: test-vsi-1 → ${VMWARE_VM_B_IP}: still reachable (0% loss)"
else
  log_fail "Post-migration: test-vsi-1 → ${VMWARE_VM_B_IP}: ${LOSS}% loss"
  FAILURES=$((FAILURES + 1))
fi

# ───────────────────────────────────────────────────────────
# Step 6: Cleanup (optional)
# ───────────────────────────────────────────────────────────
if [[ "$NO_CLEANUP" == "true" ]]; then
  log_info "Skipping cleanup (--no-cleanup flag set)"
else
  log_info "Step 6: Restoring original state"

  # Remove migrated IP advertisement from VPC BGP
  run_on_vsi "$L2VPN_PRIVATE_IP" "vtysh -c 'conf t' -c 'router bgp ${BGP_LOCAL_AS}' -c 'address-family ipv4 unicast' -c 'no network ${VMWARE_VM_A_IP}/32' -c 'end'"

  # Remove local route override
  run_on_vsi "$L2VPN_PRIVATE_IP" "ip route del ${VMWARE_VM_A_IP}/32 2>/dev/null || true"

  # Delete migrated VSI
  log_info "Deleting migrated VSI"
  ibmcloud is instance-delete "$MIGRATED_VSI_ID" --force 2>/dev/null || true
  sleep 30

  # Power VM-A back on
  log_info "Powering VM-A back on"
  vc_power_on "$VM_A_ID"

  # Re-advertise on VMware side
  log_info "Re-advertising ${VMWARE_VM_A_IP}/32 on VMware BGP"
  run_on_vmware "vtysh -c 'conf t' -c 'router bgp ${BGP_REMOTE_AS}' -c 'address-family ipv4 unicast' -c 'network ${VMWARE_VM_A_IP}/32' -c 'end'"

  sleep 10

  # Verify restoration
  RESULT=$(run_on_vsi "$TEST_VSI_1_IP" "ping -c 4 -W 5 ${VMWARE_VM_A_IP} 2>&1" || true)
  LOSS=$(echo "$RESULT" | grep -oP '[0-9]+(?=% packet loss)')
  if [[ "$LOSS" == "0" ]]; then
    log_pass "Restoration: ${VMWARE_VM_A_IP} reachable again via VMware"
  else
    log_warn "Restoration: ${VMWARE_VM_A_IP} may need more time to converge (${LOSS}% loss)"
  fi
fi

# ───────────────────────────────────────────────────────────
# Results
# ───────────────────────────────────────────────────────────
if [[ "$FAILURES" -eq 0 ]]; then
  log_pass "Stage 6 PASSED: VM migration simulation successful"
else
  log_fail "Stage 6 FAILED: $FAILURES check(s) failed"
  exit 1
fi
