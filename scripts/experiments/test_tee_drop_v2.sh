#!/bin/bash
# Test v2: TEE to VMware bridge IP (192.168.10.5) via br0
# The gateway must be ARP-reachable — use the VMware L2 VPN Host's
# bridge IP which is on the same /24 as br0 (reachable via vxlan0)

set -e

IFACE="ens9"
OVERLAY_IP="192.168.10.50"
OVERLAY_IP2="192.168.10.60"
VMW_BRIDGE_IP="192.168.10.5"  # VMware L2 VPN Host br0 IP

case "${1:-setup}" in
  setup)
    ip addr flush dev $IFACE 2>/dev/null || true
    ip link set $IFACE up
    ip addr add ${OVERLAY_IP}/32 dev $IFACE
    ip addr add ${OVERLAY_IP2}/32 dev $IFACE

    sysctl -qw net.ipv4.ip_forward=1
    sysctl -qw net.ipv4.conf.${IFACE}.rp_filter=0
    sysctl -qw net.ipv4.conf.all.rp_filter=0
    sysctl -qw net.ipv4.conf.br0.rp_filter=0

    # Warm up ARP for VMware bridge IP
    ping -c 1 -W 3 $VMW_BRIDGE_IP >/dev/null 2>&1 || true

    iptables -t mangle -F PREROUTING 2>/dev/null || true
    iptables -t mangle -A PREROUTING -i $IFACE -d ${OVERLAY_IP} -j TEE --gateway ${VMW_BRIDGE_IP}
    iptables -t mangle -A PREROUTING -i $IFACE -d ${OVERLAY_IP} -j DROP
    iptables -t mangle -A PREROUTING -i $IFACE -d ${OVERLAY_IP2} -j TEE --gateway ${VMW_BRIDGE_IP}
    iptables -t mangle -A PREROUTING -i $IFACE -d ${OVERLAY_IP2} -j DROP

    echo "=== iptables ==="
    iptables -t mangle -L PREROUTING -n -v
    echo ""
    echo "=== ARP for VMware bridge ==="
    ip neigh show | grep $VMW_BRIDGE_IP
    echo ""
    echo "Ready."
    ;;

  cleanup)
    iptables -t mangle -F PREROUTING 2>/dev/null || true
    ip addr flush dev $IFACE 2>/dev/null || true
    echo "Cleaned"
    ;;
esac
