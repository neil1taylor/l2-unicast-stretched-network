#!/bin/bash
# Capture all traffic on ens9 while adding an IP, to see what VPC observes

ip addr flush dev ens9 2>/dev/null
ip link set ens9 up
sleep 1

# Capture ALL traffic (ARP, IP, everything) with full detail
timeout 15 tcpdump -i ens9 -n -e -v 2>/tmp/ens9_capture.txt &
TCPDUMP_PID=$!
sleep 2

echo "--- Adding 192.168.10.50/32 to ens9 ---"
ip addr add 192.168.10.50/32 dev ens9
echo "--- IP added at $(date +%H:%M:%S.%N) ---"

# Also check arp_notify setting
echo "arp_notify = $(cat /proc/sys/net/ipv4/conf/ens9/arp_notify)"

sleep 10
kill $TCPDUMP_PID 2>/dev/null || true
wait $TCPDUMP_PID 2>/dev/null || true

echo ""
echo "=== CAPTURE OUTPUT ==="
cat /tmp/ens9_capture.txt

echo ""
echo "=== Kernel ARP table for ens9 ==="
ip neigh show dev ens9
