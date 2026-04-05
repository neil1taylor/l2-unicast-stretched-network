#!/usr/bin/env bash
# Stage 9: Full VM migration simulation (VXLAN bridge — no BGP manipulation)
# Tests: baseline ping → iperf3 bandwidth → power off VM-A → provision VSI with same IP → GARP → verify → iperf3 comparison

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../../lib/common.sh"
source "${SCRIPT_DIR}/../../lib/ibmcloud.sh"
source "${SCRIPT_DIR}/../../lib/ssh.sh"
source "${SCRIPT_DIR}/../../lib/vcenter.sh"
init

NO_CLEANUP=false
if [[ "${1:-}" == "--no-cleanup" ]]; then
  NO_CLEANUP=true
fi

ic_login

log_info "Stage 9: VM Migration Simulation"

require_subnet_a_ssh "$TEST_VSI_1_IP" "test-vsi-1"

# Validate required config
for var in VMWARE_VM_A_NAME VMWARE_VM_A_IP VMWARE_VM_B_IP VMWARE_L2VPN_HOST_IP; do
  if [[ -z "${!var:-}" ]]; then
    log_error "$var not set in scripts/build/00-vpc.conf"
    exit 1
  fi
done

FAILURES=0

# VMware L2 VPN Host bridge IP on workload segment (set in script 07)
VMWARE_BRIDGE_IP="192.168.10.5"

# iperf3 duration in seconds
IPERF_DURATION=10

# Run iperf3 client on test-vsi-1, return JSON output
# Usage: run_iperf_client <server-ip>
run_iperf_client() {
  local server_ip="$1"
  run_on_subnet_a "$TEST_VSI_1_IP" "iperf3 -c $server_ip -t $IPERF_DURATION -J 2>/dev/null"
}

# Extract bandwidth in Mbps from iperf3 JSON output
# Usage: parse_iperf_bw <json>
parse_iperf_bw() {
  local json="$1"
  echo "$json" | jq -r '.end.sum_received.bits_per_second // 0' 2>/dev/null | awk '{printf "%.1f", $1/1000000}'
}

# Pre/post bandwidth results (populated by iperf steps)
PRE_MIGRATION_BW=""
POST_MIGRATION_BW=""

# ───────────────────────────────────────────────────────────
# Step 1: Baseline — verify both VMware VMs are reachable
# ───────────────────────────────────────────────────────────
log_info "Step 1: Baseline connectivity"

for VM_IP in "$VMWARE_VM_A_IP" "$VMWARE_VM_B_IP"; do
  RESULT=$(run_on_subnet_a "$TEST_VSI_1_IP" "ping -c 4 -W 5 $VM_IP 2>&1" || true)
  LOSS=$(echo "$RESULT" | grep -oE '[0-9]+% packet loss' | grep -oE '^[0-9]+')
  if [[ "$LOSS" == "0" ]]; then
    log_pass "Baseline: test-vsi-1 → $VM_IP: reachable"
  else
    log_fail "Baseline: test-vsi-1 → $VM_IP: ${LOSS}% loss"
    FAILURES=$((FAILURES + 1))
  fi
done

if [[ "$FAILURES" -gt 0 ]]; then
  log_fail "Baseline failed — cannot proceed with migration test"
  exit 1
fi

# ───────────────────────────────────────────────────────────
# Step 1b: Pre-migration iperf3 (test-vsi-1 → VMware, via tunnel)
# ───────────────────────────────────────────────────────────
log_info "Step 1b: Pre-migration bandwidth (test-vsi-1 → VMware L2 VPN Host via tunnel)"

# Install iperf3 on test-vsi-1 and VMware L2 VPN Host
log_info "Installing iperf3 on test-vsi-1 and VMware L2 VPN Host"
run_on_subnet_a "$TEST_VSI_1_IP" "DEBIAN_FRONTEND=noninteractive apt-get install -y -qq iperf3 2>/dev/null" || true
run_on_vmware "sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq iperf3 2>/dev/null" || true

# Start iperf3 server on VMware L2 VPN Host (bridge IP, one-off daemon)
log_info "Starting iperf3 server on VMware L2 VPN Host ($VMWARE_BRIDGE_IP)"
run_on_vmware "sudo pkill -9 iperf3 2>/dev/null; sudo iperf3 -s -B $VMWARE_BRIDGE_IP -D -1" || true
sleep 2

