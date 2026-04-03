#!/bin/bash
# Test namespace approach with external ping trigger
# Usage: bash test_namespace_v2.sh [setup|capture|cleanup]

set -e
NS="l2vpn-ns"
IFACE="ens9"
OVERLAY_IP="192.168.10.50"

case "${1:-setup}" in
  setup)
    echo "=== Setting up namespace ==="
    ip netns del $NS 2>/dev/null || true
    ip addr flush dev $IFACE 2>/dev/null || true
    ip link set $IFACE up 2>/dev/null || true

    ip netns add $NS
    ip link set $IFACE netns $NS

    ip netns exec $NS bash -c "
      ip link set lo up
      ip link set $IFACE up
      ip addr add ${OVERLAY_IP}/32 dev $IFACE
      ip route del local ${OVERLAY_IP} dev $IFACE table local 2>/dev/null || true
      ip route add ${OVERLAY_IP}/32 dev $IFACE 2>/dev/null || true
      sysctl -qw net.ipv4.ip_forward=1
      sysctl -qw net.ipv4.conf.${IFACE}.rp_filter=0
      sysctl -qw net.ipv4.conf.all.rp_filter=0
    "
    echo "Namespace ready. Local route for .50 removed. Now run: ping from test-vsi-1"
    echo "Then run: bash test_namespace_v2.sh capture"
    ;;

  capture)
    echo "=== Capturing on ens9 in namespace (20s) ==="
    ip netns exec $NS timeout 20 tcpdump -i $IFACE -n -e -c 20 2>&1 || true
    ;;

  cleanup)
    echo "=== Cleanup ==="
    ip netns exec $NS ip link set $IFACE netns 1 2>/dev/null || true
    ip netns del $NS 2>/dev/null || true
    ip link set $IFACE up 2>/dev/null || true
    echo "Done"
    ;;
esac
