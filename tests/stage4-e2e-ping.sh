#!/usr/bin/env bash
# Stage 4: End-to-end ping between VPC and on-premises (via VXLAN bridge)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../lib/common.sh"
source "${SCRIPT_DIR}/../lib/ssh.sh"
init

log_info "Stage 4: End-to-End Ping"

# Helper to run commands on test VSIs via jump host
run_on_test_vsi() {
  local ip="$1"
  shift
  echo "$*" | ssh $SSH_OPTS -i "$SSH_KEY_PATH" -J ubuntu@"$L2VPN_PRIVATE_IP" ubuntu@"$ip" "sudo bash -s"
}

FAILURES=0

# VPC -> on-prem (test-vsi-1 -> VMware VM-A)
log_info "Ping from test-vsi-1 ($TEST_VSI_1_IP) -> VMware VM-A ($VMWARE_VM_A_IP)"
RESULT=$(run_on_test_vsi "$TEST_VSI_1_IP" "ping -c 10 -W 5 $VMWARE_VM_A_IP 2>&1" || true)
LOSS=$(echo "$RESULT" | grep -oE '[0-9]+% packet loss' | grep -oE '^[0-9]+')

if [[ "$LOSS" == "0" ]]; then
  RTT=$(echo "$RESULT" | grep -oE 'min/avg/max.*= [0-9./]+' | grep -oE '[0-9./]+$')
  log_pass "VPC -> on-prem: 0% loss (rtt: $RTT ms)"
else
  log_fail "VPC -> on-prem: ${LOSS}% packet loss"
  FAILURES=$((FAILURES + 1))
fi

# VPC -> on-prem (test-vsi-1 -> VMware VM-B)
log_info "Ping from test-vsi-1 ($TEST_VSI_1_IP) -> VMware VM-B ($VMWARE_VM_B_IP)"
RESULT=$(run_on_test_vsi "$TEST_VSI_1_IP" "ping -c 10 -W 5 $VMWARE_VM_B_IP 2>&1" || true)
LOSS=$(echo "$RESULT" | grep -oE '[0-9]+% packet loss' | grep -oE '^[0-9]+')

if [[ "$LOSS" == "0" ]]; then
  RTT=$(echo "$RESULT" | grep -oE 'min/avg/max.*= [0-9./]+' | grep -oE '[0-9./]+$')
  log_pass "VPC -> on-prem (VM-B): 0% loss (rtt: $RTT ms)"
else
  log_fail "VPC -> on-prem (VM-B): ${LOSS}% packet loss"
  FAILURES=$((FAILURES + 1))
fi

if [[ "$FAILURES" -eq 0 ]]; then
  log_pass "Stage 4 PASSED: End-to-end connectivity verified"
else
  log_fail "Stage 4 FAILED: $FAILURES ping test(s) failed"
  exit 1
fi