# Run iperf3 client from test-vsi-1
IPERF_PRE_JSON=$(run_iperf_client "$VMWARE_BRIDGE_IP" 2>/dev/null || true)
if [[ -n "$IPERF_PRE_JSON" ]] && echo "$IPERF_PRE_JSON" | jq -e '.end' &>/dev/null; then
  PRE_MIGRATION_BW=$(parse_iperf_bw "$IPERF_PRE_JSON")
  log_pass "Pre-migration bandwidth (via tunnel): ${PRE_MIGRATION_BW} Mbps"
else
  log_warn "Pre-migration iperf3 failed — skipping bandwidth comparison"
fi

# Clean up server
run_on_vmware "sudo pkill -9 iperf3 2>/dev/null" || true

# ───────────────────────────────────────────────────────────
# Step 2: Power off VMware VM-A via vCenter API
# ───────────────────────────────────────────────────────────
log_info "Step 2: Powering off VMware VM-A ($VMWARE_VM_A_NAME)"
vc_get_session
VM_A_ID=$(vc_find_vm "$VMWARE_VM_A_NAME")
vc_power_off "$VM_A_ID"

# Wait for MAC to age out of bridge FDB
log_info "Waiting for MAC to age out of bridge FDB (30s)"
sleep 30

# ───────────────────────────────────────────────────────────
# Step 3: Provision migrated VSI in VPC with same IP
# ───────────────────────────────────────────────────────────
log_info "Step 3: Provisioning migrated VSI with IP ${VMWARE_VM_A_IP}"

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

# Send GARP to update bridge FDB — this is the key step
log_info "Sending gratuitous ARP for ${VMWARE_VM_A_IP}"
run_on_vsi "$MIGRATED_VSI_IP" "arping -c 3 -A -I \$(ip -o link show | awk -F': ' '/^[0-9]+: e/{print \$2}' | head -1) ${VMWARE_VM_A_IP} 2>/dev/null" || true

# Wait for bridge to learn new MAC location
sleep 5

# ───────────────────────────────────────────────────────────
# Step 4: Verify post-migration connectivity
# ───────────────────────────────────────────────────────────
log_info "Step 4: Post-migration connectivity checks"

# Test 1: VPC test-vsi-1 → migrated IP (should reach VPC VSI now)
RESULT=$(run_on_subnet_a "$TEST_VSI_1_IP" "ping -c 5 -W 5 ${VMWARE_VM_A_IP} 2>&1" || true)
LOSS=$(echo "$RESULT" | grep -oE '[0-9]+% packet loss' | grep -oE '^[0-9]+')
if [[ "$LOSS" == "0" ]]; then
  log_pass "Post-migration: test-vsi-1 → ${VMWARE_VM_A_IP}: reachable (0% loss)"
else
  log_fail "Post-migration: test-vsi-1 → ${VMWARE_VM_A_IP}: ${LOSS}% loss"
  FAILURES=$((FAILURES + 1))
fi

# Test 2: VMware VM-B → migrated IP (should reach VPC VSI via tunnel)
RESULT=$(run_on_vmware "ping -c 5 -W 5 ${VMWARE_VM_A_IP} 2>&1" || true)
LOSS=$(echo "$RESULT" | grep -oE '[0-9]+% packet loss' | grep -oE '^[0-9]+')
if [[ "$LOSS" == "0" ]]; then
  log_pass "Post-migration: VMware → ${VMWARE_VM_A_IP}: reachable via tunnel (0% loss)"
else
  log_fail "Post-migration: VMware → ${VMWARE_VM_A_IP}: ${LOSS}% loss"
  FAILURES=$((FAILURES + 1))
fi

# Test 3: VMware VM-B still reachable from VPC
RESULT=$(run_on_subnet_a "$TEST_VSI_1_IP" "ping -c 5 -W 5 ${VMWARE_VM_B_IP} 2>&1" || true)
LOSS=$(echo "$RESULT" | grep -oE '[0-9]+% packet loss' | grep -oE '^[0-9]+')
if [[ "$LOSS" == "0" ]]; then
  log_pass "Post-migration: test-vsi-1 → ${VMWARE_VM_B_IP}: still reachable (0% loss)"
