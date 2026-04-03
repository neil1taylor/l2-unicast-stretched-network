# Simulated L2 Extension over L3 — Test Guide
## VMware to IBM Cloud VPC using VXLAN-over-WireGuard Bridge

---

## Glossary

This document uses networking terms that may not be familiar to all readers. This glossary covers the essentials — terms are grouped by topic, not alphabetically, so you can read top-to-bottom as a primer.

### Networking Layers

| Term | Meaning |
|------|---------|
| **Layer 2 (L2)** | The data link layer. Deals with **MAC addresses** and **frames**. A traditional Ethernet switch operates at L2 — it learns which MAC is on which port and forwards frames accordingly. L2 has no concept of IP addresses. |
| **Layer 3 (L3)** | The network layer. Deals with **IP addresses** and **packets**. A router operates at L3 — it looks at the destination IP, consults a routing table, and forwards to the next hop. Routers **decrement the TTL** (time to live) on each packet; switches do not. |
| **Frame** | An L2 data unit. Contains a source MAC, destination MAC, an ethertype (what protocol is inside — e.g., `0x0800` for IP, `0x0806` for ARP), and the payload. |
| **Packet** | An L3 data unit. An IP packet rides inside an Ethernet frame. Contains source IP, destination IP, TTL, and protocol-specific data. |
| **MAC address** | A 48-bit hardware address assigned to a network interface (e.g., `02:00:05:bd:03:5a`). Used by L2 switching to deliver frames to the correct port. Each VPC VSI NIC has a unique MAC. |
| **TTL (Time To Live)** | A counter in the IP header, set to 64 by default on Linux. Each router that forwards the packet decrements TTL by 1. If TTL reaches 0, the packet is dropped. L2 switches do **not** decrement TTL. Checking TTL is one way to determine whether traffic is being routed (L3) or switched (L2). |
| **MTU (Maximum Transmission Unit)** | The largest frame size a network link can carry, typically 1500 bytes for Ethernet. Encapsulation (VXLAN, WireGuard) adds headers, so the inner MTU must be reduced to fit. |

### Address Resolution

