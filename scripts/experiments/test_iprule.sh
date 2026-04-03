#!/bin/bash
# Test: ip rule priority trick to forward instead of accept locally
# Keep .50 on ens9 (VPC delivers), but route ens9 traffic via table
# that forwards to br0 instead of accepting locally.

set -e

IFACE="ens9"
OVERLAY_IP="192.168.10.50"

case "${1:-setup}" in
  setup)
    echo "=== Configure ens9 with IP ==="
    ip addr flush dev $IFACE 2>/dev/null || true
    ip link set $IFACE up
    ip addr add ${OVERLAY_IP}/32 dev $IFACE

    sysctl -qw net.ipv4.ip_forward=1
    sysctl -qw net.ipv4.conf.${IFACE}.rp_filter=0
    sysctl -qw net.ipv4.conf.all.rp_filter=0

    echo "=== Manipulate ip rules ==="
    # Remove default local table lookup (priority 0)
    ip rule del priority 0 lookup local 2>/dev/null || true

    # Add forwarding rule for ens9 traffic (higher priority)
    ip rule del iif $IFACE lookup 200 2>/dev/null || true
    ip rule add priority 50 iif $IFACE lookup 200

    # Re-add local table at lower priority
    ip rule add priority 100 lookup local 2>/dev/null || true

    # Table 200: forward 192.168.10.0/24 via br0 (to VMware)
    ip route flush table 200 2>/dev/null || true
    ip route add 192.168.10.0/24 dev br0 table 200
    ip route add default via 10.20.0.1 dev br0 table 200

    echo ""
    echo "=== IP rules ==="
    ip rule show
    echo ""
    echo "=== Table 200 ==="
    ip route show table 200
    echo ""
    echo "=== Local table still has .50 ==="
    ip route show table local | grep $OVERLAY_IP
    echo ""
    echo "=== Route lookup for .50 from ens9 ==="
    ip route get $OVERLAY_IP iif $IFACE 2>&1 || true
    echo "=== Route lookup for .50 normal ==="
    ip route get $OVERLAY_IP 2>&1 || true
    echo ""
    echo "Ready. Send ping from test-vsi-1."
    ;;

  cleanup)
    echo "=== Restore default ip rules ==="
    ip rule del priority 50 iif $IFACE lookup 200 2>/dev/null || true
    ip rule del priority 100 lookup local 2>/dev/null || true
    ip rule add priority 0 lookup local 2>/dev/null || true
    ip addr flush dev $IFACE 2>/dev/null || true
    ip route flush table 200 2>/dev/null || true
    echo "Restored"
    ip rule show
    ;;
esac
