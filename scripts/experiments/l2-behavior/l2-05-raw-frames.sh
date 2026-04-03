#!/usr/bin/env bash
# L2 Behavior Test 05: Raw L2 / Custom Ethertype Frames
# Tests whether VPC fabric delivers non-IP Ethernet frames

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../../lib/common.sh"
source "${SCRIPT_DIR}/../../lib/ssh.sh"
init

FAILURES=0
VSI1="$L2TEST_VSI_1_IP"
VSI2="$L2TEST_VSI_2_IP"

log_info "=== L2-05: Raw L2 / Custom Ethertype Frames ==="

# Get VSI-2's MAC for addressing raw frames
VSI2_MAC=$(run_on_subnet_a "$VSI2" "ip link show ens3 | grep -oE 'link/ether [^ ]+' | awk '{print \$2}'")
VSI1_MAC=$(run_on_subnet_a "$VSI1" "ip link show ens3 | grep -oE 'link/ether [^ ]+' | awk '{print \$2}'")
log_info "VSI-1 MAC: $VSI1_MAC  VSI-2 MAC: $VSI2_MAC"

# --- Test 5a: Custom ethertype 0x88B5 (IEEE Local Experimental) ---
log_info "Test 5a: Send raw frame with ethertype 0x88B5 (IEEE test ethertype)"

# Start tcpdump on VSI-2 for this ethertype
run_on_subnet_a "$VSI2" "timeout 5 tcpdump -i ens3 'ether proto 0x88b5' -c 5 -n 2>/dev/null > /tmp/l2test-raw88b5.txt &"
sleep 1

# Send raw frame from VSI-1 using python3
DST_MAC_HEX=$(echo "$VSI2_MAC" | tr -d ':')
SRC_MAC_HEX=$(echo "$VSI1_MAC" | tr -d ':')
run_on_subnet_a "$VSI1" "python3 -c \"
import socket
s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(0x88B5))
s.bind(('ens3', 0))
dst = bytes.fromhex('${DST_MAC_HEX}')
src = bytes.fromhex('${SRC_MAC_HEX}')
ethertype = b'\x88\xb5'
payload = b'L2TEST_RAW_FRAME_88B5'
frame = dst + src + ethertype + payload
for _ in range(5):
    s.send(frame)
s.close()
\" 2>/dev/null || true"
sleep 5

# Count only actual packet lines (exclude tcpdump header/summary lines)
RAW_COUNT=$(run_on_subnet_a "$VSI2" "grep -cE '^[0-9]{2}:' /tmp/l2test-raw88b5.txt 2>/dev/null || echo 0" | tr -d '[:space:]')
if [[ "$RAW_COUNT" -eq 0 ]]; then
  log_pass "Test 5a: Custom ethertype 0x88B5 frames not delivered (fabric is IP-only)"
else
  log_fail "Test 5a: VSI-2 received $RAW_COUNT raw frames with ethertype 0x88B5 (expected 0)"
  FAILURES=$((FAILURES + 1))
fi

# --- Test 5b: Wake-on-LAN ethertype 0x0842 ---
log_info "Test 5b: Send raw frame with ethertype 0x0842 (Wake-on-LAN)"

run_on_subnet_a "$VSI2" "timeout 5 tcpdump -i ens3 'ether proto 0x0842' -c 5 -n 2>/dev/null > /tmp/l2test-raw0842.txt &"
sleep 1

run_on_subnet_a "$VSI1" "python3 -c \"
import socket
s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(0x0842))
s.bind(('ens3', 0))
dst = bytes.fromhex('${DST_MAC_HEX}')
src = bytes.fromhex('${SRC_MAC_HEX}')
ethertype = b'\x08\x42'
payload = b'L2TEST_RAW_FRAME_WOL'
frame = dst + src + ethertype + payload
for _ in range(5):
    s.send(frame)
s.close()
\" 2>/dev/null || true"
sleep 5

# Count only actual packet lines
WOL_COUNT=$(run_on_subnet_a "$VSI2" "grep -cE '^[0-9]{2}:' /tmp/l2test-raw0842.txt 2>/dev/null || echo 0" | tr -d '[:space:]')
if [[ "$WOL_COUNT" -eq 0 ]]; then
  log_pass "Test 5b: WoL ethertype 0x0842 frames not delivered (fabric is IP-only)"
else
  log_fail "Test 5b: VSI-2 received $WOL_COUNT raw frames with ethertype 0x0842 (expected 0)"
  FAILURES=$((FAILURES + 1))
fi

exit "$FAILURES"
