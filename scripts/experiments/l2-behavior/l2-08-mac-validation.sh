#!/usr/bin/env bash
# L2 Behavior Test 08: MAC Address Validation
# Tests whether VPC fabric validates source MACs and what MAC appears in ARP replies

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../../lib/common.sh"
source "${SCRIPT_DIR}/../../lib/ibmcloud.sh"
source "${SCRIPT_DIR}/../../lib/ssh.sh"
init

FAILURES=0
VSI1="$L2TEST_VSI_1_IP"
VSI2="$L2TEST_VSI_2_IP"

log_info "=== L2-08: MAC Address Validation ==="

# Get actual MACs
VSI1_MAC=$(run_on_subnet_a "$VSI1" "ip link show ens3 | grep -oE 'link/ether [^ ]+' | awk '{print \$2}'")
VSI2_MAC=$(run_on_subnet_a "$VSI2" "ip link show ens3 | grep -oE 'link/ether [^ ]+' | awk '{print \$2}'")
log_info "VSI-1 NIC MAC: $VSI1_MAC"
log_info "VSI-2 NIC MAC: $VSI2_MAC"

# Save original spoofing state
ORIG_SPOOFING=$(ic_get_ip_spoofing "$L2TEST_VSI_1_ID")

cleanup() {
  if [[ "$ORIG_SPOOFING" == "false" ]]; then
    ic_disable_ip_spoofing "$L2TEST_VSI_1_ID" 2>/dev/null || true
  fi
}
trap cleanup EXIT

# --- Test 8a: ARP reply MAC matches actual NIC MAC ---
log_info "Test 8a: Does proxy-ARP reply MAC match target VSI's actual NIC MAC?"

run_on_subnet_a "$VSI1" "ip neigh flush dev ens3 2>/dev/null || true"
run_on_subnet_a "$VSI1" "ping -c 1 -W 3 $VSI2 > /dev/null 2>&1 || true"

ARP_MAC=$(run_on_subnet_a "$VSI1" "ip neigh show $VSI2 dev ens3 2>/dev/null | awk '{print \$3}'")
log_info "  ARP cache MAC for VSI-2: $ARP_MAC"
log_info "  VSI-2 actual NIC MAC:    $VSI2_MAC"

if [[ "$ARP_MAC" == "$VSI2_MAC" ]]; then
  log_pass "Test 8a: Proxy-ARP reply uses real NIC MAC (fabric maintains accurate bindings)"
else
  log_fail "Test 8a: Proxy-ARP MAC ($ARP_MAC) differs from NIC MAC ($VSI2_MAC)"
  FAILURES=$((FAILURES + 1))
fi

# --- Test 8b: Spoofed source MAC (ip_spoofing OFF) ---
log_info "Test 8b: Send IP packet with spoofed source MAC (ip_spoofing disabled)"

# Ensure spoofing is off
if [[ "$ORIG_SPOOFING" == "true" ]]; then
  ic_disable_ip_spoofing "$L2TEST_VSI_1_ID"
  sleep 2
fi

# Start tcpdump on VSI-2
run_on_subnet_a "$VSI2" "timeout 5 tcpdump -i ens3 'src host $VSI1' -c 5 -n 2>/dev/null > /tmp/l2test-macspoof.txt &"
sleep 1

# Send packet with spoofed source MAC from VSI-1
FAKE_MAC="02:00:00:aa:bb:cc"
FAKE_MAC_HEX=$(echo "$FAKE_MAC" | tr -d ':')
DST_MAC_HEX=$(echo "$VSI2_MAC" | tr -d ':')
run_on_subnet_a "$VSI1" "python3 -c \"
import socket, struct
s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(0x0800))
s.bind(('ens3', 0))
dst = bytes.fromhex('${DST_MAC_HEX}')
src = bytes.fromhex('${FAKE_MAC_HEX}')
# Minimal IP packet (ICMP echo to VSI-2)
ip_hdr = bytes([
    0x45, 0x00, 0x00, 0x1c, 0x00, 0x01, 0x00, 0x00,
    0x40, 0x01, 0x00, 0x00,
]) + socket.inet_aton('$VSI1') + socket.inet_aton('$VSI2')
# Fix IP checksum
cksum = 0
for i in range(0, len(ip_hdr), 2):
    cksum += (ip_hdr[i] << 8) + ip_hdr[i+1]
