#!/bin/bash
# Test: iptables TEE+DROP to redirect traffic from ens9 to VMware via WireGuard
#
# Flow:
#   1. VPC delivers .50 to ens9 (kernel accepts locally)
#   2. PREROUTING TEE copies packet to VMware (172.16.255.2 via wg0)
#   3. PREROUTING DROP discards the local copy
#   4. VMware VM-A processes and replies
#   5. Reply comes through bridge → /32 route → VPC gateway → test-vsi-1

set -e

IFACE="ens9"
OVERLAY_IP="192.168.10.50"
OVERLAY_IP2="192.168.10.60"
WG_VMW="172.16.255.2"

case "${1:-setup}" in
  setup)
    echo "=== Configure ens9 with .50 and .60 ==="
    ip addr flush dev $IFACE 2>/dev/null || true
    ip link set $IFACE up
    ip addr add ${OVERLAY_IP}/32 dev $IFACE
    ip addr add ${OVERLAY_IP2}/32 dev $IFACE

    sysctl -qw net.ipv4.ip_forward=1
    sysctl -qw net.ipv4.conf.${IFACE}.rp_filter=0
    sysctl -qw net.ipv4.conf.all.rp_filter=0

    echo "=== Install iptables TEE+DROP ==="
    # Flush any previous rules
    iptables -t mangle -F PREROUTING 2>/dev/null || true

    # TEE copies packet to VMware WireGuard endpoint, DROP discards local copy
    iptables -t mangle -A PREROUTING -i $IFACE -d ${OVERLAY_IP} -j TEE --gateway ${WG_VMW}
    iptables -t mangle -A PREROUTING -i $IFACE -d ${OVERLAY_IP} -j DROP
    iptables -t mangle -A PREROUTING -i $IFACE -d ${OVERLAY_IP2} -j TEE --gateway ${WG_VMW}
    iptables -t mangle -A PREROUTING -i $IFACE -d ${OVERLAY_IP2} -j DROP

    echo ""
    echo "=== iptables mangle PREROUTING ==="
    iptables -t mangle -L PREROUTING -n -v
    echo ""
    echo "=== Addresses on ens9 ==="
    ip addr show $IFACE | grep inet
    echo ""
    echo "=== Route to WG VMware endpoint ==="
    ip route get $WG_VMW
    echo ""
    echo "Ready. Ping .50 from test-vsi-1."
    ;;

  cleanup)
    echo "=== Cleanup ==="
    iptables -t mangle -F PREROUTING 2>/dev/null || true
    ip addr flush dev $IFACE 2>/dev/null || true
    echo "Cleaned"
    ;;
esac
