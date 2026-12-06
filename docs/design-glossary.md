# Glossary of layer 2, tunnelling and VPC networking terms

<!-- evidence: none -->

Definitions of the layer 2, tunnelling, VPC and NSX terms used in the design of a unicast stretched network between VMware and IBM Cloud VPC.

![Diagram: the bridge, VXLAN and WireGuard interfaces on the L2 VPN VSI and the L2 VPN Host, the Transit Gateway between them, the VPC fabric on Subnet A and the NSX T1 gateway.](images/design-glossary.drawio.svg)

[Download the diagram](images/design-glossary.drawio.svg) to edit it in draw.io. Bold names run the bridge and the tunnel; grey is the Transit Gateway. The numbers match the key in the diagram, which names the glossary group that applies at each place.

This document uses networking terms that may not be familiar to all readers. This glossary covers the essentials — terms are grouped by topic, not alphabetically, so you can read top-to-bottom as a primer.

## Networking Layers

| Term | Meaning |
|------|---------|
| **Layer 2 (L2)** | The data link layer. Deals with **MAC addresses** and **frames**. A traditional Ethernet switch operates at L2 — it learns which MAC is on which port and forwards frames accordingly. L2 has no concept of IP addresses. |
| **Layer 3 (L3)** | The network layer. Deals with **IP addresses** and **packets**. A router operates at L3 — it looks at the destination IP, consults a routing table, and forwards to the next hop. Routers **decrement the TTL** (time to live) on each packet; switches do not. |
| **Frame** | An L2 data unit. Contains a source MAC, destination MAC, an ethertype (what protocol is inside — e.g., `0x0800` for IP, `0x0806` for ARP), and the payload. |
| **Packet** | An L3 data unit. An IP packet rides inside an Ethernet frame. Contains source IP, destination IP, TTL, and protocol-specific data. |
| **MAC address** | A 48-bit hardware address assigned to a network interface (e.g., `02:00:05:bd:03:5a`). Used by L2 switching to deliver frames to the correct port. Each VPC VSI NIC has a unique MAC. |
| **TTL (Time To Live)** | A counter in the IP header, set to 64 by default on Linux. Each router that forwards the packet decrements TTL by 1. If TTL reaches 0, the packet is dropped. L2 switches do **not** decrement TTL. Checking TTL is one way to determine whether traffic is being routed (L3) or switched (L2). |
| **MTU (Maximum Transmission Unit)** | The largest frame size a network link can carry, typically 1500 bytes for Ethernet. Encapsulation (VXLAN, WireGuard) adds headers, so the inner MTU must be reduced to fit. |

## Address Resolution

