#!/usr/bin/env bash
# Stage 1: Verify WireGuard tunnel connectivity

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../lib/common.sh"
source "${SCRIPT_DIR}/../lib/ssh.sh"
init

log_info "Stage 1: Tunnel Connectivity"

# Verify tunnel interface exists
TUNNEL_EXISTS=$(run_on_vsi "$L2VPN_PRIVATE_IP" "sudo wg show wg0 2>/dev/null | wc -l")
if [[ "$TUNNEL_EXISTS" -eq 0 ]]; then
  log_fail "WireGuard tunnel wg0 does not exist on L2 VPN VSI"
  exit 1
fi
log_pass "WireGuard tunnel wg0 exists"

# Verify tunnel IP is assigned
TUNNEL_IP=$(run_on_vsi "$L2VPN_PRIVATE_IP" "ip addr show wg0 | grep -oE 'inet [0-9.]+' | awk '{print \$2}'")
if [[ "$TUNNEL_IP" != "$TUNNEL_LOCAL_IP" ]]; then
  log_fail "Tunnel IP is $TUNNEL_IP, expected $TUNNEL_LOCAL_IP"
  exit 1
fi
log_pass "Tunnel IP: $TUNNEL_IP"

# Ping remote tunnel endpoint
PING_RESULT=$(run_on_vsi "$L2VPN_PRIVATE_IP" "ping -c 4 -W 5 $TUNNEL_REMOTE_IP 2>&1" || true)
LOSS=$(echo "$PING_RESULT" | grep -oE '[0-9]+% packet loss' | grep -oE '^[0-9]+')

if [[ "$LOSS" == "0" ]]; then
  log_pass "Tunnel ping to $TUNNEL_REMOTE_IP: 0% packet loss"
else
  log_fail "Tunnel ping to $TUNNEL_REMOTE_IP: ${LOSS}% packet loss"
  echo "$PING_RESULT"
  exit 1
fi

log_pass "Stage 1 PASSED: Tunnel is up and reachable"
