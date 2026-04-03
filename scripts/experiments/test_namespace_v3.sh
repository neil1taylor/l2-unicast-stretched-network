#!/bin/bash
# Test: namespace WITH local route (VPC delivers), use iptables to forward
# Instead of removing local route, keep it and use PREROUTING DNAT
# to redirect to the VMware VM via br0 in the same namespace

set -e
NS="l2vpn-ns"
IFACE="ens9"
OVERLAY_IP="192.168.10.50"

case "${1:-setup}" in
  setup)
    echo "=== Setting up namespace WITH local route ==="
    ip netns del $NS 2>/dev/null || true
    ip addr flush dev $IFACE 2>/dev/null || true
    ip link set $IFACE up 2>/dev/null || true

    ip netns add $NS
    ip link set $IFACE netns $NS

    ip netns exec $NS bash -c "
      ip link set lo up
      ip link set $IFACE up

      # Add IP WITH local route (so VPC delivers)
      ip addr add ${OVERLAY_IP}/32 dev $IFACE

      sysctl -qw net.ipv4.ip_forward=1
      sysctl -qw net.ipv4.conf.${IFACE}.rp_filter=0
      sysctl -qw net.ipv4.conf.all.rp_filter=0

      echo 'Local route:'
      ip route show table local | grep ${OVERLAY_IP}
      echo 'Address:'
      ip addr show $IFACE | grep inet
    "
    echo "Namespace ready WITH local route. VPC should deliver."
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
