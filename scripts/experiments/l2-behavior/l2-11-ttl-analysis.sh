#!/usr/bin/env bash
# L2 Behavior Test 11: TTL / Hop Count + Traceroute
# Tests whether intra-subnet traffic is routed (L3) or switched (L2) by examining TTL

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../../lib/common.sh"
source "${SCRIPT_DIR}/../../lib/ssh.sh"
init

FAILURES=0
VSI1="$L2TEST_VSI_1_IP"
VSI2="$L2TEST_VSI_2_IP"

log_info "=== L2-11: TTL / Hop Count Analysis ==="

# --- Test 11a: TTL value check ---
log_info "Test 11a: Check TTL in ping response (L2 switch = no decrement, L3 route = TTL-1)"

PING_OUTPUT=$(run_on_subnet_a "$VSI1" "ping -c 3 -W 3 $VSI2 2>&1" || true)
TTL=$(echo "$PING_OUTPUT" | grep -oE 'ttl=[0-9]+' | head -1 | grep -oE '[0-9]+')

log_info "  Received TTL: $TTL (Linux default: 64)"

if [[ -n "$TTL" ]]; then
  if [[ "$TTL" -lt 64 ]]; then
    HOPS=$((64 - TTL))
    log_pass "Test 11a: TTL=$TTL (decremented by $HOPS) — traffic is ROUTED at L3"
  elif [[ "$TTL" -eq 64 ]]; then
    log_pass "Test 11a: TTL=64 (no decrement) — intra-subnet traffic is SWITCHED, not routed"
  else
    log_info "Test 11a: TTL=$TTL (unexpected — target may use non-default TTL)"
  fi
else
  log_fail "Test 11a: Could not parse TTL from ping output"
  FAILURES=$((FAILURES + 1))
fi

# Show full ping output for reference
echo "$PING_OUTPUT" | head -5 | while IFS= read -r line; do
  log_info "    $line"
done

# --- Test 11b: Traceroute ---
log_info "Test 11b: Traceroute between same-subnet VSIs"

TRACE_OUTPUT=$(run_on_subnet_a "$VSI1" "tracepath -n -m 5 $VSI2 2>&1" || true)
log_info "  Traceroute output:"
echo "$TRACE_OUTPUT" | while IFS= read -r line; do
  log_info "    $line"
done

HOP_COUNT=$(echo "$TRACE_OUTPUT" | grep -cE '^ *[0-9]+' || true)
if [[ "$HOP_COUNT" -gt 1 ]]; then
  log_pass "Test 11b: Traceroute shows $HOP_COUNT hops — confirms intermediate routing"
elif [[ "$HOP_COUNT" -eq 1 ]]; then
  log_info "Test 11b: Traceroute shows 1 hop — may indicate direct delivery or fabric hiding hops"
else
  log_info "Test 11b: Could not determine hop count from traceroute"
fi

# --- Test 11c: TTL=1 test ---
log_info "Test 11c: Ping with TTL=1 (if routed, should get ICMP time exceeded)"

TTL1_OUTPUT=$(run_on_subnet_a "$VSI1" "ping -c 1 -W 3 -t 1 $VSI2 2>&1" || true)
log_info "  ping -t 1 output:"
echo "$TTL1_OUTPUT" | while IFS= read -r line; do
  log_info "    $line"
done

if echo "$TTL1_OUTPUT" | grep -qi "time exceeded\|Time to live exceeded"; then
  log_pass "Test 11c: ICMP Time Exceeded received — confirms L3 routing (TTL decremented to 0)"
elif echo "$TTL1_OUTPUT" | grep -qi "ttl="; then
  log_pass "Test 11c: Ping succeeded with TTL=1 — confirms fabric does NOT decrement TTL for same-subnet"
else
  # Packet may have been silently dropped
  log_info "Test 11c: No response to TTL=1 ping (packet dropped)"
fi

exit "$FAILURES"
