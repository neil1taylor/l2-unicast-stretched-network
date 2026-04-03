#!/bin/bash
# Test: can a network namespace trick VPC into delivering
# while the kernel forwards instead of accepting locally?
#
# Theory: VPC detects .50 at the virtio level (sees IP on ens9),
# but namespace-level local route removal lets us forward.

set -e

NS="l2vpn-ns"
IFACE="ens9"
OVERLAY_IP="192.168.10.50"

echo "=== Step 1: Clean up any previous state ==="
ip netns del $NS 2>/dev/null || true
ip link set $IFACE netns 1 2>/dev/null || true  # return to host if in namespace
ip addr flush dev $IFACE 2>/dev/null || true
ip link set $IFACE up 2>/dev/null || true

echo "=== Step 2: Create namespace ==="
ip netns add $NS

echo "=== Step 3: Move ens9 into namespace ==="
ip link set $IFACE netns $NS

echo "=== Step 4: Configure ens9 inside namespace ==="
ip netns exec $NS bash -c "
  ip link set lo up
  ip link set $IFACE up

  # Add the IP so VPC (hopefully) activates delivery
  ip addr add ${OVERLAY_IP}/32 dev $IFACE

  echo '--- Before local route removal ---'
  echo 'Local table:'
  ip route show table local | grep $OVERLAY_IP
  echo 'Addresses:'
  ip addr show $IFACE | grep inet

  # Remove the local route so kernel forwards instead of accepts
  ip route del local ${OVERLAY_IP} dev $IFACE table local 2>/dev/null || true

  echo ''
  echo '--- After local route removal ---'
  echo 'Local table:'
  ip route show table local | grep $OVERLAY_IP || echo '(none - removed)'

  # Add a route so forwarded packets have somewhere to go
  # For now just route to a dummy — we just want to see if VPC delivers
  ip route add ${OVERLAY_IP}/32 dev $IFACE  # route back out same interface as test

  # Enable forwarding
  sysctl -qw net.ipv4.ip_forward=1
  sysctl -qw net.ipv4.conf.${IFACE}.rp_filter=0
  sysctl -qw net.ipv4.conf.all.rp_filter=0
"

echo ""
echo "=== Step 5: Start tcpdump in namespace ==="
ip netns exec $NS timeout 15 tcpdump -i $IFACE -n -e -c 20 2>/tmp/ns_capture.txt &
TCPDUMP_PID=$!
sleep 2

echo "=== Step 6: Waiting for VPC to detect (10s) ==="
sleep 10

echo ""
echo "=== CAPTURE OUTPUT ==="
kill $TCPDUMP_PID 2>/dev/null || true
wait $TCPDUMP_PID 2>/dev/null || true
cat /tmp/ns_capture.txt

echo ""
echo "=== Step 7: Cleanup — return ens9 to host ==="
ip netns exec $NS ip link set $IFACE netns 1
ip netns del $NS 2>/dev/null || true
ip link set $IFACE up 2>/dev/null || true
echo "Done"
