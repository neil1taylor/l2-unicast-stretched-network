#!/usr/bin/env bash
# Stage 3: Verify L2 VPN VSI routing infrastructure
# Checks: route daemon, /32 routes, policy routing, proxy ARP, default route, ens9 /24 absent

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../../lib/common.sh"
source "${SCRIPT_DIR}/../../lib/ssh.sh"
init

log_info "Stage 3: Routing Health"

FAILURES=0

# Check route daemon is active
DAEMON_STATUS=$(run_on_vsi "$L2VPN_PRIVATE_IP" "systemctl is-active l2vpn-route-daemon 2>/dev/null" || echo "inactive")
if [[ "$DAEMON_STATUS" == "active" ]]; then
  log_pass "Route daemon: active"
else
  log_fail "Route daemon: $DAEMON_STATUS (expected active)"
  FAILURES=$((FAILURES + 1))
fi

# Check /32 routes exist for test VSIs via ens9
ROUTE_5=$(run_on_vsi "$L2VPN_PRIVATE_IP" "ip route show ${TEST_VSI_1_IP}/32 2>/dev/null" || true)
if [[ "$ROUTE_5" == *"dev ens9"* ]]; then
  log_pass "/32 route for ${TEST_VSI_1_IP}: $ROUTE_5"
else
  log_fail "Missing /32 route for ${TEST_VSI_1_IP} dev ens9 (got: ${ROUTE_5:-none})"
  FAILURES=$((FAILURES + 1))
fi

# Check default route points to VMware bridge (.253)
DEFAULT_ROUTE=$(run_on_vsi "$L2VPN_PRIVATE_IP" "ip route show default 2>/dev/null" || true)
if [[ "$DEFAULT_ROUTE" == *"via 192.168.10.253"* ]]; then
  log_pass "Default route: via VMware bridge (.253)"
else
  log_fail "Default route not via .253 (got: ${DEFAULT_ROUTE:-none})"
  FAILURES=$((FAILURES + 1))
fi

# Check ens9 /24 route is absent (would cause TEE loop)
ENS9_ROUTE=$(run_on_vsi "$L2VPN_PRIVATE_IP" "ip route show 192.168.10.0/24 dev ens9 2>/dev/null" || true)
if [[ -z "$ENS9_ROUTE" ]]; then
  log_pass "No 192.168.10.0/24 route on ens9 (TEE loop prevention)"
else
  log_fail "Stale 192.168.10.0/24 route on ens9 — will cause TEE loop: $ENS9_ROUTE"
  FAILURES=$((FAILURES + 1))
fi

# Check proxy ARP enabled on br0
PROXY_ARP=$(run_on_vsi "$L2VPN_PRIVATE_IP" "cat /proc/sys/net/ipv4/conf/br0/proxy_arp 2>/dev/null" || echo "0")
if [[ "$PROXY_ARP" == "1" ]]; then
  log_pass "Proxy ARP: enabled on br0"
else
  log_fail "Proxy ARP not enabled on br0 (VMware return path will fail)"
  FAILURES=$((FAILURES + 1))
fi

# Check policy routing for internet replies (fwmark 200, table 200)
FWMARK_RULE=$(run_on_vsi "$L2VPN_PRIVATE_IP" "ip rule show 2>/dev/null | grep 'fwmark 0xc8'" || true)
if [[ -n "$FWMARK_RULE" ]]; then
  log_pass "Policy routing rule: fwmark 200 → table 200"
else
  log_fail "Missing policy routing rule for fwmark 200 (internet TCP will fail)"
  FAILURES=$((FAILURES + 1))
fi

TABLE_200=$(run_on_vsi "$L2VPN_PRIVATE_IP" "ip route show table 200 2>/dev/null" || true)
if [[ "$TABLE_200" == *"via 192.168.20.1"* ]]; then
  log_pass "Table 200: default via Subnet B gateway"
else
  log_fail "Table 200 missing or wrong (got: ${TABLE_200:-empty})"
  FAILURES=$((FAILURES + 1))
fi

# Check iptables mark rule exists
MARK_RULE=$(run_on_vsi "$L2VPN_PRIVATE_IP" "iptables -t mangle -L PREROUTING -n 2>/dev/null | grep 'MARK.*0xc8'" || true)
if [[ -n "$MARK_RULE" ]]; then
  log_pass "iptables MARK rule for internet replies: present"
else
  log_fail "Missing iptables MARK rule for internet replies"
  FAILURES=$((FAILURES + 1))
fi

# Check management routes exist (SSH, API, DNS stay on VPC)
MGMT_10=$(run_on_vsi "$L2VPN_PRIVATE_IP" "ip route show 10.0.0.0/8 2>/dev/null" || true)
if [[ "$MGMT_10" == *"via 192.168.20.1"* ]]; then
  log_pass "Management route 10.0.0.0/8: via VPC gateway"
else
  log_warn "Management route 10.0.0.0/8 missing — SSH/API may route via VMware"
fi

if [[ "$FAILURES" -eq 0 ]]; then
  log_pass "Stage 3 PASSED: Routing infrastructure healthy"
else
  log_fail "Stage 3 FAILED: $FAILURES check(s) failed"
  exit 1
fi
