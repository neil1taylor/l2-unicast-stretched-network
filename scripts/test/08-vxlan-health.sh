#!/usr/bin/env bash
# Stage 8: VXLAN and bridge health check (replaces BGP verification)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../../lib/common.sh"
source "${SCRIPT_DIR}/../../lib/ssh.sh"
init

log_info "Stage 8: WireGuard + VXLAN/Bridge Health Check"

FAILURES=0

# Check WireGuard interface status
WG_STATE=$(run_on_vsi "$L2VPN_PRIVATE_IP" "cat /sys/class/net/wg0/operstate 2>/dev/null || echo 'missing'")
if [[ "$WG_STATE" == "unknown" || "$WG_STATE" == "up" ]]; then
  log_pass "wg0 operstate: $WG_STATE (WireGuard interfaces report 'unknown' when up)"
else
  log_fail "wg0 operstate: $WG_STATE (expected 'unknown' or 'up')"
  FAILURES=$((FAILURES + 1))
fi

# Check WireGuard has recent handshake (within last 5 minutes)
WG_HANDSHAKE=$(run_on_vsi "$L2VPN_PRIVATE_IP" "wg show wg0 latest-handshakes 2>/dev/null | awk '{print \$2}'" || echo "0")
NOW=$(run_on_vsi "$L2VPN_PRIVATE_IP" "date +%s")
if [[ "$WG_HANDSHAKE" -gt 0 ]]; then
  HANDSHAKE_AGE=$(( NOW - WG_HANDSHAKE ))
  if [[ "$HANDSHAKE_AGE" -lt 300 ]]; then
    log_pass "WireGuard last handshake: ${HANDSHAKE_AGE}s ago"
  else
    log_warn "WireGuard last handshake: ${HANDSHAKE_AGE}s ago (>5 min, may be stale)"
  fi
else
  log_warn "No WireGuard handshake recorded yet"
fi

# Show WireGuard status
WG_STATUS=$(run_on_vsi "$L2VPN_PRIVATE_IP" "wg show wg0 2>/dev/null")
log_info "WireGuard status:"
echo "$WG_STATUS"

# Check VXLAN counters on VPC side
VXLAN_STATS=$(run_on_vsi "$L2VPN_PRIVATE_IP" "ip -s link show vxlan0 2>/dev/null")
log_info "VXLAN stats (VPC side):"
echo "$VXLAN_STATS"

# Check for TX/RX bytes > 0 (indicates traffic is flowing)
RX_BYTES=$(run_on_vsi "$L2VPN_PRIVATE_IP" "cat /sys/class/net/vxlan0/statistics/rx_bytes 2>/dev/null || echo 0")
TX_BYTES=$(run_on_vsi "$L2VPN_PRIVATE_IP" "cat /sys/class/net/vxlan0/statistics/tx_bytes 2>/dev/null || echo 0")

if [[ "$RX_BYTES" -gt 0 && "$TX_BYTES" -gt 0 ]]; then
  log_pass "VXLAN traffic flowing: RX=${RX_BYTES} bytes, TX=${TX_BYTES} bytes"
else
  log_warn "VXLAN traffic counters low: RX=${RX_BYTES}, TX=${TX_BYTES} (may need more traffic)"
fi

# Check bridge FDB entry count
FDB_TOTAL=$(run_on_vsi "$L2VPN_PRIVATE_IP" "bridge fdb show | wc -l")
FDB_DYNAMIC=$(run_on_vsi "$L2VPN_PRIVATE_IP" "bridge fdb show | grep -v permanent | grep -v '00:00:00:00:00:00' | wc -l")
log_info "Bridge FDB: $FDB_TOTAL total entries, $FDB_DYNAMIC dynamic"

if [[ "$FDB_DYNAMIC" -gt 0 ]]; then
  log_pass "Bridge has learned $FDB_DYNAMIC dynamic MAC entries"
else
  log_fail "No dynamic FDB entries — bridge may not be learning"
  FAILURES=$((FAILURES + 1))
fi

# Check neigh_suppress stats
NEIGH_SUPPRESS=$(run_on_vsi "$L2VPN_PRIVATE_IP" "bridge link show dev vxlan0 2>/dev/null")
log_info "Bridge link (vxlan0): $NEIGH_SUPPRESS"

# Check bridge is healthy (all ports forwarding)
BR_PORTS=$(run_on_vsi "$L2VPN_PRIVATE_IP" "bridge link show 2>/dev/null")
log_info "Bridge ports:"
echo "$BR_PORTS"

PORT_COUNT=$(run_on_vsi "$L2VPN_PRIVATE_IP" "bridge link show | wc -l")
if [[ "$PORT_COUNT" -ge 2 ]]; then
  log_pass "Bridge has $PORT_COUNT ports attached"
else
  log_fail "Bridge has only $PORT_COUNT port(s), expected at least 2 (eth + vxlan0)"
  FAILURES=$((FAILURES + 1))
fi

if [[ "$FAILURES" -eq 0 ]]; then
  log_pass "Stage 8 PASSED: WireGuard, VXLAN, and bridge healthy"
else
  log_fail "Stage 8 FAILED: $FAILURES check(s) failed"
  exit 1
fi
