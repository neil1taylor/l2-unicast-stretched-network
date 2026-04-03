#!/usr/bin/env bash
# L2 Behavior Test 06: Secondary IPs (Guest-Only, No API)
# Tests whether a guest-configured IP (not API-reserved) works for communication

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../../lib/common.sh"
source "${SCRIPT_DIR}/../../lib/ibmcloud.sh"
source "${SCRIPT_DIR}/../../lib/ssh.sh"
init

FAILURES=0
VSI1="$L2TEST_VSI_1_IP"
VSI2="$L2TEST_VSI_2_IP"
SECONDARY_IP="192.168.10.200"

log_info "=== L2-06: Secondary IPs (Guest-Only, No API Reservation) ==="

# Save original ip_spoofing state for cleanup
ORIG_SPOOFING=$(ic_get_ip_spoofing "$L2TEST_VSI_1_ID")
log_info "VSI-1 original ip_spoofing: $ORIG_SPOOFING"

cleanup() {
  log_info "Cleanup: removing secondary IP and restoring spoofing state"
  run_on_subnet_a "$VSI1" "ip addr del ${SECONDARY_IP}/24 dev ens3 2>/dev/null || true"
  if [[ "$ORIG_SPOOFING" == "false" ]]; then
    ic_disable_ip_spoofing "$L2TEST_VSI_1_ID" 2>/dev/null || true
  fi
}
trap cleanup EXIT

# --- Test 6a: Secondary IP without ip_spoofing ---
log_info "Test 6a: Guest-only secondary IP, ip_spoofing disabled"

# Ensure spoofing is off
if [[ "$ORIG_SPOOFING" == "true" ]]; then
  ic_disable_ip_spoofing "$L2TEST_VSI_1_ID"
fi

# Add secondary IP on VSI-1 (guest only, not reserved in API)
run_on_subnet_a "$VSI1" "ip addr add ${SECONDARY_IP}/24 dev ens3 2>/dev/null || true"
sleep 2

# Try to ping from VSI-2
RESULT=$(run_on_subnet_a "$VSI2" "ping -c 3 -W 3 $SECONDARY_IP 2>&1" || true)
LOSS=$(echo "$RESULT" | grep -oE '[0-9]+% packet loss' | grep -oE '^[0-9]+')

if [[ "$LOSS" == "100" || -z "$LOSS" ]]; then
  log_pass "Test 6a: Unreserved secondary IP unreachable without ip_spoofing (100% loss)"
else
  log_fail "Test 6a: Secondary IP reachable with ${LOSS}% loss (expected 100% — no API reservation)"
  FAILURES=$((FAILURES + 1))
fi

# Also test outbound from the secondary IP
OUTBOUND=$(run_on_subnet_a "$VSI1" "ping -c 3 -W 3 -I $SECONDARY_IP $VSI2 2>&1" || true)
OUT_LOSS=$(echo "$OUTBOUND" | grep -oE '[0-9]+% packet loss' | grep -oE '^[0-9]+')
log_info "  Outbound from $SECONDARY_IP -> VSI-2: ${OUT_LOSS:-100}% loss"

# --- Test 6b: Secondary IP with ip_spoofing enabled ---
log_info "Test 6b: Guest-only secondary IP, ip_spoofing enabled"

ic_enable_ip_spoofing "$L2TEST_VSI_1_ID" "unused"
sleep 2

# Try inbound — ping from VSI-2
RESULT=$(run_on_subnet_a "$VSI2" "ping -c 3 -W 3 $SECONDARY_IP 2>&1" || true)
LOSS=$(echo "$RESULT" | grep -oE '[0-9]+% packet loss' | grep -oE '^[0-9]+')
log_info "  Inbound VSI-2 -> $SECONDARY_IP: ${LOSS:-100}% loss"

if [[ "$LOSS" == "100" || -z "$LOSS" ]]; then
  log_pass "Test 6b: Inbound still fails even with ip_spoofing (no ARP proxy for unreserved IP)"
else
  log_fail "Test 6b: Inbound works with ${LOSS}% loss — unexpected, fabric may have ARP proxy for spoofing-enabled VNI"
  FAILURES=$((FAILURES + 1))
fi

# Try outbound from the secondary IP with spoofing enabled
OUTBOUND=$(run_on_subnet_a "$VSI1" "ping -c 3 -W 3 -I $SECONDARY_IP $VSI2 2>&1" || true)
OUT_LOSS=$(echo "$OUTBOUND" | grep -oE '[0-9]+% packet loss' | grep -oE '^[0-9]+')
log_info "  Outbound $SECONDARY_IP -> VSI-2 (spoofing on): ${OUT_LOSS:-100}% loss"

if [[ "${OUT_LOSS:-100}" == "0" ]]; then
  log_pass "Test 6b: Outbound from spoofed IP works (ip_spoofing allows foreign source IP)"
elif [[ "${OUT_LOSS:-100}" == "100" ]]; then
  log_pass "Test 6b: Outbound from spoofed IP fails (fabric validates beyond source IP)"
else
  log_info "Test 6b: Partial success — ${OUT_LOSS}% loss outbound with spoofing"
fi

exit "$FAILURES"
