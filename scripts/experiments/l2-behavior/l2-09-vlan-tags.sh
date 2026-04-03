#!/usr/bin/env bash
# L2 Behavior Test 09: 802.1Q VLAN Tagging
# Tests whether VPC fabric passes VLAN-tagged frames between VSIs

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../../lib/common.sh"
source "${SCRIPT_DIR}/../../lib/ssh.sh"
init

FAILURES=0
VSI1="$L2TEST_VSI_1_IP"
VSI2="$L2TEST_VSI_2_IP"

log_info "=== L2-09: 802.1Q VLAN Tagging ==="

cleanup() {
  log_info "Cleanup: removing VLAN interfaces"
  run_on_subnet_a "$VSI1" "ip link del ens3.100 2>/dev/null || true"
  run_on_subnet_a "$VSI2" "ip link del ens3.100 2>/dev/null || true"
}
trap cleanup EXIT

# --- Test 9a: VLAN sub-interface communication ---
log_info "Test 9a: Create VLAN 100 sub-interfaces and attempt communication"

# Create VLAN sub-interfaces on both VSIs
run_on_subnet_a "$VSI1" "
  ip link add link ens3 name ens3.100 type vlan id 100
  ip addr add 10.99.99.1/24 dev ens3.100
  ip link set ens3.100 up
"
run_on_subnet_a "$VSI2" "
  ip link add link ens3 name ens3.100 type vlan id 100
  ip addr add 10.99.99.2/24 dev ens3.100
  ip link set ens3.100 up
"
sleep 2

# Verify interfaces are up
VLAN1_STATE=$(run_on_subnet_a "$VSI1" "ip link show ens3.100 | grep -oE 'state [A-Z]+' | awk '{print \$2}'")
VLAN2_STATE=$(run_on_subnet_a "$VSI2" "ip link show ens3.100 | grep -oE 'state [A-Z]+' | awk '{print \$2}'")
log_info "  VSI-1 ens3.100 state: $VLAN1_STATE"
log_info "  VSI-2 ens3.100 state: $VLAN2_STATE"

# Ping over VLAN
RESULT=$(run_on_subnet_a "$VSI1" "ping -c 3 -W 3 -I ens3.100 10.99.99.2 2>&1" || true)
LOSS=$(echo "$RESULT" | grep -oE '[0-9]+% packet loss' | grep -oE '^[0-9]+')

if [[ "$LOSS" == "100" || -z "$LOSS" ]]; then
  log_pass "Test 9a: VLAN-tagged communication fails (fabric strips or drops 802.1Q tags)"
else
  log_fail "Test 9a: VLAN-tagged ping works with ${LOSS}% loss (expected 100%)"
  FAILURES=$((FAILURES + 1))
fi

# --- Test 9b: tcpdump for VLAN-tagged frames ---
log_info "Test 9b: tcpdump on VSI-2 ens3 for VLAN-tagged frames"

run_on_subnet_a "$VSI2" "timeout 5 tcpdump -i ens3 'vlan 100 and host 10.99.99.1' -c 5 -n 2>/dev/null > /tmp/l2test-vlan.txt &"
sleep 1

# Send packets via VLAN interface
run_on_subnet_a "$VSI1" "ping -c 3 -W 2 -I ens3.100 10.99.99.2 > /dev/null 2>&1 || true"
sleep 5

VLAN_COUNT=$(run_on_subnet_a "$VSI2" "grep -cE '^[0-9]{2}:' /tmp/l2test-vlan.txt 2>/dev/null || echo 0" | tr -d '[:space:]')
if [[ "$VLAN_COUNT" -eq 0 ]]; then
  log_pass "Test 9b: No VLAN-tagged frames captured on VSI-2 (fabric does not pass 802.1Q)"
else
  log_fail "Test 9b: VSI-2 captured $VLAN_COUNT VLAN-tagged frames (expected 0)"
  FAILURES=$((FAILURES + 1))
fi

exit "$FAILURES"