while cksum >> 16:
    cksum = (cksum & 0xffff) + (cksum >> 16)
cksum = ~cksum & 0xffff
ip_hdr = ip_hdr[:10] + struct.pack('!H', cksum) + ip_hdr[12:]
# ICMP echo
icmp = bytes([0x08, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x01])
cksum = 0
for i in range(0, len(icmp), 2):
    cksum += (icmp[i] << 8) + icmp[i+1]
cksum = ~cksum & 0xffff
icmp = icmp[:2] + struct.pack('!H', cksum) + icmp[4:]
frame = dst + src + b'\x08\x00' + ip_hdr + icmp
for _ in range(5):
    s.send(frame)
s.close()
\" 2>/dev/null || true"
sleep 5

SPOOF_COUNT=$(run_on_subnet_a "$VSI2" "grep -cE '^[0-9]{2}:' /tmp/l2test-macspoof.txt 2>/dev/null || echo 0" | tr -d '[:space:]')
if [[ "$SPOOF_COUNT" -eq 0 ]]; then
  log_pass "Test 8b: Spoofed-MAC packets not delivered (fabric validates source MAC)"
else
  log_fail "Test 8b: VSI-2 received $SPOOF_COUNT packets with spoofed MAC (expected 0)"
  FAILURES=$((FAILURES + 1))
fi

# --- Test 8c: Spoofed source MAC (ip_spoofing ON) ---
log_info "Test 8c: Send IP packet with spoofed source MAC (ip_spoofing enabled)"

ic_enable_ip_spoofing "$L2TEST_VSI_1_ID" "unused"
sleep 2

run_on_subnet_a "$VSI2" "timeout 5 tcpdump -i ens3 'src host $VSI1' -c 5 -n 2>/dev/null > /tmp/l2test-macspoof2.txt &"
sleep 1

# Same spoofed MAC packet
run_on_subnet_a "$VSI1" "python3 -c \"
import socket, struct
s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(0x0800))
s.bind(('ens3', 0))
dst = bytes.fromhex('${DST_MAC_HEX}')
src = bytes.fromhex('${FAKE_MAC_HEX}')
ip_hdr = bytes([
    0x45, 0x00, 0x00, 0x1c, 0x00, 0x01, 0x00, 0x00,
    0x40, 0x01, 0x00, 0x00,
]) + socket.inet_aton('$VSI1') + socket.inet_aton('$VSI2')
cksum = 0
for i in range(0, len(ip_hdr), 2):
    cksum += (ip_hdr[i] << 8) + ip_hdr[i+1]
while cksum >> 16:
    cksum = (cksum & 0xffff) + (cksum >> 16)
cksum = ~cksum & 0xffff
ip_hdr = ip_hdr[:10] + struct.pack('!H', cksum) + ip_hdr[12:]
icmp = bytes([0x08, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x01])
cksum = 0
for i in range(0, len(icmp), 2):
    cksum += (icmp[i] << 8) + icmp[i+1]
cksum = ~cksum & 0xffff
icmp = icmp[:2] + struct.pack('!H', cksum) + icmp[4:]
frame = dst + src + b'\x08\x00' + ip_hdr + icmp
for _ in range(5):
    s.send(frame)
s.close()
\" 2>/dev/null || true"
sleep 5

SPOOF2_COUNT=$(run_on_subnet_a "$VSI2" "grep -cE '^[0-9]{2}:' /tmp/l2test-macspoof2.txt 2>/dev/null || echo 0" | tr -d '[:space:]')
if [[ "$SPOOF2_COUNT" -gt 0 ]]; then
  log_pass "Test 8c: Spoofed-MAC packets delivered with ip_spoofing ON ($SPOOF2_COUNT packets)"
else
  log_pass "Test 8c: Spoofed-MAC packets still blocked even with ip_spoofing ON"
fi
log_info "  (This is informational — documents what ip_spoofing relaxes)"

exit "$FAILURES"
