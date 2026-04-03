#!/usr/bin/env bash
# L2 Behavior Test 02: Broadcast Suppression
# Tests whether VPC delivers broadcast traffic between VSIs

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../../lib/common.sh"
source "${SCRIPT_DIR}/../../lib/ssh.sh"
init

FAILURES=0
VSI1="$L2TEST_VSI_1_IP"
VSI2="$L2TEST_VSI_2_IP"

log_info "=== L2-02: Broadcast Suppression ==="

# --- Test 2a: UDP broadcast (255.255.255.255) ---
log_info "Test 2a: UDP broadcast to 255.255.255.255"

# Start listener on VSI-2 using python3
run_on_subnet_a "$VSI2" "timeout 5 python3 -c \"import socket; s=socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(('', 12345)); s.settimeout(4)
try:
    data,addr = s.recvfrom(1024); print(f'RECEIVED:{len(data)}')
except socket.timeout:
    print('TIMEOUT')
\" > /tmp/l2test-bcast.txt 2>/dev/null &"
sleep 1

# Send broadcast from VSI-1 using python3
run_on_subnet_a "$VSI1" "python3 -c \"import socket; s=socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1); s.sendto(b'L2TEST_BROADCAST', ('255.255.255.255', 12345))\" 2>/dev/null || true"
sleep 5

BCAST_RESULT=$(run_on_subnet_a "$VSI2" "cat /tmp/l2test-bcast.txt 2>/dev/null || echo EMPTY")
RECEIVED=0
if [[ "$BCAST_RESULT" == *"RECEIVED"* ]]; then
  RECEIVED=$(echo "$BCAST_RESULT" | grep -oE 'RECEIVED:[0-9]+' | grep -oE '[0-9]+')
fi
if [[ "$RECEIVED" -eq 0 ]]; then
  log_pass "Test 2a: UDP broadcast not received by VSI-2 (no broadcast domain)"
else
  log_fail "Test 2a: VSI-2 received $RECEIVED bytes from broadcast (expected 0)"
  FAILURES=$((FAILURES + 1))
fi

# --- Test 2b: Directed broadcast (subnet broadcast address) ---
log_info "Test 2b: UDP directed broadcast to 192.168.10.255"

run_on_subnet_a "$VSI2" "timeout 5 python3 -c \"import socket; s=socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(('', 12346)); s.settimeout(4)
try:
    data,addr = s.recvfrom(1024); print(f'RECEIVED:{len(data)}')
except socket.timeout:
    print('TIMEOUT')
\" > /tmp/l2test-dbcast.txt 2>/dev/null &"
sleep 1

run_on_subnet_a "$VSI1" "python3 -c \"import socket; s=socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1); s.sendto(b'L2TEST_DIRECTED', ('192.168.10.255', 12346))\" 2>/dev/null || true"
sleep 5

DBCAST_RESULT=$(run_on_subnet_a "$VSI2" "cat /tmp/l2test-dbcast.txt 2>/dev/null || echo EMPTY")
RECEIVED=0
if [[ "$DBCAST_RESULT" == *"RECEIVED"* ]]; then
  RECEIVED=$(echo "$DBCAST_RESULT" | grep -oE 'RECEIVED:[0-9]+' | grep -oE '[0-9]+')
fi
if [[ "$RECEIVED" -eq 0 ]]; then
  log_pass "Test 2b: Directed broadcast not received by VSI-2 (no broadcast domain)"
else
  log_fail "Test 2b: VSI-2 received $RECEIVED bytes from directed broadcast (expected 0)"
  FAILURES=$((FAILURES + 1))
fi

# --- Test 2c: Ping broadcast ---
log_info "Test 2c: Ping broadcast (ping -b 192.168.10.255)"

# Start tcpdump on VSI-2 for ICMP
run_on_subnet_a "$VSI2" "timeout 5 tcpdump -i ens3 icmp -c 5 -n 2>/dev/null > /tmp/l2test-pingbcast.txt &"
sleep 1

run_on_subnet_a "$VSI1" "ping -b -c 3 -W 2 192.168.10.255 > /dev/null 2>&1 || true"
sleep 5

ICMP_COUNT=$(run_on_subnet_a "$VSI2" "grep -c '$VSI1' /tmp/l2test-pingbcast.txt 2>/dev/null || echo 0" | tr -d '[:space:]')
if [[ "$ICMP_COUNT" -eq 0 ]]; then
  log_pass "Test 2c: Broadcast ping not received by VSI-2"
else
  log_fail "Test 2c: VSI-2 saw $ICMP_COUNT ICMP broadcast packets (expected 0)"
  FAILURES=$((FAILURES + 1))
fi

exit "$FAILURES"
