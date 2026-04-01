#!/usr/bin/env bash
# Stage 2: Verify proxy ARP configuration

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../lib/common.sh"
source "${SCRIPT_DIR}/../lib/ssh.sh"
init

log_info "Stage 2: Proxy ARP Configuration"

FAILURES=0

# Check proxy_arp sysctl
PROXY_ARP_ALL=$(run_on_vsi "$L2VPN_PRIVATE_IP" "sysctl -n net.ipv4.conf.all.proxy_arp")
if [[ "$PROXY_ARP_ALL" == "1" ]]; then
  log_pass "proxy_arp (all) = 1"
else
  log_fail "proxy_arp (all) = $PROXY_ARP_ALL (expected 1)"
  FAILURES=$((FAILURES + 1))
fi

# Check IP forwarding
IP_FORWARD=$(run_on_vsi "$L2VPN_PRIVATE_IP" "sysctl -n net.ipv4.ip_forward")
if [[ "$IP_FORWARD" == "1" ]]; then
  log_pass "ip_forward = 1"
else
  log_fail "ip_forward = $IP_FORWARD (expected 1)"
  FAILURES=$((FAILURES + 1))
fi

# Check static ARP entries
for VM_IP in "$VMWARE_VM_A_IP" "$VMWARE_VM_B_IP"; do
  ARP_ENTRY=$(run_on_vsi "$L2VPN_PRIVATE_IP" "ip neigh show $VM_IP dev wg0 2>/dev/null" || true)
  if [[ -n "$ARP_ENTRY" ]]; then
    log_pass "ARP entry for $VM_IP on wg0: $ARP_ENTRY"
  else
    log_fail "No ARP entry for $VM_IP on wg0"
    FAILURES=$((FAILURES + 1))
  fi
done

# Check /32 routes
for VM_IP in "$VMWARE_VM_A_IP" "$VMWARE_VM_B_IP"; do
  ROUTE=$(run_on_vsi "$L2VPN_PRIVATE_IP" "ip route show ${VM_IP}/32 dev wg0 2>/dev/null" || true)
  if [[ -n "$ROUTE" ]]; then
    log_pass "Route ${VM_IP}/32 via wg0"
  else
    log_fail "No route for ${VM_IP}/32 via wg0"
    FAILURES=$((FAILURES + 1))
  fi
done

if [[ "$FAILURES" -eq 0 ]]; then
  log_pass "Stage 2 PASSED: Proxy ARP and routes configured correctly"
else
  log_fail "Stage 2 FAILED: $FAILURES check(s) failed"
  exit 1
fi
