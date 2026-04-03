#!/usr/bin/env bash
# L2 Behavior Test 03: Multicast Suppression
# Tests whether VPC delivers multicast traffic between VSIs

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../../lib/common.sh"
source "${SCRIPT_DIR}/../../lib/ssh.sh"
init

FAILURES=0
VSI1="$L2TEST_VSI_1_IP"
VSI2="$L2TEST_VSI_2_IP"

log_info "=== L2-03: Multicast Suppression ==="

# --- Test 3a: All-hosts multicast ping (224.0.0.1) ---
log_info "Test 3a: All-hosts multicast ping (224.0.0.1)"

# Start tcpdump on VSI-2 for multicast ICMP
run_on_subnet_a "$VSI2" "timeout 5 tcpdump -i ens3 'dst 224.0.0.1' -c 5 -n 2>/dev/null > /tmp/l2test-mcast.txt &"
sleep 1

run_on_subnet_a "$VSI1" "ping -c 3 -W 2 224.0.0.1 > /dev/null 2>&1 || true"
sleep 5

MCAST_COUNT=$(run_on_subnet_a "$VSI2" "grep -c '$VSI1' /tmp/l2test-mcast.txt 2>/dev/null || echo 0" | tr -d '[:space:]')
if [[ "$MCAST_COUNT" -eq 0 ]]; then
  log_pass "Test 3a: All-hosts multicast not received by VSI-2"
else
  log_fail "Test 3a: VSI-2 saw $MCAST_COUNT multicast packets (expected 0)"
  FAILURES=$((FAILURES + 1))
fi

# --- Test 3b: Multicast group join + send (239.1.1.1) ---
log_info "Test 3b: Multicast group 239.1.1.1 — join on VSI-2, send from VSI-1"

# Start multicast listener on VSI-2 using python3
run_on_subnet_a "$VSI2" "timeout 5 python3 -c '
import socket, struct
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM, socket.IPPROTO_UDP)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind((\"\", 5000))
mreq = struct.pack(\"4s4s\", socket.inet_aton(\"239.1.1.1\"), socket.inet_aton(\"0.0.0.0\"))
s.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP, mreq)
s.settimeout(4)
try:
    data, addr = s.recvfrom(1024)
    print(f\"RECEIVED:{len(data)}\")
except socket.timeout:
    print(\"TIMEOUT\")
' > /tmp/l2test-mcast-group.txt 2>/dev/null &"
sleep 1

# Send multicast from VSI-1
run_on_subnet_a "$VSI1" "python3 -c \"import socket; s=socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.sendto(b'MCAST_TEST', ('239.1.1.1', 5000))\" 2>/dev/null || true"
sleep 5

MCAST_RESULT=$(run_on_subnet_a "$VSI2" "cat /tmp/l2test-mcast-group.txt 2>/dev/null || echo EMPTY")
if [[ "$MCAST_RESULT" == *"TIMEOUT"* || "$MCAST_RESULT" == *"EMPTY"* || -z "$MCAST_RESULT" ]]; then
  log_pass "Test 3b: Multicast group message not received by VSI-2 (no multicast delivery)"
else
  log_fail "Test 3b: VSI-2 received multicast: $MCAST_RESULT (expected nothing)"
  FAILURES=$((FAILURES + 1))
fi

exit "$FAILURES"