| Term | Meaning |
|------|---------|
| **ARP (Address Resolution Protocol)** | The protocol that maps IP addresses to MAC addresses. When a host wants to send a packet to 192.168.10.9 but only knows the IP, it broadcasts an ARP request: "who has 192.168.10.9? tell me your MAC." On a traditional network, every host on the subnet receives this broadcast. The owner replies with its MAC address. |
| **Proxy-ARP** | Instead of letting ARP requests broadcast to all hosts, an intermediary (in VPC's case, the fabric) **intercepts the ARP request and answers it directly** using its known IP-to-MAC bindings. The target host never sees the request. VPC uses proxy-ARP for all ARP resolution between VSIs. |
| **GARP (Gratuitous ARP)** | An unsolicited ARP announcement: "my IP is X and my MAC is Y." Hosts use GARP to announce their presence or to signal that an IP has moved to a new MAC (e.g., during VM migration). On traditional networks, GARP is broadcast to all hosts. VPC does not flood GARP. |
| **ARP cache / ARP table** | Each host maintains a local cache of recently-resolved IP-to-MAC mappings so it doesn't need to ARP every time. Entries age out after a few minutes. |

### Broadcast, Unknown Unicast, and Multicast (BUM)

| Term | Meaning |
|------|---------|
| **Unicast** | Traffic sent to a single specific destination MAC address. Normal host-to-host communication. |
| **Broadcast** | Traffic sent to all hosts on a network segment (destination MAC `ff:ff:ff:ff:ff:ff`). ARP requests, DHCP discovery, and GARP are all broadcast. VPC does not deliver broadcast. |
| **Multicast** | Traffic sent to a group of hosts that have opted in (e.g., video streaming, service discovery). VPC does not deliver multicast. |
| **Unknown unicast** | A frame addressed to a specific MAC that the switch hasn't seen before. A traditional switch **floods** it to all ports, hoping the owner will respond. VPC drops unknown unicast — every MAC must be in the fabric's binding table. |
| **BUM traffic** | Collective term for **B**roadcast, **U**nknown unicast, and **M**ulticast. These are the three types of traffic that flood on traditional L2 networks. VPC suppresses all three. |
| **Broadcast domain** | The set of hosts that receive each other's broadcast traffic. On a traditional switch, all ports in the same VLAN are one broadcast domain. VPC has **no broadcast domain** — broadcasts are never delivered. |

### Tunneling and Overlay

| Term | Meaning |
|------|---------|
| **Overlay network** | A virtual network built on top of an existing ("underlay") network. Traffic between overlay endpoints is encapsulated — wrapped inside underlay packets — so the underlay doesn't need to understand the overlay's addresses. This project uses VXLAN as the overlay. |
| **Underlay** | The physical or cloud network that carries encapsulated overlay traffic. In this project, the underlay is the VPC fabric + Transit Gateway. |
| **VXLAN (Virtual Extensible LAN)** | An overlay protocol that encapsulates L2 Ethernet frames inside UDP packets. This lets two endpoints on different L3 networks (VPC and VMware) behave as if they're on the same L2 segment. Each VXLAN tunnel has a **VNI** (VXLAN Network Identifier, e.g., VNI 100) to distinguish different overlay segments. Uses UDP port 4789. |
| **WireGuard** | A modern, lightweight VPN tunnel that encrypts all traffic between two endpoints. In this project, WireGuard is used to encrypt the VXLAN traffic — required because VPC's fabric inspects and drops unencrypted VXLAN. WireGuard uses UDP port 51820. |
| **Tunnel** | A point-to-point connection between two endpoints where traffic is encapsulated (and optionally encrypted). WireGuard creates an encrypted tunnel; VXLAN creates an L2 overlay tunnel inside it. |
| **Encapsulation** | Wrapping one protocol's data inside another protocol's packet. VXLAN encapsulates Ethernet frames in UDP; WireGuard encapsulates the VXLAN-over-UDP in encrypted UDP. Each layer adds headers, which is why the inner MTU must be reduced. |

### Bridges and Switching

| Term | Meaning |
|------|---------|
| **Bridge (Linux bridge)** | A software L2 switch in the Linux kernel. Created with `ip link add br0 type bridge`. It connects multiple network interfaces ("ports") and forwards frames between them based on MAC addresses, just like a physical Ethernet switch. |
| **FDB (Forwarding Database)** | The bridge's MAC address table. When a frame arrives on a port, the bridge records "MAC X is reachable via port Y." Future frames to MAC X are sent only to port Y, not flooded to all ports. Also called the MAC table. |
| **MAC learning** | The process by which a bridge populates its FDB. When it sees a frame from MAC X arriving on port 1, it learns "MAC X is on port 1." This happens automatically — no configuration needed. |
| **neigh_suppress** | A Linux bridge feature that enables local ARP caching on the bridge. When enabled, the bridge answers ARP requests from its own neighbor cache instead of flooding them across the tunnel. This reduces tunnel traffic at scale. |
| **Bridge port** | A network interface attached to a bridge. In this project, br0 has two ports: the physical NIC (ens3 or ens192) and the VXLAN tunnel (vxlan0). |

### Routing Concepts

| Term | Meaning |
|------|---------|
| **CIDR (Classless Inter-Domain Routing)** | A notation for IP address ranges. `192.168.10.0/24` means "the first 24 bits are the network prefix" — so the range is 192.168.10.0 through 192.168.10.255 (256 addresses). `/32` means a single host address. |
| **Subnet** | A range of IP addresses that share a common prefix. Hosts on the same subnet can communicate at L2 (via ARP + switching) without needing a router. |
| **Next hop** | The IP address of the next router to forward a packet to. When a routing table says `192.168.10.4/32 via 10.20.0.1`, the next hop is 10.20.0.1. |
| **Longest-prefix match** | How routers choose between overlapping routes. If both `192.168.10.0/24` and `192.168.10.4/32` match a destination, the `/32` wins because it's more specific (longer prefix). This is how /32 return routes override the /24 bridge route. |
| **IP forwarding** | When a Linux host receives a packet destined for another IP, it can either drop it (default) or forward it to the next hop (when `sysctl net.ipv4.ip_forward=1`). The L2 VPN VSI has forwarding enabled because it acts as a router between subnets. |
| **Custom route / egress CR** | A VPC routing rule that overrides default routing. An egress custom route intercepts outbound traffic and redirects it — e.g., "all traffic from Subnet A goes via the L2 VPN VSI." However, custom routes do NOT fire for same-subnet destinations. |

### VPC-Specific Terms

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

### VMware / NSX Terms

| Term | Meaning |
|------|---------|
| **NSX** | VMware's software-defined networking platform. Manages virtual switches, routers, segments, and firewall rules for VMs running on vSphere. |
| **NSX segment** | A virtual network in NSX, equivalent to a VLAN or VPC subnet. VMs connect to segments. This project uses two segments: a workload segment (192.168.10.0/24) and a transport segment (192.168.2.0/24) that carries WireGuard tunnel traffic. |
| **T0 / T1 gateway** | NSX's tiered routing model. A T0 (Tier-0) gateway connects to the physical network (north-south). A T1 (Tier-1) gateway connects segments within the NSX environment (east-west) and uplinks to a T0. |
| **MAC discovery profile** | An NSX segment setting that enables MAC learning and unknown unicast flooding. Required on the workload segment so NSX forwards frames with VPC-originated MACs that NSX hasn't seen before. |
| **OVA (Open Virtualization Appliance)** | A packaged VM image format. Used to deploy the L2 VPN Host on VMware. |
| **govc** | A command-line tool for interacting with vCenter (VMware's management platform). Used as a fallback when SSH to VMware VMs is unreliable. |
| **vCenter** | VMware's centralized management server for ESXi hosts and VMs. Provides APIs for VM power operations, network configuration, etc. |

---

## Overview

This guide covers how to simulate an HCX-style L2 extension between VMware on-premises and IBM Cloud VPC without native L2 bridging. The approach uses:

- A **Linux VSI in VPC** acting as a VXLAN bridge endpoint (L2 VPN VSI)
- A **Linux VM on VMware** acting as the on-premises VXLAN bridge endpoint (L2 VPN Host)
- A **WireGuard tunnel** encrypting the transport — required because VPC fabric blocks unencrypted VXLAN unicast IP payloads
- A **VXLAN tunnel** (VNI 100, UDP 4789) running inside WireGuard (172.16.255.1 ↔ 172.16.255.2)
- **Dual-NIC L2 VPN Host**: ens192 on transport segment (192.168.2.12, carries WireGuard-encrypted VXLAN traffic via TGW), ens224 on workload segment (192.168.10.0/24, bridged with vxlan0)
- **Linux bridges** (br0) on both sides bridging vxlan0 with local NIC — bridge MAC must match the physical NIC MAC (VNI MAC on VPC, ens224 MAC on VMware)
- **NSX MAC discovery profile** with `mac_learning_enabled` + `unknown_unicast_flooding_enabled` on the workload segment — required so NSX forwards frames with unknown (VPC) MACs
- **ARP suppression** (neigh_suppress) to prevent broadcast flooding at scale
- **VPC custom routes** (egress CRs) to steer traffic through the L2 VPN VSI

ARP suppression (neigh_suppress) prevents broadcast flooding at scale. Initial unknown traffic floods once for MAC learning, then subsequent ARP is answered locally from the bridge's neighbor cache.

---

## Why VPC Requires These Workarounds — Fabric Internals

IBM Cloud VPC is **not a traditional Layer 2 network**. It is a software-defined overlay that behaves as a **controlled, validated unicast L2 switch** — it switches intra-subnet traffic without TTL decrement (L2), but uses proxy-ARP, suppresses broadcast/multicast, validates source IP/MAC, and drops non-IP ethertypes (L3-like control plane). Understanding how the fabric works explains why every workaround in this project is necessary.

### The Fabric Architecture

The VPC fabric provides an **"implicit router function"** that isolates each VPC using a **Virtual Routing Function (VRF)**. There is no publicly named SDN controller — IBM describes it as a managed fabric service built on vendor-agnostic programmable SmartNICs with flow-based exact-match rules offloaded to hardware.

**Encapsulation:** Within a zone, the fabric tags every packet with a **Virtual Network Identifier (VNI)** on ingress and strips it on egress. For inter-zone traffic, the implicit router removes the VNI and forwards via **MPLS VPN** across the cloud backbone.

**Reserved addresses:** Every subnet reserves 5 addresses — `.0` (network), `.1` (fabric-owned gateway), `.2` and `.3` (IBM reserved), and the broadcast address — reflecting the fabric's centralized L3 control.

### How ARP Works in VPC — Proxy-ARP

On a traditional L2 network, ARP is broadcast: a host sends "who has IP X?" to every device on the segment, and the owner of X replies with its MAC address. In VPC there is **no broadcast domain** — ARP requests are never flooded. Instead, the fabric uses **proxy-ARP**: it intercepts ARP requests and answers them itself, using IP-to-MAC bindings it maintains from the VPC API (reserved IPs, VNI attachments).

When a VSI sends an ARP request:

1. The fabric **intercepts** the ARP request at the virtual switch
2. It looks up the target IP in its binding table (populated from VPC API reservations)
3. It **responds on behalf of the target** with the correct MAC address — this is proxy-ARP
4. The ARP request is **never forwarded** to the target VSI or any other instance

From the VSI's perspective ARP "works" — it sends a request and gets a reply — but the reply comes from the **fabric itself**, not from the destination instance's NIC. The reply contains the target's real MAC address (not a synthetic one), and arrives in sub-millisecond time (0.2–0.3 ms measured) since no network round-trip is needed.

**Consequence:** Only IPs that are registered in the VPC API (primary IPs, reserved secondary IPs) get proxy-ARP entries. If a guest configures an IP that isn't API-registered, no other VSI can resolve it via ARP — the fabric has no binding for it and silently drops the ARP request.

### Packet Flow Types

The fabric handles six distinct packet flow types:

| Flow | Path |
|---|---|
| Intra-subnet, same hypervisor | Switched locally |
| Intra-subnet, different hypervisor | VNI encapsulated across zone fabric |
| Inter-subnet, same zone | Implicit router strips/adds VNI |
| Inter-subnet, different zone | MPLS VPN across backbone |
| To IBM services (IaaS/CSE) | NAT to service endpoints |
| To internet | Public Gateway (SNAT) or Floating IP (DNAT) |

### No BUM Traffic

Traditional L2 networks forward three types of traffic that VPC suppresses entirely — collectively known as **BUM traffic**:

- **B**roadcast — frames sent to all hosts (e.g., ARP requests, DHCP discover, UDP broadcast). VPC has no broadcast domain; broadcast frames are silently dropped.
- **U**nknown unicast — frames addressed to a MAC the switch hasn't learned yet. A traditional switch floods these to all ports. VPC drops them — every MAC must be in the fabric's binding table (from VPC API) or the frame is rejected.
- **M**ulticast — frames sent to a group of hosts (e.g., IGMP, mDNS, multicast streaming). VPC does not deliver multicast between VSIs, even if the receiver has joined the group.

The suppression of all BUM traffic is the core reason L2 extension requires an overlay tunnel. On a traditional network, ARP broadcast discovers remote hosts, unknown unicast floods to find new MACs, and GARP (a form of broadcast) signals MAC mobility during migration. VPC eliminates all three mechanisms, so the Linux bridge and VXLAN tunnel must provide them.

### Why Each Workaround Is Needed

| Fabric Behavior | Consequence | Project Workaround |
|---|---|---|
| Drops unknown unicast (no BUM) | VXLAN frames with unknown inner MACs are rejected | WireGuard encryption makes VXLAN payload opaque to fabric |
| ARP proxy (no broadcast) | Fabric won't forward ARP for IPs it doesn't own | Bridge handles ARP locally; `neigh_suppress` caches responses |
| Validates source IP/MAC | Bridged frames with non-VSI source IP are dropped | IP spoofing enabled on VNI (`allow_ip_spoofing: true`) |
| VNI encapsulation inspects inner payload | Unencrypted VXLAN inner headers don't match fabric's known bindings | WireGuard makes payload opaque (encrypted UDP on port 51820) |
| No broadcast domain (no BUM) | Gratuitous ARP is not flooded by the fabric | GARP is handled by the Linux bridge, not the VPC fabric |
| **Same-subnet traffic is L2-switched** | TTL is not decremented, egress CRs never fire for destinations within the subnet CIDR | See "Same-Subnet Routing Limitation" below |

In short: the fabric sees WireGuard as ordinary encrypted UDP traffic between the L2 VPN VSI and the VMware endpoint. It has no visibility into the VXLAN frames inside, so none of its validation rules apply to the bridged traffic.

> **Note on "L3 only":** Empirical testing (see `docs/vpc-l2-behavior.md`) shows the fabric does NOT decrement TTL for intra-subnet traffic — it switches at L2 within a subnet. The fabric is "L3-like" in its control plane (proxy-ARP, no broadcast, source validation) but switches unicast IP/ARP traffic at L2. Non-IP ethertypes (raw L2 frames, 802.1Q tags) are dropped.

### Same-Subnet Routing Limitation (Critical)

VPC Subnet A (192.168.10.0/24) and VMware's workload segment share the same CIDR. This creates a hard routing limitation.

#### The Problem

When test-vsi-1 (192.168.10.4) tries to reach VMware VM-A (192.168.10.50), both IPs are in 192.168.10.0/24 — Subnet A's CIDR. VPC fabric sees .50 as a same-subnet destination and says "that's a local address, I'll deliver it myself." It never looks at the routing table where the egress CR would redirect to the L2 VPN VSI. Since no VSI on Subnet A actually has .50, VPC silently drops the packet.

**The VPC fabric decides how to handle a packet based on the destination IP, not the guest's routing table.** If the destination IP falls within the subnet's CIDR, VPC handles it at L2 (delivers locally or drops if no VSI has that IP). Egress custom routes are never consulted.

Every guest-side routing trick was tested — none matter because VPC makes the decision at the fabric level before the guest's routing table is consulted:

| Approach | Result |
|---|---|
| Egress CR `0.0.0.0/0 → L2 VPN VSI` on Subnet A | Does not fire for 192.168.10.x destinations — fabric handles same-subnet at L2 |
| Guest route `192.168.10.0/24 via 192.168.10.1` (force gateway) | Packet still dropped — fabric inspects dst IP, not guest routing table |
| Guest route `192.168.10.50/32 via 192.168.10.1` (/32 override) | Same result — fabric drops before routing table is consulted |
| Guest route `192.168.10.50/32 via 10.20.0.4` (cross-subnet next-hop) | Same result — fabric sees dst IP in subnet CIDR, handles at L2 |

**Consequence:** VPC Subnet A VSIs **cannot initiate traffic to VMware VMs** when both share 192.168.10.0/24. The outbound path (VPC Subnet A → VMware) is blocked by the fabric.

**What does work:**
- **L2 VPN VSI → VMware:** The L2 VPN VSI (Subnet B, 10.20.0.4) has 192.168.10.254/24 on br0. It can ARP for VMware VMs via vxlan0 and communicate directly. This is the working L2 extension.
- **VMware → VPC Subnet A (return path):** Traffic from VMware arrives at the L2 VPN VSI via vxlan0/br0. With `/32` routes for each Subnet A VSI pointing to the VPC gateway (10.20.0.1), the L2 VPN VSI IP-forwards return traffic to Subnet A via VPC cross-subnet routing. IP spoofing on the L2 VPN VSI's VNI allows this.
- **SSH to Subnet A VSIs:** Reachable by jumping through the L2 VPN VSI (`ssh -J ubuntu@10.20.0.4 ubuntu@192.168.10.4`), since the L2 VPN VSI has /32 routes to Subnet A IPs.

### /32 Return Route Architecture

The L2 VPN VSI's routing table uses longest-prefix match to handle both directions:

```
192.168.10.0/24 dev br0 proto kernel scope link src 192.168.10.254   # VMware (ARP via vxlan0)
192.168.10.4 via 10.20.0.1 dev br0                                   # test-vsi-1 → VPC gateway
192.168.10.5 via 10.20.0.1 dev br0                                   # test-vsi-2 → VPC gateway
192.168.10.8 via 10.20.0.1 dev br0                                   # l2test-vsi-1 → VPC gateway
```

- `.50` (VMware) → matches /24 only → br0 → ARP via vxlan0 → VMware tunnel
- `.4` (VPC Subnet A) → matches /32 → VPC gateway → cross-subnet → Subnet A

These /32 routes are **automated** — script 06 queries IBM Cloud API for all VSIs on Subnet A and adds routes. When a VM migrates from VMware to VPC, the migration process adds a /32 route for the new VSI IP.

### Secondary IP Approach (Tested — Does Not Work for Forwarding)

To work around the same-subnet limitation, we tested adding a second NIC on the L2 VPN VSI attached to Subnet A, with VMware VM IPs (.50, .60) as secondary reserved IPs on the VNI. The idea: VPC would proxy-ARP for .50, deliver traffic to the L2 VPN VSI's Subnet A NIC, and the kernel would IP-forward to VMware via the bridge.

#### What Works

VPC proxy-ARP works — test-vsi-1 sends an ARP for .50 and gets a valid MAC response (ens9's MAC). The fabric also **delivers the data packet to ens9** — tcpdump on ens9 shows ICMP echo requests arriving from test-vsi-1. Both proxy-ARP and packet delivery are based solely on the API reservation — guest IP configuration is not required for either.

#### What Fails

The **Linux kernel** drops the delivered packet because it has no local route for .50. From the kernel's perspective, the packet's destination IP is not "mine", so it's either discarded or forwarded (if `ip_forward=1`). The two failure modes:

**Without .50 configured on ens9:** The fabric delivers the packet to ens9 (confirmed via tcpdump), but the kernel has no local route for .50 and drops it. Ping shows 100% loss despite packets being visible on the NIC.

**With .50 configured on ens9:** The fabric delivers and the kernel accepts the packet as "my own IP" — the ping reply comes from the L2 VPN VSI itself, not from VMware VM-A. The packet never reaches the bridge or the tunnel.

#### Why Forwarding Cannot Work

Even with `ip_forward=1`, the kernel treats traffic to a locally-owned IP as local delivery, not forwarding. If we remove the local route (`ip route del local .50 table local`), the kernel would forward — but then it no longer has a local route, and the packet is dropped by the kernel before forwarding rules apply. An `ip rule` test confirmed this: moving the `local` table lookup from priority 0 to 100 (placing a forwarding rule at priority 50) caused the kernel to forward instead of accept locally — and the packets were no longer accepted.

The conclusion is an irreconcilable conflict at the **kernel level**, not the fabric level: the kernel must own the IP (local route) to accept delivery, but ownership prevents forwarding.

| Step | Result |
|---|---|
| VNI created on Subnet A, attached to L2 VPN VSI as ens9 | Works |
| Secondary IPs (.50, .60) bound to VNI via API | Works |
| VPC proxy-ARP responds for .50 with ens9's MAC | Works — test-vsi-1 gets ARP reply |
| VPC delivers data packets to ens9 (no IP on interface) | **Works** — packets arrive on ens9 (tcpdump confirms) |
| Kernel accepts packets for .50 (no IP configured) | **Fails** — kernel drops (no local route) |
| Add .50 as IP on ens9 inside guest | Fabric delivers, kernel accepts — but as "my IP" (not forwarded) |
| ip_forward=1 with local route for .50 | Kernel accepts locally, does not forward |
| Remove `local` route (`ip route del local .50 table local`) | Kernel drops — no local route to accept, can't forward without accepting |
| ip rule priority manipulation | Confirms kernel routing decision controls acceptance, not fabric |

**Root cause:** The fabric delivers based on API reservation alone — no hypervisor introspection, no guest-state detection. The earlier theory that "VPC refuses to deliver without guest IP configuration" was incorrect. What actually happens: the fabric always delivers to the VNI that owns the reserved IP, but the **kernel** drops packets for IPs it doesn't own. This was confirmed by the L2 behavior test suite (test 7c) which showed 2 ICMP packets arriving on ens3 via tcpdump for an API-reserved IP with no guest configuration.

The practical outcome is unchanged — secondary IPs cannot be used for forwarding — but the reason is kernel behavior, not fabric behavior.

### TEE+DROP: Workaround for Outbound Path (Partially Tested)

Since the fabric delivers to ens9 and iptables PREROUTING runs before the kernel's local delivery decision, we can use `iptables TEE+DROP` to redirect the packet to VMware before the kernel accepts it:

```bash
# On L2 VPN VSI — ens9 has .50/.60 as secondary IPs on the VNI
# TEE copies packet to VMware bridge IP (192.168.10.253) via br0/vxlan0
# DROP discards the local copy so kernel never accepts it
iptables -t mangle -A PREROUTING -i ens9 -d 192.168.10.50 -j TEE --gateway 192.168.10.253
iptables -t mangle -A PREROUTING -i ens9 -d 192.168.10.50 -j DROP
iptables -t mangle -A PREROUTING -i ens9 -d 192.168.10.60 -j TEE --gateway 192.168.10.253
iptables -t mangle -A PREROUTING -i ens9 -d 192.168.10.60 -j DROP
```

**Expected flow:**
1. test-vsi-1 sends to .50 → VPC proxy-ARPs (ens9 MAC) → fabric delivers to ens9
2. iptables PREROUTING: TEE copies packet to gateway 192.168.10.253 (VMware L2 VPN Host br0 IP)
3. TEE copy routes via `192.168.10.0/24 dev br0` → ARP resolves .253 on vxlan0 → copy goes to VMware
4. iptables DROP discards the original (kernel never accepts .50 locally)
5. VMware VM-A receives packet (src=.4, dst=.50), processes and replies
6. Reply (src=.50, dst=.4) → VMware bridge → vxlan0 → L2 VPN VSI → /32 route → VPC gateway → test-vsi-1

**Test results (partial — tunnel went down during testing):**
- Fabric delivers to ens9: **confirmed** (iptables counters: 6 packets, 504 bytes matched TEE+DROP)
- VPC does not detect/block iptables rules: **confirmed** (unlike ip rule changes which stopped delivery)
- TEE copy reaches VMware: **not yet confirmed** — VMware bridge ARP (.5) was not resolved, causing copies to exit via ens3 → VPC gateway → routing loop (TTL exceeded). Tunnel connectivity lost before fix could be applied.

**Prerequisites for completion:**
1. WireGuard tunnel must be healthy (VMware management 192.168.2.12 currently unreachable via TGW)
2. ARP for VMware bridge IP (192.168.10.253) must be resolved on br0 via vxlan0 BEFORE adding TEE rules
3. May need ebtables rule to prevent TEE copies from exiting ens3: `ebtables -A FORWARD -i ens9 -o ens3 -j DROP`

**Why this approach avoids VPC detection:**
The ip rule priority test proved VPC monitors the kernel's FIB/routing state. But iptables TEE+DROP operates in the **netfilter** layer, which is separate from the routing tables. VPC's hypervisor introspection does not appear to monitor netfilter rules — the iptables counters confirmed packets were delivered and processed even with TEE+DROP active.

---

## How It Works

The bridge on each side acts like a switch with two ports — the local NIC and the VXLAN tunnel (vxlan0). When a frame arrives on one port, the bridge learns the source MAC and forwards to the correct port based on the destination MAC.

### Normal Traffic — Outbound (L2 VPN VSI → VMware)

Due to the same-subnet routing limitation (see above), VPC Subnet A VSIs cannot directly reach VMware VMs through VPC routing. All traffic to/from VMware passes through the **L2 VPN VSI** (192.168.10.254 on br0), which acts as the gateway between VPC and VMware.

1. **L2 VPN VSI** sends a packet to a VMware VM (e.g., 192.168.10.50)
2. Kernel route: `192.168.10.0/24 dev br0` → ARP for .50 on br0
3. ARP floods to vxlan0 → VMware VM responds with its MAC
4. Bridge FDB learns MAC on vxlan0 port → **VXLAN-encapsulates** → WireGuard encrypts → sends via TGW to VMware
5. VMware-side WireGuard decrypts → VXLAN decaps → bridge sees MAC on ens192 → **forwards locally** to the VM

### Normal Traffic — Return (VMware → VPC Subnet A)

1. **VMware VM** sends a reply to a VPC Subnet A IP (e.g., 192.168.10.4)
2. VMware bridge: dst MAC = L2 VPN VSI's br0 MAC (learned from outbound) → sends via vxlan0
3. VPC L2 VPN VSI receives on vxlan0 → br0 → kernel (dst MAC = own MAC)
4. Kernel IP forwards: `/32` route for .4 → via VPC gateway (10.20.0.1)
5. VPC routes cross-subnet from Subnet B → Subnet A → **delivered to test-vsi-1**

### ARP Suppression (the scaling trick)

Without suppression, every ARP broadcast floods across the tunnel. With hundreds of VMs, that's a lot of noise. With `neigh_suppress on`, the bridge **caches ARP answers** it has seen. Next time someone ARPs for the same IP, the bridge answers locally — the request never crosses the tunnel.

### Migration

1. **Power off** VM-A on VMware
2. **Provision** a new VPC VSI with the same IP
3. New VSI sends a **gratuitous ARP** (GARP)
4. The bridge learns the MAC is now on eth (local), not vxlan0 (tunnel)
5. Traffic to that IP **stays local in VPC** — no tunnel needed anymore

No route changes, no BGP, no manual configuration. The bridge just follows the MAC.

### Transit Gateway Prefix Filters

Both the VPC (Subnet A: 192.168.10.0/24) and VMware (VLAN: 192.168.10.0/24) advertise the same prefix. Without filtering, the TGW would see a routing conflict. To resolve this:

| TGW Connection | Default Filter | Explicit Permits |
|---|---|---|
| `l2ext-vpc` (VPC) | **deny** | 10.20.0.0/24 only (transit subnet for VXLAN underlay) |
| VMware/classic + GRE edges | permit | all (includes 192.168.10.0/24) |

The VPC connection denies all prefixes by default, then permits only Subnet B (10.20.0.0/24). This means:
- The TGW sees 192.168.10.0/24 **only from VMware** — no conflict
- The TGW sees 10.20.0.0/24 from VPC — the VXLAN tunnel underlay routes correctly
- All L2 forwarding between the overlapping subnets is handled by the VXLAN bridge, not TGW routing

The WireGuard outer transport uses 192.168.2.12 (transport segment on ens192) as the VMware endpoint — this avoids the overlapping 192.168.10.0/24 prefix. The transport segment (192.168.2.0/24) is on a dedicated distributed-only T1 (`l2ext-t1`) and is advertised via the TGW, reachable from VPC Subnet B. VXLAN runs inside WireGuard using tunnel IPs (172.16.255.1 ↔ 172.16.255.2), not directly over the underlay.

---

## Architecture

```
VPC (eu-de)                                  VMware On-Premises
─────────────────────────────────            ──────────────────────────────
Subnet A  192.168.10.0/24                    Workload Segment  192.168.10.0/24
  test-vsi-1  192.168.10.4 (VPC-assigned)       VM-A  192.168.10.50
  test-vsi-2  192.168.10.5 (VPC-assigned)       VM-B  192.168.10.60
  Egress CR 0.0.0.0/0 → L2 VPN VSI
                                             L2 VPN Host (Ubuntu, 2 NICs)
Subnet B  10.20.0.0/24 (transit)               ens192: 192.168.2.12 (transport) │
  L2 VPN VSI                                   ens224: workload segment ──┐
  ens3 (10.20.0.x) ─┐                                                    br0
                     br0 (neigh_suppress)                           vxlan0 ─┘
  vxlan0 ────────────┘                           vxlan0 ─┘
       │                                              │
       └── VXLAN VNI 100 (172.16.255.1 ↔ 172.16.255.2) ──┘
              │                                    │
            wg0 ══════ WireGuard (encrypted) ════ wg0
         10.20.0.x ──────── TGW ──────── 192.168.2.12
                          (port 51820)

Transport segment 192.168.2.0/24 — carries WireGuard tunnel, non-overlapping, routes via TGW
NSX MAC discovery profile required on workload segment (mac_learning + unknown_unicast_flooding)
```


## VPC Prerequisites — IBM Cloud CLI

### Install and configure CLI

```bash
# Install IBM Cloud CLI
curl -fsSL https://clis.cloud.ibm.com/install/linux | sh

# Install VPC infrastructure plugin
ibmcloud plugin install vpc-infrastructure

# Login
ibmcloud login --sso
ibmcloud target -r eu-de -g <resource-group>
```

### Provision the L2 VPN VSI

```bash
# List available images (use Ubuntu 22.04)
ibmcloud is images --visibility public | grep ubuntu

# List profiles
ibmcloud is instance-profiles | grep cx2

# Create the L2 VPN VSI in Subnet B
ibmcloud is instance-create l2vpn-vsi \
  <vpc-id> \
  eu-de-1 \
  cx2-2x4 \
  <subnet-b-id> \
  --image <ubuntu-22-image-id> \
  --keys <ssh-key-id> \
  --name l2vpn-vsi

# Get the instance ID
ibmcloud is instances | grep l2vpn-vsi
```

### Enable IP spoofing on the L2 VPN VSI NI

**This is the most critical step. Without it VPC drops all forwarded packets.**

```bash
# Get NIC ID
ibmcloud is instance-network-interfaces <instance-id>

# Enable IP spoofing
ibmcloud is instance-network-interface-update <instance-id> <nic-id> \
  --allow-ip-spoofing true
```

### Assign a Floating IP (needed for VMware-side tunnel initiation)

```bash
# Reserve a floating IP
ibmcloud is floating-ip-reserve l2vpn-fip --zone eu-de-1

# Associate with the L2 VPN VSI NI
ibmcloud is instance-network-interface-floating-ip-add \
  <instance-id> <nic-id> <floating-ip-id>

# Confirm
ibmcloud is instance-network-interface-floating-ips <instance-id> <nic-id>
```

### Configure Security Groups

```bash
# Get security group ID attached to L2 VPN VSI
ibmcloud is instance-network-interface <instance-id> <nic-id>

# Allow WireGuard (UDP 51820) inbound from VMware L2 VPN Host
ibmcloud is security-group-rule-add <sg-id> inbound \
  --protocol udp --port-min 51820 --port-max 51820 \
  --remote <vmware-l2vpn-host-ip>/32

# Allow ICMP inbound (for testing)
ibmcloud is security-group-rule-add <sg-id> inbound \
  --protocol icmp \
  --remote 0.0.0.0/0

# Allow all TCP/UDP within VPC CIDR
ibmcloud is security-group-rule-add <sg-id> inbound \
  --protocol tcp \
  --remote <vpc-cidr>

ibmcloud is security-group-rule-add <sg-id> inbound \
  --protocol udp \
  --remote <vpc-cidr>

# List rules to verify
ibmcloud is security-group-rules <sg-id>
```

### Create Egress Custom Routes on Subnet A

```bash
# Get the routing table ID for Subnet A
ibmcloud is vpc-routing-tables <vpc-id>

# Create egress custom route — default route via L2 VPN VSI
ibmcloud is vpc-routing-table-route-create <vpc-id> <routing-table-id> \
  eu-de-1 \
  0.0.0.0/0 \
  --next-hop <l2vpn-vsi-private-ip> \
  --name egress-via-l2vpn \
  --action deliver

# List routes to confirm
ibmcloud is vpc-routing-table-routes <vpc-id> <routing-table-id>
```

### Inject /32 Host Routes During Migration

```bash
# When a VM migrates from on-prem to VPC — add /32 pointing to new VSI
ibmcloud is vpc-routing-table-route-create <vpc-id> <routing-table-id> \
  eu-de-1 \
  192.168.10.50/32 \
  --next-hop <new-vpc-vsi-ip> \
  --name migrated-vm-a \
  --action deliver

# When on-prem route is no longer needed — delete tunnel route
ibmcloud is vpc-routing-table-route-delete <vpc-id> <routing-table-id> <route-id>

# List all routes
ibmcloud is vpc-routing-table-routes <vpc-id> <routing-table-id>
```

---

## Stage 1 — Tunnel Setup

### VPC Side (L2 VPN VSI)

```bash
# Install tools
apt-get update && apt-get install -y net-tools tcpdump arping bridge-utils wireguard-tools

# Step 1: WireGuard tunnel
wg genkey | tee /etc/wireguard/private.key | wg pubkey > /etc/wireguard/public.key
chmod 600 /etc/wireguard/private.key

ip link add wg0 type wireguard
wg set wg0 listen-port 51820 private-key /etc/wireguard/private.key
ip addr add 172.16.255.1/30 dev wg0
ip link set wg0 up

# Step 2: VXLAN over WireGuard IPs (not underlay IPs)
ip link add vxlan0 type vxlan id 100 \
  remote 172.16.255.2 \
  local 172.16.255.1 \
  dstport 4789
ip link set vxlan0 mtu 1350

# Step 3: Bridge ens3 + vxlan0
VNI_MAC=$(cat /sys/class/net/ens3/address)
ip link add br0 type bridge
ip link set br0 address $VNI_MAC    # br0 MAC must match VNI MAC or VPC drops frames
ip link set vxlan0 master br0
ip link set ens3 master br0
bridge link set dev vxlan0 neigh_suppress on
ip link set vxlan0 up
ip link set br0 up

# Move IP from ens3 to br0
ip addr flush dev ens3
ip addr add <vpc-vsi-private-ip>/24 dev br0
ip route add default via <subnet-b-gateway> dev br0
```

### VMware Side (L2 VPN Host)

```bash
# Install tools
apt-get update && apt-get install -y net-tools tcpdump arping bridge-utils wireguard-tools

# Step 1: WireGuard tunnel
wg genkey | tee /etc/wireguard/private.key | wg pubkey > /etc/wireguard/public.key
chmod 600 /etc/wireguard/private.key

ip link add wg0 type wireguard
wg set wg0 listen-port 51820 private-key /etc/wireguard/private.key
ip addr add 172.16.255.2/30 dev wg0
ip link set wg0 up

wg set wg0 peer <vpc-pubkey> endpoint <vpc-vsi-private-ip>:51820 \
  allowed-ips 172.16.255.1/32,192.168.10.0/24,10.20.0.0/24 \
  persistent-keepalive 25

# Step 2: VXLAN over WireGuard IPs
ip link add vxlan0 type vxlan id 100 \
  remote 172.16.255.1 \
  local 172.16.255.2 \
  dstport 4789
ip link set vxlan0 mtu 1350

# Step 3: Bridge ens224 (workload) + vxlan0
IFACE_MAC=$(cat /sys/class/net/ens224/address)
ip link add br0 type bridge
ip link set br0 address $IFACE_MAC   # br0 MAC must match ens224 MAC or NSX drops frames
ip link set vxlan0 master br0
ip link set ens224 master br0
bridge link set dev vxlan0 neigh_suppress on
ip link set vxlan0 up
ip link set br0 up

# Move IP from ens224 to br0
ip addr flush dev ens224
ip addr add 192.168.10.253/24 dev br0
ip route add default via 192.168.10.1 dev br0
```

### Test Tunnel

```bash
# Test WireGuard tunnel first
ping -c 4 172.16.255.2   # from VPC
ping -c 4 172.16.255.1   # from VMware

# Then test bridge connectivity
ping -c 4 192.168.10.253   # from VPC (via bridge)

# Capture VXLAN traffic
tcpdump -i vxlan0 -n
```

---

## Stage 2 — Bridge FDB Verification

```bash
# Verify bridge is up and forwarding
bridge link show
ip link show br0
ip link show vxlan0

# Check FDB entries
bridge fdb show dev vxlan0

# Trigger MAC learning
ping -c 4 <remote-vm-ip>

# Verify FDB learned entries
bridge fdb show dev vxlan0 | grep -v permanent
```

---

## Stage 3 — Verify ARP Suppression

```bash
# On Test VSI — flush ARP cache and watch
ip neigh flush all
tcpdump -i vxlan0 arp &
ping -c 1 192.168.10.50

# Expected: ARP reply received but NO ARP packets on vxlan0 (bridge answers locally)
# Check bridge neighbor cache
bridge neigh show dev vxlan0
```

**Pass criteria:** ARP reply received by test VSI, but no ARP traffic crosses vxlan0 (bridge answers from neighbor cache).

---

## Stage 4 — End-to-End Ping

```bash
# VPC → on-prem
ping -c 10 192.168.10.50

# On-prem → VPC
ping -c 10 192.168.10.10

# Capture on L2 VPN VSI to confirm forwarding
tcpdump -i eth0 host 192.168.10.10 &
tcpdump -i vxlan0 host 192.168.10.50 &
ping -c 10 192.168.10.50
```

**Pass criteria:** Packets arrive on `eth0`, are forwarded out `vxlan0` — confirming the MAC decision engine is working.

---

## Stage 5 — VXLAN/Bridge Health Check

```bash
# Check VXLAN interface stats
ip -s link show vxlan0

# Check bridge FDB entries and health
bridge fdb show
bridge link show

# Verify neigh_suppress
bridge link show dev vxlan0 | grep neigh_suppress

# Check bridge port count
bridge link show | wc -l
```

---

## Stage 6 — Simulate VM Migration

This validates that when a VM moves from VMware to VPC, traffic follows it with no IP change. Includes iperf3 bandwidth comparison (tunnel vs local).

```bash
# Step 1: Baseline — ping VMware VMs to confirm reachability
ping -c 4 192.168.10.50   # VM-A
ping -c 4 192.168.10.60   # VM-B

# Step 1b: Pre-migration iperf3 (traffic crosses VXLAN-over-WireGuard tunnel)
# Server on VMware L2 VPN Host (192.168.10.253), client on test-vsi-1
iperf3 -s -B 192.168.10.253 -D -1   # on VMware side
iperf3 -c 192.168.10.253 -t 10 -J   # from test-vsi-1

# Step 2: Power off VMware VM-A via vCenter API
# MAC ages out of VMware-side bridge FDB

# Step 3: Provision migrated VSI with same IP (192.168.10.50)
# Send gratuitous ARP to update bridge FDB
arping -c 3 -A -I ens3 192.168.10.50

# Step 4: Confirm traffic now reaches VPC VSI not VMware VM
ping -c 5 192.168.10.50

# Step 4b: Post-migration iperf3 (traffic stays local in VPC)
# Server on migrated VSI (192.168.10.50), client on test-vsi-1
iperf3 -s -B 192.168.10.50 -D -1   # on migrated VSI
iperf3 -c 192.168.10.50 -t 10 -J   # from test-vsi-1

# Step 4c: Compare pre/post bandwidth — expect significant improvement
```

**Pass criteria:** Post-migration bandwidth is significantly higher than pre-migration (tunnel overhead eliminated). Typical: tunnel ~200-400 Mbps, VPC local ~2-5 Gbps depending on VSI profile.

---

## VMware / NSX Commands

### vSphere PowerCLI — VM Network Verification

```powershell
# Connect to vCenter
Connect-VIServer -Server <vcenter-fqdn> -Credential (Get-Credential)

# List VMs and their network adapters
Get-VM | Get-NetworkAdapter | Select VM, NetworkName, MacAddress, ConnectionState

# Get VM IP addresses (from VMware Tools)
Get-VM | Select Name, @{N="IPs";E={$_.Guest.IPAddress}}

# Find VMs on a specific portgroup
Get-VM | Get-NetworkAdapter | Where-Object { $_.NetworkName -eq "VM-Network-192.168.10" }

# Check VM NIC MAC addresses for the ARP table
Get-VM -Name "vm-a" | Get-NetworkAdapter | Select MacAddress
```

### vSphere PowerCLI — Portgroup and vSwitch

```powershell
# List all portgroups
Get-VirtualPortGroup | Select Name, VLanId, VirtualSwitch

# Get vSwitch details
Get-VirtualSwitch | Select Name, Mtu, Nic

# Check portgroup VLAN — confirm VLAN matches expected stretch VLAN
Get-VirtualPortGroup -Name "192.168.10-PG" | Select Name, VLanId

# List VMkernel adapters (for routing verification)
Get-VMHostNetworkAdapter -VMKernel | Select Name, IP, SubnetMask, MTU
```

### vSphere PowerCLI — Guest ARP/Route Verification via VMware Tools

```powershell
# Run command inside guest (requires VMware Tools + credentials)
$cred = Get-Credential
Invoke-VMScript -VM "vm-a" -ScriptText "arp -n" -GuestCredential $cred
Invoke-VMScript -VM "vm-a" -ScriptText "ip route show" -GuestCredential $cred
Invoke-VMScript -VM "vm-a" -ScriptText "ping -c 4 192.168.10.10" -GuestCredential $cred
```

### NSX-T — Segment and Gateway Verification (API)

```powershell
# Set NSX Manager credentials
$nsxMgr = "https://<nsx-manager-ip>"
$headers = @{
    "Authorization" = "Basic " + [Convert]::ToBase64String(
        [Text.Encoding]::ASCII.GetBytes("<user>:<password>"))
    "Content-Type" = "application/json"
}

# List all segments
$segments = Invoke-RestMethod -Uri "$nsxMgr/api/v1/logical-switches" `
    -Headers $headers -Method GET
$segments.results | Select display_name, vni, transport_zone_id

# Get segment ports (find VM attachment points)
Invoke-RestMethod -Uri "$nsxMgr/api/v1/logical-ports" `
    -Headers $headers -Method GET | Select-Object -ExpandProperty results |
    Select display_name, logical_switch_id, admin_state

# Get ARP table from NSX logical router
Invoke-RestMethod -Uri "$nsxMgr/api/v1/logical-routers/<lr-id>/routing/arp-table" `
    -Headers $headers -Method GET | Select-Object -ExpandProperty results

# Get routing table from NSX T0/T1
Invoke-RestMethod -Uri "$nsxMgr/api/v1/logical-routers/<lr-id>/routing/forwarding-table" `
    -Headers $headers -Method GET | Select-Object -ExpandProperty results |
    Select network, next_hop, route_type
```

### NSX-T — ARP and MAC Table via CLI (on NSX Edge)

```bash
# SSH to NSX Edge node
# Get ARP table for a logical router
get logical-router <lr-uuid> arp

# Get MAC table
get logical-switch <ls-uuid> mac-table

# Get forwarding table
get logical-router <lr-uuid> forwarding-table

# Check BFD sessions (tunnel health)
get logical-router <lr-uuid> bfd-sessions
```

### ESXi Host — ARP and Route on VMkernel

```bash
# SSH to ESXi host
esxcli network ip neighbor list
esxcli network ip route ipv4 list
esxcli network vswitch standard list
esxcli network vswitch standard portgroup list

# Check MAC table on vSwitch
net-stats -l | grep <portgroup-name>

# Verify MTU
esxcli network ip interface list | grep -E "Name|MTU"
```

---

## Instrumentation Summary

| What to Check | Tool | Where to Run |
|---|---|---|
| WireGuard tunnel | `wg show wg0` / `ping 172.16.255.x` | Both gateways |
| Tunnel health | `ping <remote-bridge-ip>` | Both gateways |
| ARP suppression | `bridge neigh show dev vxlan0` | Both gateways |
| Tunnel forwarding | `tcpdump -i vxlan0` | Both gateways |
| End-to-end latency | `ping -i 0.2 -c 100` | Test VSI / Test VM |
| MAC seen by hosts | `arp -n` | Test VSI / Test VM |
| Bridge health | `bridge link show dev vxlan0` | Both gateways |
| FDB entries | `bridge fdb show dev vxlan0` | Both gateways |
| VPC custom routes | `ibmcloud is vpc-routing-table-routes` | CLI |
| IP spoofing enabled | `ibmcloud is instance-network-interface` | CLI |
| SG rules | `ibmcloud is security-group-rules <sg-id>` | CLI |
| VM MACs | `Get-VM \| Get-NetworkAdapter` | PowerCLI |
| NSX ARP table | `get logical-router <lr> arp` | NSX Edge CLI |
| NSX forwarding | NSX API `/routing/forwarding-table` | REST API |

---

## Common Failure Points

| Symptom | Likely Cause | Fix |
|---|---|---|
| Ping fails, no ARP reply | Bridge not forwarding or interface not attached to br0 | `ip link set ens3 master br0 && ip link set br0 up` |
| Subnet A VSI can't ping VMware VM | **VPC same-subnet limitation** — fabric handles 192.168.10.x at L2, egress CR never fires | Cannot be fixed with routing. Use L2 VPN VSI (192.168.10.254) as the gateway for VMware traffic |
| Return traffic (VMware → Subnet A) fails | Missing /32 route on L2 VPN VSI, or L2 VPN VSI has 192.168.10.0/24 dev br0 without /32 overrides | Add `/32` routes for each Subnet A VSI via VPC gateway: `ip route add 192.168.10.4/32 via 10.20.0.1` |
| L2 VPN VSI can't ARP for VMware VMs | Overlay IP on br0 is /32 instead of /24 — kernel has no source IP for ARP | Must use `/24` address: `ip addr add 192.168.10.254/24 dev br0`. The /32 return routes override the connected /24 route for VPC IPs |
| WireGuard tunnel ping fails | SG blocking UDP 51820 | Add SG rule for UDP 51820 from remote IP |
| VXLAN over WireGuard not working | WireGuard tunnel not up, or VXLAN endpoints not using WG IPs | Verify `wg show` on both sides; VXLAN must use 172.16.255.x not underlay IPs |
| Forwarded packets dropped by VPC | IP spoofing disabled on L2 VPN VSI NI | `ibmcloud is instance-network-interface-update ... --allow-ip-spoofing true` |
| Bridge not forwarding | neigh_suppress not enabled or port not attached | `bridge link set dev vxlan0 neigh_suppress on` |
| Migration: traffic still going on-prem | Stale bridge FDB entry, no GARP sent | Send GARP with `arping -A`, wait for FDB age-out |
| MTU issues | VXLAN + WireGuard overhead not accounted for | Set MTU 1350 on vxlan0 (1500 - 50 VXLAN - ~100 WireGuard/UDP/IP) |
| NSX drops unknown MACs | MAC discovery profile not configured | Enable `mac_learning_enabled` + `unknown_unicast_flooding_enabled` on workload segment |

---

## MTU Reference

| Encapsulation | Overhead | Recommended Inner MTU |
|---|---|---|
| VXLAN over WireGuard | 50 (VXLAN) + 60 (WireGuard) + 40 (UDP/IP) = ~150 bytes | 1350 |

```bash
# Set tunnel MTU (accounts for both VXLAN and WireGuard overhead)
ip link set vxlan0 mtu 1350

# Test MTU path
ping -M do -s 1322 -c 4 192.168.10.50
# 1322 + 8 (ICMP) + 20 (IP) = 1350 — matches VXLAN MTU
```

---

## References

- IBM Cloud VPC Custom Routes: https://cloud.ibm.com/docs/vpc?topic=vpc-create-vpc-route
- IBM Cloud VPC IP Spoofing: https://cloud.ibm.com/docs/vpc?topic=vpc-ip-spoofing-about
- NSX-T API Reference: https://developer.vmware.com/apis/nsx-t
- VMware PowerCLI Reference: https://developer.vmware.com/docs/powercli
- IBM Cloud VPC Networking Concepts: https://cloud.ibm.com/docs/vpc?topic=vpc-about-networking-for-vpc
- IBM Cloud VPC Network Flows: https://cloud.ibm.com/docs/vpc-journey?topic=vpc-journey-vpc-network-flows
- Building a vendor-agnostic flow-based SDN for IBM Cloud: https://developer.ibm.com/articles/awb-building-vendor-agnostic-flow-based-sdn-ibm-cloud/