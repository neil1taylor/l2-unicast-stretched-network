#!/usr/bin/env bash
# L2 Behavior Test 01: ARP Proxy Behavior
# Tests whether the VPC fabric intercepts ARP requests and responds on behalf of targets

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../../lib/common.sh"
source "${SCRIPT_DIR}/../../lib/ssh.sh"
init

FAILURES=0
VSI1="$L2TEST_VSI_1_IP"
VSI2="$L2TEST_VSI_2_IP"

log_info "=== L2-01: ARP Proxy Behavior ==="

# Get VSI-2's actual MAC for comparison
VSI2_REAL_MAC=$(run_on_subnet_a "$VSI2" "ip link show ens3 | grep -oE 'link/ether [^ ]+' | awk '{print \$2}'")
log_info "VSI-2 actual NIC MAC: $VSI2_REAL_MAC"

# --- Test 1a: ARP request interception ---
log_info "Test 1a: Does VSI-2 see ARP requests from VSI-1?"

# Flush ARP on VSI-1
run_on_subnet_a "$VSI1" "ip neigh flush dev ens3 2>/dev/null || true"

# Start tcpdump on VSI-2 listening for ARP (5 second timeout)
run_on_subnet_a "$VSI2" "timeout 5 tcpdump -i ens3 arp -c 10 -n 2>/dev/null > /tmp/l2test-arp-capture.txt &"
sleep 1

# Trigger ARP from VSI-1 by pinging VSI-2
run_on_subnet_a "$VSI1" "ping -c 2 -W 2 $VSI2 > /dev/null 2>&1 || true"
sleep 5

# Check what VSI-2 captured
ARP_COUNT=$(run_on_subnet_a "$VSI2" "grep -cE '^[0-9]{2}:' /tmp/l2test-arp-capture.txt 2>/dev/null || echo 0" | tr -d '[:space:]')
ARP_FROM_VSI1=$(run_on_subnet_a "$VSI2" "grep -c '$VSI1' /tmp/l2test-arp-capture.txt 2>/dev/null || echo 0" | tr -d '[:space:]')

if [[ "$ARP_FROM_VSI1" -eq 0 ]]; then
  log_pass "Test 1a: No ARP request from VSI-1 arrived at VSI-2 (fabric intercepted)"
else
  log_fail "Test 1a: VSI-2 saw $ARP_FROM_VSI1 ARP packets from VSI-1 (expected 0 — fabric should intercept)"
  FAILURES=$((FAILURES + 1))
fi
log_info "  Total ARP packets on VSI-2: $ARP_COUNT"

# --- Test 1b: ARP reply MAC accuracy ---
log_info "Test 1b: Does ARP reply MAC match VSI-2's actual NIC MAC?"

# Flush and re-trigger ARP
run_on_subnet_a "$VSI1" "ip neigh flush dev ens3 2>/dev/null || true"
run_on_subnet_a "$VSI1" "ping -c 1 -W 3 $VSI2 > /dev/null 2>&1 || true"

ARP_MAC=$(run_on_subnet_a "$VSI1" "ip neigh show $VSI2 dev ens3 2>/dev/null | awk '{print \$3}'")
log_info "  ARP cache MAC for VSI-2: $ARP_MAC"
log_info "  VSI-2 actual NIC MAC:    $VSI2_REAL_MAC"

if [[ "$ARP_MAC" == "$VSI2_REAL_MAC" ]]; then
  log_pass "Test 1b: ARP reply MAC matches VSI-2's actual NIC MAC"
else
  log_fail "Test 1b: ARP reply MAC ($ARP_MAC) does NOT match VSI-2 NIC MAC ($VSI2_REAL_MAC)"
  FAILURES=$((FAILURES + 1))
fi

# --- Test 1c: ARP response timing ---
log_info "Test 1c: ARP response timing (fabric proxy vs real ARP)"

# Flush ARP and time the response using python3 raw socket ARP
run_on_subnet_a "$VSI1" "ip neigh flush dev ens3 2>/dev/null || true"
ARPING_OUTPUT=$(run_on_subnet_a "$VSI1" "python3 -c \"
import socket, struct, time, subprocess
s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(0x0806))
s.bind(('ens3', 0))
mac = subprocess.check_output(['ip', 'link', 'show', 'ens3']).decode()
mac = [x for x in mac.split() if ':' in x and len(x)==17][0]
mac_bytes = bytes.fromhex(mac.replace(':', ''))
src_ip = socket.inet_aton('$VSI1')
dst_ip = socket.inet_aton('$VSI2')
# ARP request
arp = b'\xff\xff\xff\xff\xff\xff' + mac_bytes + b'\x08\x06'
arp += b'\x00\x01\x08\x00\x06\x04\x00\x01'
arp += mac_bytes + src_ip + b'\x00\x00\x00\x00\x00\x00' + dst_ip
t0 = time.time()
s.send(arp)
s.settimeout(3)
try:
    data = s.recv(1024)
    t1 = time.time()
    print(f'ARP reply in {(t1-t0)*1000:.3f} ms')
except socket.timeout:
    print('ARP timeout')
\" 2>&1" || true)
log_info "  ARP probe output:"
echo "$ARPING_OUTPUT" | while IFS= read -r line; do
  log_info "    $line"
done

# Parse timing from python3 ARP output
TIMES=$(echo "$ARPING_OUTPUT" | grep -oE '[0-9]+\.[0-9]+ ms' || true)
if [[ -n "$TIMES" ]]; then
  log_pass "Test 1c: ARP response timing captured (see above)"
else
  log_info "Test 1c: Could not parse timing from ARP probe output (informational only)"
fi

exit "$FAILURES"
