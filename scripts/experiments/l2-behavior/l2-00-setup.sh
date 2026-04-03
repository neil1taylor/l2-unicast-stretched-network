#!/usr/bin/env bash
# L2 Behavior Test 00: Prerequisite verification and baseline capture

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../../lib/common.sh"
source "${SCRIPT_DIR}/../../lib/ssh.sh"
init

FAILURES=0
VSI1="$L2TEST_VSI_1_IP"
VSI2="$L2TEST_VSI_2_IP"

log_info "=== L2-00: Prerequisite Verification ==="

# Verify SSH reachability
require_subnet_a_ssh "$VSI1" "l2test-vsi-1"
require_subnet_a_ssh "$VSI2" "l2test-vsi-2"

# Verify required tools on both VSIs
REQUIRED_TOOLS="tcpdump netcat tracepath mtr python3"
for tool in $REQUIRED_TOOLS; do
  for label in "vsi-1:$VSI1" "vsi-2:$VSI2"; do
    name="${label%%:*}"
    ip="${label##*:}"
    EXISTS=$(run_on_subnet_a "$ip" "which $tool 2>/dev/null | wc -l" | tr -d '[:space:]')
    if [[ "$EXISTS" -gt 0 ]]; then
      log_pass "$name has $tool"
    else
      log_fail "$name missing $tool"
      FAILURES=$((FAILURES + 1))
    fi
  done
done

# Capture baseline info
log_info "--- Baseline: l2test-vsi-1 ---"
VSI1_MAC=$(run_on_subnet_a "$VSI1" "ip link show ens3 | grep -oE 'link/ether [^ ]+' | awk '{print \$2}'")
VSI1_GW=$(run_on_subnet_a "$VSI1" "ip route show default | awk '{print \$3}'")
log_info "  IP: $VSI1  MAC: $VSI1_MAC  Gateway: $VSI1_GW"

log_info "--- Baseline: l2test-vsi-2 ---"
VSI2_MAC=$(run_on_subnet_a "$VSI2" "ip link show ens3 | grep -oE 'link/ether [^ ]+' | awk '{print \$2}'")
VSI2_GW=$(run_on_subnet_a "$VSI2" "ip route show default | awk '{print \$3}'")
log_info "  IP: $VSI2  MAC: $VSI2_MAC  Gateway: $VSI2_GW"

# Verify basic connectivity between VSIs (unicast ping should work)
RESULT=$(run_on_subnet_a "$VSI1" "ping -c 3 -W 3 $VSI2 2>&1" || true)
LOSS=$(echo "$RESULT" | grep -oE '[0-9]+% packet loss' | grep -oE '^[0-9]+')
if [[ "$LOSS" == "0" ]]; then
  log_pass "Unicast ping VSI-1 -> VSI-2: 0% loss"
else
  log_fail "Unicast ping VSI-1 -> VSI-2: ${LOSS}% loss"
  FAILURES=$((FAILURES + 1))
fi

echo ""
log_info "Baseline captured. Ready for L2 behavior tests."
exit "$FAILURES"
