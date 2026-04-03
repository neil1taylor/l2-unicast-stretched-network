#!/usr/bin/env python3
"""Send a gratuitous ARP for a given IP from a given interface."""
import socket, struct, fcntl, sys

if len(sys.argv) != 3:
    print(f"Usage: {sys.argv[0]} <interface> <ip>")
    sys.exit(1)

iface = sys.argv[1]
target_ip = sys.argv[2]

ETH_P_ARP = 0x0806
sock = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(ETH_P_ARP))
sock.bind((iface, 0))

# Get interface MAC
info = fcntl.ioctl(sock.fileno(), 0x8927, struct.pack('256s', iface.encode()))
mac = info[18:24]

ip_bytes = socket.inet_aton(target_ip)
broadcast = b'\xff\xff\xff\xff\xff\xff'

# Ethernet header: dst=broadcast, src=our MAC, type=ARP
eth = broadcast + mac + struct.pack('!H', ETH_P_ARP)

# ARP reply: hardware=ethernet, proto=IPv4, hlen=6, plen=4, op=reply(2)
arp = struct.pack('!HHBBH', 1, 0x0800, 6, 4, 2)
arp += mac + ip_bytes   # sender MAC + sender IP
arp += broadcast + ip_bytes  # target MAC + target IP

pkt = eth + arp
for i in range(5):
    sock.send(pkt)

mac_str = ':'.join(f'{b:02x}' for b in mac)
print(f'Sent 5 gratuitous ARP: {target_ip} is-at {mac_str} on {iface}')
sock.close()
