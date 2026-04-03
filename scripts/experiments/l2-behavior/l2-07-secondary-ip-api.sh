#!/usr/bin/env bash
# L2 Behavior Test 07: Secondary IPs (API-Reserved)
# Tests whether API-reserved secondary IPs enable proxy-ARP and packet delivery

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../../lib/common.sh"
source "${SCRIPT_DIR}/../../lib/ibmcloud.sh"
source "${SCRIPT_DIR}/../../lib/ssh.sh"
init

FAILURES=0
VSI1="$L2TEST_VSI_1_IP"
VSI2="$L2TEST_VSI_2_IP"
SECONDARY_IP="192.168.10.201"
RESERVED_IP_ID=""

log_info "=== L2-07: Secondary IPs (API-Reserved) ==="

# Get VNI ID for VSI-1
VNI_ID=$(ic_get_vni_id "$L2TEST_VSI_1_ID")
log_info "VSI-1 VNI ID: $VNI_ID"

cleanup() {
  log_info "Cleanup: removing secondary IP from guest and API"
  run_on_subnet_a "$VSI1" "ip addr del ${SECONDARY_IP}/24 dev ens3 2>/dev/null || true"
  if [[ -n "$RESERVED_IP_ID" && "$RESERVED_IP_ID" != "null" ]]; then
    ic_delete_reserved_ip "$SUBNET_A_ID" "$RESERVED_IP_ID" 2>/dev/null || true
  fi
}
trap cleanup EXIT

# --- Test 7a: Reserve IP via API, configure in guest, test reachability ---
log_info "Test 7a: Reserve $SECONDARY_IP via API, configure in guest, ping from VSI-2"

# Reserve the IP on the subnet, bound to VSI-1's VNI
RESERVED_IP_ID=$(ic_reserve_secondary_ip "$SUBNET_A_ID" "$SECONDARY_IP" "$VNI_ID")
log_info "  Reserved IP ID: $RESERVED_IP_ID"

# Configure in guest
run_on_subnet_a "$VSI1" "ip addr add ${SECONDARY_IP}/24 dev ens3 2>/dev/null || true"
sleep 3

# Ping from VSI-2
RESULT=$(run_on_subnet_a "$VSI2" "ping -c 5 -W 3 $SECONDARY_IP 2>&1" || true)
LOSS=$(echo "$RESULT" | grep -oE '[0-9]+% packet loss' | grep -oE '^[0-9]+')

if [[ "$LOSS" == "0" ]]; then
  log_pass "Test 7a: API-reserved secondary IP reachable (0% loss)"
else
  log_fail "Test 7a: API-reserved secondary IP: ${LOSS:-100}% loss (expected 0%)"
  FAILURES=$((FAILURES + 1))
fi

# --- Test 7b: ARP verification ---
log_info "Test 7b: Verify ARP entry for $SECONDARY_IP matches VSI-1's NIC MAC"

# Get VSI-1's actual NIC MAC
VSI1_MAC=$(run_on_subnet_a "$VSI1" "ip link show ens3 | grep -oE 'link/ether [^ ]+' | awk '{print \$2}'")

# Flush ARP on VSI-2 and re-resolve
run_on_subnet_a "$VSI2" "ip neigh flush dev ens3 2>/dev/null || true"
run_on_subnet_a "$VSI2" "ping -c 1 -W 3 $SECONDARY_IP > /dev/null 2>&1 || true"

ARP_MAC=$(run_on_subnet_a "$VSI2" "ip neigh show $SECONDARY_IP dev ens3 2>/dev/null | awk '{print \$3}'")
log_info "  VSI-1 NIC MAC:               $VSI1_MAC"
log_info "  ARP cache MAC for .201:       $ARP_MAC"

if [[ "$ARP_MAC" == "$VSI1_MAC" ]]; then
  log_pass "Test 7b: ARP MAC for reserved secondary IP matches VSI-1's NIC"
else
  log_fail "Test 7b: ARP MAC ($ARP_MAC) doesn't match VSI-1 NIC ($VSI1_MAC)"
  FAILURES=$((FAILURES + 1))
fi

# --- Test 7c: API-reserved but NOT configured in guest ---
log_info "Test 7c: API-reserved IP without guest configuration"

# Remove .201 from guest but keep API reservation
run_on_subnet_a "$VSI1" "ip addr del ${SECONDARY_IP}/24 dev ens3 2>/dev/null || true"
sleep 2

# Verify IP is gone from guest
IP_GONE=$(run_on_subnet_a "$VSI1" "ip addr show ens3 | grep -c '$SECONDARY_IP' || echo 0" | tr -d '[:space:]')
log_info "  IP configured in guest: $([ "$IP_GONE" -eq 0 ] && echo 'NO' || echo 'YES')"

# Check ARP from VSI-2 — fabric should still proxy-ARP (API reservation active)
run_on_subnet_a "$VSI2" "ip neigh flush dev ens3 2>/dev/null || true"
run_on_subnet_a "$VSI2" "ping -c 1 -W 3 $SECONDARY_IP > /dev/null 2>&1 || true"
ARP_STILL=$(run_on_subnet_a "$VSI2" "ip neigh show $SECONDARY_IP dev ens3 2>/dev/null | awk '{print \$3}'")
log_info "  ARP cache after flush+ping: ${ARP_STILL:-NONE}"

if [[ -n "$ARP_STILL" && "$ARP_STILL" != "FAILED" ]]; then
  log_pass "Test 7c: Fabric still proxy-ARPs for reserved IP even without guest config (MAC: $ARP_STILL)"
else
  log_info "Test 7c: Fabric does NOT proxy-ARP without guest config"
fi

# Check if data packets arrive at VSI-1 (tcpdump)
run_on_subnet_a "$VSI1" "timeout 5 tcpdump -i ens3 'host $SECONDARY_IP and icmp' -n -c 10 2>/dev/null > /tmp/l2test-7c.txt &"
sleep 1
run_on_subnet_a "$VSI2" "ping -c 3 -W 2 $SECONDARY_IP > /dev/null 2>&1 || true"
sleep 5

PKTS_ARRIVED=$(run_on_subnet_a "$VSI1" "grep -cE '^[0-9]{2}:' /tmp/l2test-7c.txt 2>/dev/null || echo 0" | tr -d '[:space:]')
log_info "  ICMP packets arriving at VSI-1 ens3: $PKTS_ARRIVED"

if [[ "$PKTS_ARRIVED" -gt 0 ]]; then
  log_pass "Test 7c: Fabric DELIVERS packets to VSI-1 ($PKTS_ARRIVED pkts) — but kernel drops (no local IP)"
  log_info "  This confirms: fabric delivers based on API reservation, kernel drops without IP configured"
else
  log_info "Test 7c: Fabric did NOT deliver packets (0 on tcpdump)"
fi

exit "$FAILURES"
