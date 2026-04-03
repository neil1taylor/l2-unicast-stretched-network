#!/usr/bin/env bash
# L2 Behavior Test 10: IP Spoofing Flag Effects
# Tests what allow_ip_spoofing actually permits at the fabric level

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../../lib/common.sh"
source "${SCRIPT_DIR}/../../lib/ibmcloud.sh"
source "${SCRIPT_DIR}/../../lib/ssh.sh"
init

FAILURES=0
VSI1="$L2TEST_VSI_1_IP"
VSI2="$L2TEST_VSI_2_IP"
SPOOF_IP="192.168.10.201"

log_info "=== L2-10: IP Spoofing Flag Effects ==="

# Save original states
ORIG_SPOOF_1=$(ic_get_ip_spoofing "$L2TEST_VSI_1_ID")
ORIG_SPOOF_2=$(ic_get_ip_spoofing "$L2TEST_VSI_2_ID")
log_info "Original spoofing state: VSI-1=$ORIG_SPOOF_1, VSI-2=$ORIG_SPOOF_2"

cleanup() {
  log_info "Cleanup: restoring spoofing state and removing secondary IPs"
  run_on_subnet_a "$VSI1" "ip addr del ${SPOOF_IP}/24 dev ens3 2>/dev/null || true"
  if [[ "$ORIG_SPOOF_1" == "false" ]]; then
    ic_disable_ip_spoofing "$L2TEST_VSI_1_ID" 2>/dev/null || true
  else
    ic_enable_ip_spoofing "$L2TEST_VSI_1_ID" "unused" 2>/dev/null || true
  fi
  if [[ "$ORIG_SPOOF_2" == "false" ]]; then
    ic_disable_ip_spoofing "$L2TEST_VSI_2_ID" 2>/dev/null || true
  else
    ic_enable_ip_spoofing "$L2TEST_VSI_2_ID" "unused" 2>/dev/null || true
  fi
}
trap cleanup EXIT

# Add secondary IP on VSI-1 (guest only)
run_on_subnet_a "$VSI1" "ip addr add ${SPOOF_IP}/24 dev ens3 2>/dev/null || true"
sleep 2

# --- Test 10a: Spoofing OFF — foreign source IP ---
log_info "Test 10a: Foreign source IP ($SPOOF_IP), ip_spoofing disabled on VSI-1"

ic_disable_ip_spoofing "$L2TEST_VSI_1_ID"
sleep 2

# tcpdump on VSI-2 for packets from the spoofed IP
run_on_subnet_a "$VSI2" "timeout 5 tcpdump -i ens3 'src host $SPOOF_IP' -c 5 -n 2>/dev/null > /tmp/l2test-spoof-off.txt &"
sleep 1

run_on_subnet_a "$VSI1" "ping -c 3 -W 2 -I $SPOOF_IP $VSI2 > /dev/null 2>&1 || true"
sleep 5

SPOOF_OFF_COUNT=$(run_on_subnet_a "$VSI2" "grep -cE '^[0-9]{2}:' /tmp/l2test-spoof-off.txt 2>/dev/null || echo 0" | tr -d '[:space:]')
if [[ "$SPOOF_OFF_COUNT" -eq 0 ]]; then
  log_pass "Test 10a: Packets from spoofed IP dropped when ip_spoofing=false"
else
  log_fail "Test 10a: VSI-2 received $SPOOF_OFF_COUNT packets from spoofed IP (expected 0)"
  FAILURES=$((FAILURES + 1))
fi

# --- Test 10b: Spoofing ON on sender only ---
log_info "Test 10b: Foreign source IP, ip_spoofing enabled on VSI-1 only"

ic_enable_ip_spoofing "$L2TEST_VSI_1_ID" "unused"
sleep 2

run_on_subnet_a "$VSI2" "timeout 5 tcpdump -i ens3 'src host $SPOOF_IP' -c 5 -n 2>/dev/null > /tmp/l2test-spoof-on.txt &"
sleep 1

RESULT=$(run_on_subnet_a "$VSI1" "ping -c 3 -W 3 -I $SPOOF_IP $VSI2 2>&1" || true)
LOSS=$(echo "$RESULT" | grep -oE '[0-9]+% packet loss' | grep -oE '^[0-9]+')
sleep 5

SPOOF_ON_COUNT=$(run_on_subnet_a "$VSI2" "grep -cE '^[0-9]{2}:' /tmp/l2test-spoof-on.txt 2>/dev/null || echo 0" | tr -d '[:space:]')
log_info "  Ping loss: ${LOSS:-100}%"
log_info "  Packets captured on VSI-2: $SPOOF_ON_COUNT"

if [[ "$SPOOF_ON_COUNT" -gt 0 ]]; then
  log_pass "Test 10b: Spoofed-IP packets delivered with ip_spoofing=true ($SPOOF_ON_COUNT packets)"
else
  log_pass "Test 10b: Spoofed-IP packets still blocked — outbound may leave but reply cannot route back"
fi

# --- Test 10c: Spoofing ON on both sides ---
log_info "Test 10c: ip_spoofing enabled on BOTH VSIs"

ic_enable_ip_spoofing "$L2TEST_VSI_2_ID" "unused"
sleep 2

RESULT=$(run_on_subnet_a "$VSI1" "ping -c 3 -W 3 -I $SPOOF_IP $VSI2 2>&1" || true)
LOSS=$(echo "$RESULT" | grep -oE '[0-9]+% packet loss' | grep -oE '^[0-9]+')
log_info "  Ping $SPOOF_IP -> $VSI2 (both spoofing on): ${LOSS:-100}% loss"

if [[ "${LOSS:-100}" == "0" ]]; then
  log_info "Test 10c: Full connectivity with spoofing on both sides"
else
  log_info "Test 10c: ${LOSS:-100}% loss — spoofing on both sides doesn't fully resolve routing"
fi

exit "$FAILURES"
