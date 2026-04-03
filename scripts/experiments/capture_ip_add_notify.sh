#!/bin/bash
# Same test but with arp_notify=1 so the kernel sends GARP on IP add

ip addr flush dev ens9 2>/dev/null
ip link set ens9 up
sysctl -qw net.ipv4.conf.ens9.arp_notify=1
sleep 1

timeout 15 tcpdump -i ens9 -n -e -v 2>/tmp/ens9_capture2.txt &
TCPDUMP_PID=$!
sleep 2

echo "--- Adding 192.168.10.50/32 to ens9 (arp_notify=1) ---"
ip addr add 192.168.10.50/32 dev ens9
echo "--- IP added at $(date +%H:%M:%S.%N) ---"

sleep 10
kill $TCPDUMP_PID 2>/dev/null || true
wait $TCPDUMP_PID 2>/dev/null || true

echo ""
echo "=== CAPTURE OUTPUT ==="
cat /tmp/ens9_capture2.txt
