#!/usr/bin/env bash
# Stage 6: End-to-end TCP between VPC and VMware VMs (via VXLAN bridge)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../../lib/common.sh"
source "${SCRIPT_DIR}/../../lib/ssh.sh"
init

log_info "Stage 6: End-to-End TCP (VMware VMs)"

require_subnet_a_ssh "$TEST_VSI_1_IP" "test-vsi-1"

FAILURES=0

# TCP to VM-A SSH port
log_info "TCP from test-vsi-1 ($TEST_VSI_1_IP) -> VMware VM-A ($VMWARE_VM_A_IP) port 22"
TCP_A=$(run_on_subnet_a "$TEST_VSI_1_IP" "timeout 10 bash -c 'echo > /dev/tcp/${VMWARE_VM_A_IP}/22' 2>&1 && echo 'OK' || echo 'FAIL'" || echo "FAIL")
if [[ "$TCP_A" == *"OK"* ]]; then
  log_pass "TCP to VM-A:22 connected"
else
  log_fail "TCP to VM-A:22 failed"
  FAILURES=$((FAILURES + 1))
fi

# TCP to VM-B SSH port
log_info "TCP from test-vsi-1 ($TEST_VSI_1_IP) -> VMware VM-B ($VMWARE_VM_B_IP) port 22"
TCP_B=$(run_on_subnet_a "$TEST_VSI_1_IP" "timeout 10 bash -c 'echo > /dev/tcp/${VMWARE_VM_B_IP}/22' 2>&1 && echo 'OK' || echo 'FAIL'" || echo "FAIL")
if [[ "$TCP_B" == *"OK"* ]]; then
  log_pass "TCP to VM-B:22 connected"
else
  log_fail "TCP to VM-B:22 failed"
  FAILURES=$((FAILURES + 1))
fi

if [[ "$FAILURES" -eq 0 ]]; then
  log_pass "Stage 6 PASSED: TCP connectivity to VMware VMs verified"
else
  log_fail "Stage 6 FAILED: $FAILURES TCP test(s) failed"
  exit 1
fi
