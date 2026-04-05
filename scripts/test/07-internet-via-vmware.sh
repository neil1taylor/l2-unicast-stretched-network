#!/usr/bin/env bash
# Stage 7: Verify internet egress flows through VMware T1/T0
# Confirms: ICMP works, TCP works, external IP = T0 SNAT address (158.177.127.5)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../../lib/common.sh"
source "${SCRIPT_DIR}/../../lib/ssh.sh"
init

log_info "Stage 7: Internet via VMware T1/T0"

require_subnet_a_ssh "$TEST_VSI_1_IP" "test-vsi-1"

FAILURES=0
EXPECTED_PUBLIC_IP="158.177.127.5"

# ICMP to external host
log_info "Ping 1.1.1.1 from test-vsi-1"
PING_RESULT=$(run_on_subnet_a "$TEST_VSI_1_IP" "ping -c 3 -W 5 1.1.1.1 2>&1" || true)
PING_LOSS=$(echo "$PING_RESULT" | grep -oE '[0-9]+% packet loss' | grep -oE '^[0-9]+')
PING_TTL=$(echo "$PING_RESULT" | grep -oE 'ttl=[0-9]+' | head -1 | grep -oE '[0-9]+')

if [[ "${PING_LOSS:-100}" -le 33 ]]; then
  log_pass "ICMP to 1.1.1.1: ${PING_LOSS}% loss (TTL=$PING_TTL)"
else
  log_fail "ICMP to 1.1.1.1: ${PING_LOSS:-100}% loss"
  FAILURES=$((FAILURES + 1))
fi

# Verify TTL indicates VMware path (should be ~54, not ~63 which would be VPC PGW)
if [[ -n "$PING_TTL" && "$PING_TTL" -lt 58 ]]; then
  log_pass "TTL=$PING_TTL consistent with T1/T0 path (multiple hops through VMware)"
elif [[ -n "$PING_TTL" ]]; then
  log_warn "TTL=$PING_TTL — may be going through VPC PGW instead of VMware T1/T0"
fi

# TCP to external host
log_info "TCP connect to 1.1.1.1:80 from test-vsi-1"
TCP_RESULT=$(run_on_subnet_a "$TEST_VSI_1_IP" "timeout 10 bash -c 'echo > /dev/tcp/1.1.1.1/80' 2>&1 && echo 'OK' || echo 'FAIL'" || echo "FAIL")
if [[ "$TCP_RESULT" == *"OK"* ]]; then
  log_pass "TCP to 1.1.1.1:80 connected"
else
  log_fail "TCP to 1.1.1.1:80 failed — policy routing may be broken"
  FAILURES=$((FAILURES + 1))
fi

# Verify external IP matches T0 SNAT
log_info "Checking external IP (expecting T0 SNAT: $EXPECTED_PUBLIC_IP)"
EXTERNAL_IP=$(run_on_subnet_a "$TEST_VSI_1_IP" "curl -sf --max-time 15 http://checkip.amazonaws.com 2>/dev/null" || true)

if [[ -z "$EXTERNAL_IP" ]]; then
  # Try alternative
  EXTERNAL_IP=$(run_on_subnet_a "$TEST_VSI_1_IP" "curl -sf --max-time 15 http://ifconfig.me 2>/dev/null" || true)
fi

if [[ "$EXTERNAL_IP" == "$EXPECTED_PUBLIC_IP" ]]; then
  log_pass "External IP: $EXTERNAL_IP (matches T0 SNAT — traffic flows through VMware)"
elif [[ -n "$EXTERNAL_IP" ]]; then
  log_fail "External IP: $EXTERNAL_IP (expected $EXPECTED_PUBLIC_IP — traffic may bypass VMware)"
  FAILURES=$((FAILURES + 1))
else
  log_fail "Could not determine external IP (HTTP timed out)"
  FAILURES=$((FAILURES + 1))
fi

if [[ "$FAILURES" -eq 0 ]]; then
  log_pass "Stage 7 PASSED: Internet egress via VMware T1/T0 verified"
else
  log_fail "Stage 7 FAILED: $FAILURES check(s) failed"
  exit 1
fi
