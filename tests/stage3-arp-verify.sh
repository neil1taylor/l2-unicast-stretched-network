#!/usr/bin/env bash
# Stage 3: Verify ARP proxy returns L2 VPN VSI MAC, not remote VM MAC

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../lib/common.sh"
source "${SCRIPT_DIR}/../lib/ibmcloud.sh"
source "${SCRIPT_DIR}/../lib/ssh.sh"
init

log_info "Stage 3: ARP Proxy Verification"

# Helper to run commands on test VSIs via jump host
run_on_test_vsi() {
  local ip="$1"
  shift
  echo "$*" | ssh $SSH_OPTS -i "$SSH_KEY_PATH" -J ubuntu@"$L2VPN_PRIVATE_IP" ubuntu@"$ip" "sudo bash -s"
}

# Get the L2 VPN VSI NIC MAC from the running interface
L2VPN_MAC=$(run_on_vsi "$L2VPN_PRIVATE_IP" "cat /sys/class/net/ens3/address")
log_info "L2 VPN VSI NIC MAC: $L2VPN_MAC"

# On test-vsi-1: flush ARP, ping on-prem IP, check ARP resolution
run_on_test_vsi "$TEST_VSI_1_IP" "ip neigh flush all 2>/dev/null" || true

log_info "Pinging ${VMWARE_VM_A_IP} from test-vsi-1 to trigger ARP"
run_on_test_vsi "$TEST_VSI_1_IP" "ping -c 2 -W 5 ${VMWARE_VM_A_IP} 2>/dev/null" || true

# Read ARP entry
ARP_MAC=$(run_on_test_vsi "$TEST_VSI_1_IP" "ip neigh show ${VMWARE_VM_A_IP} 2>/dev/null | awk '{print \$5}'" || true)

if [[ -z "$ARP_MAC" ]]; then
  log_fail "No ARP entry for ${VMWARE_VM_A_IP} on test-vsi-1"
  exit 1
fi

log_info "ARP resolved ${VMWARE_VM_A_IP} to MAC: $ARP_MAC"

# The MAC should be the L2 VPN VSI MAC (proxy ARP), NOT the VMware VM MAC
# Normalize MAC format for comparison (lowercase, colon-separated)
NORMALIZED_ARP=$(echo "$ARP_MAC" | tr '[:upper:]' '[:lower:]')
NORMALIZED_L2VPN=$(echo "$L2VPN_MAC" | tr '[:upper:]' '[:lower:]')

if [[ "$NORMALIZED_ARP" == "$NORMALIZED_L2VPN" ]]; then
  log_pass "ARP proxy working: ${VMWARE_VM_A_IP} resolves to L2 VPN VSI MAC ($ARP_MAC)"
else
  log_fail "ARP proxy NOT working: ${VMWARE_VM_A_IP} resolved to $ARP_MAC (expected L2 VPN VSI MAC: $L2VPN_MAC)"
  exit 1
fi

log_pass "Stage 3 PASSED: Proxy ARP correctly returns L2 VPN VSI MAC"
