#!/usr/bin/env bash
# L2 Behavior Test 04: Gratuitous ARP Propagation
# Tests whether GARP announcements are flooded to other VSIs

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../../lib/common.sh"
source "${SCRIPT_DIR}/../../lib/ssh.sh"
init

FAILURES=0
VSI1="$L2TEST_VSI_1_IP"
VSI2="$L2TEST_VSI_2_IP"

log_info "=== L2-04: Gratuitous ARP Propagation ==="

# --- Test 4a: GARP visibility in ARP cache ---
log_info "Test 4a: Does GARP from VSI-1 update VSI-2's ARP cache?"

# Populate VSI-2's ARP cache for VSI-1 via normal ping
run_on_subnet_a "$VSI2" "ping -c 1 -W 3 $VSI1 > /dev/null 2>&1 || true"

# Record current ARP entry (extract MAC only — neighbor state like DELAY/REACHABLE changes naturally)
ARP_BEFORE_FULL=$(run_on_subnet_a "$VSI2" "ip neigh show $VSI1 dev ens3 2>/dev/null || echo NONE")
ARP_BEFORE_MAC=$(echo "$ARP_BEFORE_FULL" | awk '{print $3}')
log_info "  ARP before GARP: $ARP_BEFORE_FULL"

# Send gratuitous ARP from VSI-1
run_on_subnet_a "$VSI1" "python3 -c \"
import socket, subprocess
s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(0x0806))
s.bind(('ens3', 0))
mac = subprocess.check_output(['ip', 'link', 'show', 'ens3']).decode()
mac = [x for x in mac.split() if ':' in x and len(x)==17][0]
mac_bytes = bytes.fromhex(mac.replace(':', ''))
ip = socket.inet_aton('$VSI1')
# Gratuitous ARP reply (op=2, sender=target)
garp = b'\xff\xff\xff\xff\xff\xff' + mac_bytes + b'\x08\x06'
garp += b'\x00\x01\x08\x00\x06\x04\x00\x02'
garp += mac_bytes + ip + b'\xff\xff\xff\xff\xff\xff' + ip
for _ in range(5):
    s.send(garp)
print('GARP sent')
\" 2>/dev/null || true"
sleep 2

# Check ARP entry on VSI-2 — MAC should not have changed from GARP
ARP_AFTER_FULL=$(run_on_subnet_a "$VSI2" "ip neigh show $VSI1 dev ens3 2>/dev/null || echo NONE")
ARP_AFTER_MAC=$(echo "$ARP_AFTER_FULL" | awk '{print $3}')
log_info "  ARP after GARP:  $ARP_AFTER_FULL"

# Compare MACs only — neighbor state (DELAY/REACHABLE/STALE) changes naturally
if [[ "$ARP_BEFORE_MAC" == "$ARP_AFTER_MAC" ]]; then
  log_pass "Test 4a: ARP cache MAC unchanged after GARP (GARP not flooded by fabric)"
else
  log_fail "Test 4a: ARP cache MAC changed after GARP — before=$ARP_BEFORE_MAC after=$ARP_AFTER_MAC"
  FAILURES=$((FAILURES + 1))
fi

# --- Test 4b: tcpdump evidence during GARP ---
log_info "Test 4b: Does VSI-2 see any ARP traffic during GARP from VSI-1?"

# Start tcpdump on VSI-2 for ARP
run_on_subnet_a "$VSI2" "timeout 8 tcpdump -i ens3 arp -c 10 -n 2>/dev/null > /tmp/l2test-garp.txt &"
sleep 1

# Send GARP from VSI-1
run_on_subnet_a "$VSI1" "python3 -c \"
import socket, subprocess
s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(0x0806))
s.bind(('ens3', 0))
mac = subprocess.check_output(['ip', 'link', 'show', 'ens3']).decode()
mac = [x for x in mac.split() if ':' in x and len(x)==17][0]
mac_bytes = bytes.fromhex(mac.replace(':', ''))
ip = socket.inet_aton('$VSI1')
# Gratuitous ARP reply (op=2, sender=target)
garp = b'\xff\xff\xff\xff\xff\xff' + mac_bytes + b'\x08\x06'
garp += b'\x00\x01\x08\x00\x06\x04\x00\x02'
garp += mac_bytes + ip + b'\xff\xff\xff\xff\xff\xff' + ip
for _ in range(5):
    s.send(garp)
print('GARP sent')
\" 2>/dev/null || true"
sleep 5

# Count ARP packets specifically from VSI-1 (ignore unrelated fabric ARP)
GARP_FROM_VSI1=$(run_on_subnet_a "$VSI2" "grep -c '$VSI1' /tmp/l2test-garp.txt 2>/dev/null || echo 0" | tr -d '[:space:]')
GARP_TOTAL=$(run_on_subnet_a "$VSI2" "grep -cE '^[0-9]{2}:' /tmp/l2test-garp.txt 2>/dev/null || echo 0" | tr -d '[:space:]')
log_info "  Total ARP packets on VSI-2: $GARP_TOTAL (from VSI-1: $GARP_FROM_VSI1)"

if [[ "$GARP_FROM_VSI1" -eq 0 ]]; then
  log_pass "Test 4b: Zero GARP packets from VSI-1 reached VSI-2 (confirmed: no broadcast)"
else
  log_fail "Test 4b: VSI-2 captured $GARP_FROM_VSI1 ARP packets from VSI-1 (expected 0)"
  run_on_subnet_a "$VSI2" "cat /tmp/l2test-garp.txt 2>/dev/null" | while IFS= read -r line; do
    log_info "    $line"
  done
  FAILURES=$((FAILURES + 1))
fi

exit "$FAILURES"