else
  log_fail "Post-migration: test-vsi-1 → ${VMWARE_VM_B_IP}: ${LOSS}% loss"
  FAILURES=$((FAILURES + 1))
fi

# ───────────────────────────────────────────────────────────
# Step 4b: Post-migration iperf3 (test-vsi-1 → migrated VSI, VPC local)
# ───────────────────────────────────────────────────────────
log_info "Step 4b: Post-migration bandwidth (test-vsi-1 → migrated VSI, VPC local)"

# Determine iperf3 target IP on migrated VSI
IPERF_TARGET_IP="${VMWARE_VM_A_IP}"

# Install iperf3 on migrated VSI
log_info "Installing iperf3 on migrated VSI"
run_on_vsi "$MIGRATED_VSI_IP" "DEBIAN_FRONTEND=noninteractive apt-get install -y -qq iperf3 2>/dev/null" || true

# Start iperf3 server on migrated VSI (one-off daemon)
log_info "Starting iperf3 server on migrated VSI ($IPERF_TARGET_IP)"
run_on_vsi "$MIGRATED_VSI_IP" "pkill -9 iperf3 2>/dev/null; iperf3 -s -B $IPERF_TARGET_IP -D -1" || true
sleep 2

# Run iperf3 client from test-vsi-1
IPERF_POST_JSON=$(run_iperf_client "$IPERF_TARGET_IP" 2>/dev/null || true)
if [[ -n "$IPERF_POST_JSON" ]] && echo "$IPERF_POST_JSON" | jq -e '.end' &>/dev/null; then
  POST_MIGRATION_BW=$(parse_iperf_bw "$IPERF_POST_JSON")
  log_pass "Post-migration bandwidth (VPC local): ${POST_MIGRATION_BW} Mbps"
else
  log_warn "Post-migration iperf3 failed — skipping bandwidth comparison"
fi

# Clean up server
run_on_vsi "$MIGRATED_VSI_IP" "pkill -9 iperf3 2>/dev/null" || true

# ───────────────────────────────────────────────────────────
# Step 4c: Bandwidth comparison
# ───────────────────────────────────────────────────────────
if [[ -n "$PRE_MIGRATION_BW" && -n "$POST_MIGRATION_BW" ]]; then
  SPEEDUP=$(awk "BEGIN {if ($PRE_MIGRATION_BW > 0) printf \"%.1fx\", $POST_MIGRATION_BW / $PRE_MIGRATION_BW; else print \"N/A\"}")
  echo ""
  echo "  ┌──────────────────────────────────────────────────┐"
  echo "  │          IPERF3 BANDWIDTH COMPARISON             │"
  echo "  ├──────────────────────────────────────────────────┤"
  printf "  │  Pre-migration  (via tunnel):  %8s Mbps     │\n" "$PRE_MIGRATION_BW"
  printf "  │  Post-migration (VPC local):   %8s Mbps     │\n" "$POST_MIGRATION_BW"
  printf "  │  Speedup:                      %8s          │\n" "$SPEEDUP"
  echo "  └──────────────────────────────────────────────────┘"
  echo ""
else
  log_info "Bandwidth comparison skipped (iperf3 data incomplete)"
fi

# ───────────────────────────────────────────────────────────
# Step 5: Cleanup (optional)
# ───────────────────────────────────────────────────────────
if [[ "$NO_CLEANUP" == "true" ]]; then
  log_info "Skipping cleanup (--no-cleanup flag set)"
else
  log_info "Step 5: Restoring original state"

  # Delete migrated VSI
  log_info "Deleting migrated VSI"
  ibmcloud is instance-delete "$MIGRATED_VSI_ID" --force 2>/dev/null || true
  sleep 30

  # Power VM-A back on
  log_info "Powering VM-A back on"
  vc_power_on "$VM_A_ID"

  # Wait for VM-A to boot and bridge to re-learn its MAC
  sleep 30

  # Verify restoration
  RESULT=$(run_on_subnet_a "$TEST_VSI_1_IP" "ping -c 4 -W 5 ${VMWARE_VM_A_IP} 2>&1" || true)
  LOSS=$(echo "$RESULT" | grep -oE '[0-9]+% packet loss' | grep -oE '^[0-9]+')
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
  log_pass "Stage 9 PASSED: VM migration simulation successful"
else
  log_fail "Stage 9 FAILED: $FAILURES check(s) failed"
  exit 1
fi