| Term | Meaning |
|------|---------|
| **ARP (Address Resolution Protocol)** | The protocol that maps IP addresses to MAC addresses. When a host wants to send a packet to 192.168.10.9 but only knows the IP, it broadcasts an ARP request: "who has 192.168.10.9? tell me your MAC." On a traditional network, every host on the subnet receives this broadcast. The owner replies with its MAC address. |
| **Proxy-ARP** | Instead of letting ARP requests broadcast to all hosts, an intermediary (in VPC's case, the fabric) **intercepts the ARP request and answers it directly** using its known IP-to-MAC bindings. The target host never sees the request. VPC uses proxy-ARP for all ARP resolution between VSIs. |
| **GARP (Gratuitous ARP)** | An unsolicited ARP announcement: "my IP is X and my MAC is Y." Hosts use GARP to announce their presence or to signal that an IP has moved to a new MAC (e.g., during VM migration). On traditional networks, GARP is broadcast to all hosts. VPC does not flood GARP. |
| **ARP cache / ARP table** | Each host maintains a local cache of recently-resolved IP-to-MAC mappings so it doesn't need to ARP every time. Entries age out after a few minutes. |

## Broadcast, Unknown Unicast, and Multicast (BUM)

| Term | Meaning |
|------|---------|
| **Unicast** | Traffic sent to a single specific destination MAC address. Normal host-to-host communication. |
| **Broadcast** | Traffic sent to all hosts on a network segment (destination MAC `ff:ff:ff:ff:ff:ff`). ARP requests, DHCP discovery, and GARP are all broadcast. VPC does not deliver broadcast. |
| **Multicast** | Traffic sent to a group of hosts that have opted in (e.g., video streaming, service discovery). VPC does not deliver multicast. |
| **Unknown unicast** | A frame addressed to a specific MAC that the switch hasn't seen before. A traditional switch **floods** it to all ports, hoping the owner will respond. VPC drops unknown unicast — every MAC must be in the fabric's binding table. |
| **BUM traffic** | Collective term for **B**roadcast, **U**nknown unicast, and **M**ulticast. These are the three types of traffic that flood on traditional L2 networks. VPC suppresses all three. |
| **Broadcast domain** | The set of hosts that receive each other's broadcast traffic. On a traditional switch, all ports in the same VLAN are one broadcast domain. VPC has **no broadcast domain** — broadcasts are never delivered. |

## Tunneling and Overlay

| Term | Meaning |
|------|---------|
| **Overlay network** | A virtual network built on top of an existing ("underlay") network. Traffic between overlay endpoints is encapsulated — wrapped inside underlay packets — so the underlay doesn't need to understand the overlay's addresses. This project uses VXLAN as the overlay. |
| **Underlay** | The physical or cloud network that carries encapsulated overlay traffic. In this project, the underlay is the VPC fabric + Transit Gateway. |
| **VXLAN (Virtual Extensible LAN)** | An overlay protocol that encapsulates L2 Ethernet frames inside UDP packets. This lets two endpoints on different L3 networks (VPC and VMware) behave as if they're on the same L2 segment. Each VXLAN tunnel has a **VNI** (VXLAN Network Identifier, e.g., VNI 100) to distinguish different overlay segments. Uses UDP port 4789. |
| **WireGuard** | A modern, lightweight VPN tunnel that encrypts all traffic between two endpoints. In this project, WireGuard encrypts the VXLAN traffic — required because the VPC fabric validates source MAC/IP on all frames and drops unknown unicast, which would block bridged VMware traffic. Encryption makes the payload opaque so these checks don't apply. Uses UDP port 51820. |
| **Tunnel** | A point-to-point connection between two endpoints where traffic is encapsulated (and optionally encrypted). WireGuard creates an encrypted tunnel; VXLAN creates an L2 overlay tunnel inside it. |
| **Encapsulation** | Wrapping one protocol's data inside another protocol's packet. VXLAN encapsulates Ethernet frames in UDP; WireGuard encapsulates the VXLAN-over-UDP in encrypted UDP. Each layer adds headers, which is why the inner MTU must be reduced. |

## Bridges and Switching

| Term | Meaning |
|------|---------|
| **Bridge (Linux bridge)** | A software L2 switch in the Linux kernel. Created with `ip link add br0 type bridge`. It connects multiple network interfaces ("ports") and forwards frames between them based on MAC addresses, just like a physical Ethernet switch. |
| **FDB (Forwarding Database)** | The bridge's MAC address table. When a frame arrives on a port, the bridge records "MAC X is reachable via port Y." Future frames to MAC X are sent only to port Y, not flooded to all ports. Also called the MAC table. |
| **MAC learning** | The process by which a bridge populates its FDB. When it sees a frame from MAC X arriving on port 1, it learns "MAC X is on port 1." This happens automatically — no configuration needed. |
| **neigh_suppress** | A Linux bridge feature that enables local ARP caching on the bridge. When enabled, the bridge answers ARP requests from its own neighbor cache instead of flooding them across the tunnel. This reduces tunnel traffic at scale. |
| **Bridge port** | A network interface attached to a bridge. In this project, br0 has two ports: the physical NIC (ens3 on VPC, ens224 on VMware) and the VXLAN tunnel (vxlan0). |

## Routing Concepts

| Term | Meaning |
|------|---------|
| **CIDR (Classless Inter-Domain Routing)** | A notation for IP address ranges. `192.168.10.0/24` means "the first 24 bits are the network prefix" — so the range is 192.168.10.0 through 192.168.10.255 (256 addresses). `/32` means a single host address. |
| **Subnet** | A range of IP addresses that share a common prefix. Hosts on the same subnet can communicate at L2 (via ARP + switching) without needing a router. |
| **Next hop** | The IP address of the next router to forward a packet to. When a routing table says `192.168.10.5/32 via 192.168.20.1`, the next hop is 192.168.20.1. |
| **Longest-prefix match** | How routers choose between overlapping routes. If both `192.168.10.0/24` and `192.168.10.5/32` match a destination, the `/32` wins because it's more specific (longer prefix). This is how /32 return routes override the /24 bridge route. |
| **IP forwarding** | When a Linux host receives a packet destined for another IP, it can either drop it (default) or forward it to the next hop (when `sysctl net.ipv4.ip_forward=1`). The L2 VPN VSI has forwarding enabled because it acts as a router between subnets. |
| **Custom route / egress CR** | A VPC routing rule that overrides default routing. An egress custom route intercepts outbound traffic and redirects it — e.g., "all traffic from Subnet A goes via the L2 VPN VSI." However, custom routes do NOT fire for same-subnet destinations. |

## VPC-Specific Terms

| Term | Meaning |
|------|---------|
| **VPC (Virtual Private Cloud)** | An isolated cloud network in IBM Cloud. Contains subnets, VSIs, security groups, and routing tables. |
| **VSI (Virtual Server Instance)** | A virtual machine in VPC. Equivalent to an EC2 instance (AWS) or a VM in vSphere. |
| **VPC fabric** | IBM's software-defined networking layer that underlies every VPC. It handles packet forwarding, ARP proxy, source validation, and VNI encapsulation. You never interact with it directly — it's the invisible infrastructure that connects VSIs. |
| **VNI (Virtual Network Interface)** | In VPC context, the network attachment point for a VSI. Each VSI has a primary VNI with an IP and MAC assigned by the fabric. VNIs can have secondary reserved IPs. (Note: VNI also stands for "VXLAN Network Identifier" — a different concept. Context makes it clear which is meant.) |
| **allow_ip_spoofing** | A VNI setting that relaxes source IP validation. By default, VPC drops packets whose source IP doesn't match the VNI's assigned IP. Enabling this lets the VSI send packets with other source IPs — required for the L2 VPN VSI to forward bridged traffic. Does NOT relax source MAC validation. |
| **Security group** | A stateful firewall attached to a VNI. Rules allow/deny traffic by protocol, port, and source/destination. Inbound rules control what can reach the VSI; outbound rules control what can leave. |
| **Floating IP** | A public IP address that can be associated with a VSI's VNI. Provides inbound access from the internet via DNAT (destination NAT). |
| **Reserved IP** | An IP address on a subnet that is explicitly assigned to a VNI via the VPC API. The fabric uses reserved IPs to populate its proxy-ARP binding table. |
| **Transit Gateway (TGW)** | An IBM Cloud service that connects VPCs, classic infrastructure, and on-premises networks. In this project, the TGW provides private IP connectivity between VPC Subnet B and the VMware transport segment. |

## VMware / NSX Terms

| Term | Meaning |
|------|---------|
| **NSX** | VMware's software-defined networking platform. Manages virtual switches, routers, segments, and firewall rules for VMs running on vSphere. |
| **NSX segment** | A virtual network in NSX, equivalent to a VLAN or VPC subnet. VMs connect to segments. This project uses one NSX segment for workload traffic (192.168.10.0/24). WireGuard tunnel traffic uses a classic VLAN transport (VLAN 832, 10.134.159.120/29) that bypasses NSX entirely. |
| **T0 / T1 gateway** | NSX's tiered routing model. A T0 (Tier-0) gateway connects to the physical network (north-south). A T1 (Tier-1) gateway connects segments within the NSX environment (east-west) and uplinks to a T0. |
| **MAC discovery profile** | An NSX segment setting that enables MAC learning and unknown unicast flooding. Required on the workload segment so NSX forwards frames with VPC-originated MACs that NSX hasn't seen before. |
| **OVA (Open Virtualization Appliance)** | A packaged VM image format. Used to deploy the L2 VPN Host on VMware. |
| **govc** | A command-line tool for interacting with vCenter (VMware's management platform). Used as a fallback when SSH to VMware VMs is unreliable. |
| **vCenter** | VMware's centralized management server for ESXi hosts and VMs. Provides APIs for VM power operations, network configuration, etc. |
