# How the VPC fabric shapes the stretched network design

How the IBM Cloud VPC fabric handles ARP, broadcast and same-subnet traffic, and why each part of the stretched network design is needed.

![Diagram: test-vsi-1 sends an ARP request and a packet for 192.168.10.50. The VPC fabric answers and delivers the packet to the L2 VPN VSI network interface that owns the address. TEE and DROP rules copy the packet to br0 and vxlan0, which carry it through the tunnel to VM-A on VMware.](images/design-vpc-fabric.drawio.svg)

[Download the diagram](images/design-vpc-fabric.drawio.svg) to edit it in draw.io. Bold names are the path of one packet to a VMware VM. The numbers match the key in the diagram: 1 is the sender, 2 is the VNI that owns the address and 3 is the bridge that copies the packet into the tunnel.

## Terms used in this page

- **VNI (virtual network interface):** the VPC object that holds a network interface with its IP and MAC addresses.
- **Proxy-ARP:** the fabric answers an ARP request itself instead of broadcasting it.
- **TEE and DROP:** Linux firewall actions that copy a packet to another interface and discard the original.
- **Reserved IP:** an address that the VPC API assigns to a VNI.
- **Egress custom route:** a VPC route that sends outbound traffic from a subnet to a chosen next hop.

IBM Cloud VPC is **not a traditional Layer 2 network**. It is a software-defined overlay that behaves as a **controlled, validated unicast L2 switch** — it switches intra-subnet traffic without TTL decrement (L2), but uses proxy-ARP, suppresses broadcast/multicast, validates source IP/MAC, and drops non-IP ethertypes (L3-like control plane). Understanding how the fabric works explains why every workaround in this project is necessary.

## The Fabric Architecture

The VPC fabric provides an **"implicit router function"** that isolates each VPC using a **Virtual Routing Function (VRF)**. There is no publicly named SDN controller — IBM describes it as a managed fabric service built on vendor-agnostic programmable SmartNICs with flow-based exact-match rules offloaded to hardware.

**Encapsulation:** Within a zone, the fabric tags every packet with a **Virtual Network Identifier (VNI)** on ingress and strips it on egress. For inter-zone traffic, the implicit router removes the VNI and forwards via **MPLS VPN** across the cloud backbone.

**Reserved addresses:** Every subnet reserves 5 addresses — `.0` (network), `.1` (fabric-owned gateway), `.2` and `.3` (IBM reserved), and the broadcast address — reflecting the fabric's centralized L3 control.

## How ARP Works in VPC — Proxy-ARP

On a traditional L2 network, ARP is broadcast: a host sends "who has IP X?" to every device on the segment, and the owner of X replies with its MAC address. In VPC there is **no broadcast domain** — ARP requests are never flooded. Instead, the fabric uses **proxy-ARP**: it intercepts ARP requests and answers them itself, using IP-to-MAC bindings it maintains from the VPC API (reserved IPs, VNI attachments).

When a VSI sends an ARP request:

1. The fabric **intercepts** the ARP request at the virtual switch
2. It looks up the target IP in its binding table (populated from VPC API reservations)
3. It **responds on behalf of the target** with the correct MAC address — this is proxy-ARP
4. The ARP request is **never forwarded** to the target VSI or any other instance

From the VSI's perspective ARP "works" — it sends a request and gets a reply — but the reply comes from the **fabric itself**, not from the destination instance's NIC. The reply contains the target's real MAC address (not a synthetic one), and arrives in sub-millisecond time (0.2–0.3 ms measured) since no network round-trip is needed.

**Consequence:** Only IPs that are registered in the VPC API (primary IPs, reserved secondary IPs) get proxy-ARP entries. If a guest configures an IP that isn't API-registered, no other VSI can resolve it via ARP — the fabric has no binding for it and silently drops the ARP request.

## Packet Flow Types

The fabric handles six distinct packet flow types:

| Flow | Path |
|---|---|
| Intra-subnet, same hypervisor | Switched locally |
| Intra-subnet, different hypervisor | VNI encapsulated across zone fabric |
| Inter-subnet, same zone | Implicit router strips/adds VNI |
| Inter-subnet, different zone | MPLS VPN across backbone |
| To IBM services (IaaS/CSE) | NAT to service endpoints |
| To internet | Public Gateway (SNAT) or Floating IP (DNAT) |

## No BUM Traffic

Traditional L2 networks forward three types of traffic that VPC suppresses entirely — collectively known as **BUM traffic**:

- **B**roadcast — frames sent to all hosts (e.g., ARP requests, DHCP discover, UDP broadcast). VPC has no broadcast domain; broadcast frames are silently dropped.
- **U**nknown unicast — frames addressed to a MAC the switch hasn't learned yet. A traditional switch floods these to all ports. VPC drops them — every MAC must be in the fabric's binding table (from VPC API) or the frame is rejected.
- **M**ulticast — frames sent to a group of hosts (e.g., IGMP, mDNS, multicast streaming). VPC does not deliver multicast between VSIs, even if the receiver has joined the group.

The suppression of all BUM traffic is why this is a **unicast stretched network**, not a full L2 extension. On a traditional L2 network, ARP broadcast discovers remote hosts, unknown unicast floods to find new MACs, and GARP (a form of broadcast) signals MAC mobility during migration. VPC eliminates all three mechanisms, so the Linux bridge and VXLAN tunnel must provide unicast equivalents.

## Why Each Workaround Is Needed

| Fabric Behavior | Consequence | Project Workaround |
|---|---|---|
| Drops unknown unicast (no BUM) | Frames with unrecognised MACs are dropped | WireGuard encryption makes VXLAN payload opaque to fabric |
| ARP proxy (no broadcast) | Fabric won't forward ARP for IPs it doesn't own | Bridge handles ARP locally; `neigh_suppress` caches responses |
| Validates source IP/MAC | Bridged frames with non-VSI source IP/MAC are dropped | IP spoofing enabled on VNI (`allow_ip_spoofing: true`) + WireGuard hides bridged frames |
| No broadcast domain (no BUM) | Gratuitous ARP is not flooded by the fabric | GARP is handled by the Linux bridge, not the VPC fabric |
| **Same-subnet traffic is L2-switched** | TTL is not decremented, egress CRs never fire for destinations within the subnet CIDR | See "Same-subnet routing limitation" in this page |

In short: WireGuard encrypts the VXLAN traffic so the fabric sees ordinary UDP between the L2 VPN VSI and the VMware endpoint. The source MAC/IP validation and unknown unicast rules don't apply to the bridged frames inside.

> **Note on "L3 only":** Empirical testing (see `docs/vpc-l2-behavior.md`) shows the fabric does NOT decrement TTL for intra-subnet traffic — it switches at L2 within a subnet. The fabric is "L3-like" in its control plane (proxy-ARP, no broadcast, source validation) but switches unicast IP/ARP traffic at L2. Non-IP ethertypes (raw L2 frames, 802.1Q tags) are dropped.

## Why All Traffic Routes Through the L2 VPN VSI

VPC Subnet A (192.168.10.0/24) and VMware's workload segment share the same CIDR. This means Subnet A VSIs cannot reach VMware VMs directly through VPC routing — instead, all traffic flows through the L2 VPN VSI, which is the intended architecture.

### VPC Fabric Behavior

When test-vsi-1 (192.168.10.5) sends a packet to 192.168.10.50, VPC fabric sees `.50` as a same-subnet destination and handles it at L2 — it never consults the routing table or egress custom routes. Since no VSI on Subnet A owns `.50`, VPC drops the packet. This is by design: **the VPC fabric decides how to handle a packet based on the destination IP, not the guest's routing table.** If the destination falls within the subnet's CIDR, VPC handles it at L2.

This was verified by testing every guest-side routing approach — none bypass the fabric:

| Approach | Result |
|---|---|
| Egress CR `0.0.0.0/0 → L2 VPN VSI` on Subnet A | Does not fire for 192.168.10.x destinations — fabric handles same-subnet at L2 |
| Guest route `192.168.10.0/24 via 192.168.10.1` (force gateway) | Packet still dropped — fabric inspects dst IP, not guest routing table |
| Guest route `192.168.10.50/32 via 192.168.10.1` (/32 override) | Same result — fabric drops before routing table is consulted |
| Guest route `192.168.10.50/32 via 192.168.20.4` (cross-subnet next-hop) | Same result — fabric sees dst IP in subnet CIDR, handles at L2 |

This fabric behavior is what makes the L2 VPN VSI essential — it sits on **Subnet B** (192.168.20.0/24), so its traffic to 192.168.10.x is cross-subnet and routes normally through br0/vxlan0 to VMware.

### Traffic Paths

- **VPC → VMware VMs:** Subnet A VSIs reach VMware VMs via TEE+DROP on ens9. VPC delivers to ens9 (reserved IP match), iptables copies to VMware bridge via br0/vxlan0.
- **VMware VMs → VPC:** Traffic from VMware arrives via vxlan0/br0. Proxy ARP on br0 responds (routes to VSI IPs via ens9). `/32 dev ens9` routes forward replies to VPC fabric.
- **VPC → Internet:** VPC custom route delivers to ens3/br0. Default route `via .253` sends through tunnel to VMware T1/T0.
- **Internet → VPC:** Replies arrive via tunnel on br0. Policy routing (fwmark 200) sends them via Subnet B gateway (symmetric with request path) to avoid VPC TCP conntrack issues.
- **SSH to Subnet A VSIs:** Reachable by jumping through the L2 VPN VSI (`ssh -J ubuntu@192.168.20.4 ubuntu@192.168.10.5`), since the L2 VPN VSI has /32 routes to Subnet A IPs.

## /32 Return Route Architecture

The L2 VPN VSI's routing table uses longest-prefix match to handle both directions:

```
default via 192.168.10.253 dev br0                                       # internet → VMware T1/T0
10.0.0.0/8 via 192.168.20.1 dev br0                                     # management (TGW, classic)
161.26.0.0/16 via 192.168.20.1 dev br0                                  # IBM Cloud services/DNS
166.8.0.0/14 via 192.168.20.1 dev br0                                   # IBM Cloud services
169.254.169.254 via 192.168.20.1 dev br0                                # metadata service
192.168.10.0/24 dev br0 proto kernel scope link src 192.168.10.254      # VMware (ARP via vxlan0)
192.168.10.5 dev ens9                                                    # test-vsi-1 → VPC via ens9
192.168.10.6 dev ens9                                                    # test-vsi-2 → VPC via ens9
```

- `.50` (VMware) → matches /24 only → br0 → ARP via vxlan0 → VMware tunnel
- `.5` (VPC Subnet A) → matches /32 → ens9 → VPC fabric → Subnet A
- `1.1.1.1` (internet) → matches default → .253 (VMware bridge) → br0 → vxlan0 → VMware → T1 → T0

The `/32 dev ens9` routes serve **two purposes**:
1. **Return routing:** VMware VM replies (src in 192.168.10.0/24) are forwarded to VPC via ens9
2. **Proxy ARP:** Linux proxy ARP on br0 only responds when the route points to a **different** interface. Since the /32 routes point to ens9 (not br0), the kernel responds to VMware-side ARPs for VPC VSI IPs.

### Policy Routing for Internet Replies

Internet replies (e.g., from 1.1.1.1) arrive on br0 via the tunnel and need to reach the test VSI on Subnet A. These **cannot** use the ens9 /32 routes because VPC's infrastructure-level TCP connection tracking requires symmetric paths — the request arrived via ens3/Subnet B, so the reply must return via ens3/Subnet B. ICMP works either way, but TCP is dropped by VPC if the return path differs from the request path.

The solution uses iptables marks and a policy routing table:

```bash
# Mark internet replies: non-local source, local destination
iptables -t mangle -A PREROUTING -i br0 ! -s 192.168.10.0/24 -d 192.168.10.0/24 -j MARK --set-mark 200

# Route marked packets via Subnet B gateway (symmetric with request path)
ip rule add fwmark 200 table 200 priority 100
ip route add default via 192.168.20.1 dev br0 table 200
```

Traffic classification:
- **Internet reply** (src=1.1.1.1, dst=.5): marked → table 200 → Subnet B gateway → VPC inter-subnet → test VSI
- **VMware VM reply** (src=.50, dst=.5): NOT marked → main table → /32 dev ens9 → VPC fabric → test VSI

IP spoofing must be enabled on the primary VNI (ens3, Subnet B) and **all** Subnet A VNIs to allow forwarding packets with non-local source IPs. The daemon auto-enables IP spoofing when creating new VNIs.

### Route and VMware IP Daemon

The `/32 return routes` and `VMware VNI reserved IPs + TEE+DROP rules` are both **automated** by a single daemon (`l2vpn-route-daemon`) running on the L2 VPN VSI:

1. **Authentication:** Uses an IBM Cloud Trusted Profile with a direct CR link to the VSI. The daemon obtains an instance identity token from the VPC metadata service (`169.254.169.254`), then exchanges it for an IAM token via the metadata service's `/instance_identity/v1/iam_token` endpoint (bypasses account-level client ID enforcement on the external `iam.cloud.ibm.com` endpoint). Tokens are cached until near-expiry (~60 min).
2. **Polling:** Every 60 seconds, queries `GET /v1/instances` and filters for VSIs on Subnet A by subnet ID.
3. **Route reconciliation:** Compares desired VPC VSI IPs (from API) with current `/32 dev <subnet_a_iface>` routes. Adds missing routes, removes stale ones.
4. **VMware IP discovery:** Polls `ip neigh show dev br0` to discover VMware VMs from the bridge neighbor table. Excludes infrastructure IPs (.253, .254, VNI primaries, T1 gateway .1) and VPC VSI IPs (from step 2). Remaining IPs are VMware VMs.
5. **Multi-VNI management:** Maintains a list of Subnet A VNIs (`/var/lib/l2ext/vni-list.state`). For each discovered VMware IP, finds a VNI with available capacity. If all VNIs are full, creates a new VNI on Subnet A (up to `MAX_SUBNET_A_VNIS`), attaches it to the VSI, brings the interface up, and removes the kernel /24 route. Reserves the IP on the chosen VNI and adds TEE+DROP iptables rules **on the specific interface** for that VNI (fabric delivers to the VNI that owns the reserved IP). For VMware IPs that disappear (neighbor FAILED/absent for 5 consecutive cycles), removes the reserved IP and TEE+DROP rules from the correct VNI/interface.
6. **State persistence:** Writes auto-managed VMware IPs to `/var/lib/l2ext/vmware-ips.state` (format: `IP:VNI_ID:IFACE` per line). The bridge setup script reads this at boot to restore per-interface TEE+DROP rules before the daemon's first cycle. At startup, the daemon re-maps VNI IDs to interface names by matching MACs from the VPC API to local `/sys/class/net/*/address` (handles interface name changes across reboots).
7. **Safety:** On API or token failure, the daemon logs a warning and keeps existing state — it never flushes routes or removes reservations on error.

The daemon is deployed by script 10 and managed via systemd (`l2vpn-route-daemon.service`). The trusted profile and metadata service are provisioned by script 07. When a VM migrates from VMware to VPC and a new VSI appears on Subnet A, the daemon picks up the new IP within one poll cycle. When a new VMware VM appears and sends any traffic, its IP is discovered from the bridge neighbor table and reserved on the VNI within one poll cycle.

## Secondary IP approach: why it does not forward

To work around the same-subnet limitation, a second NIC was added on the L2 VPN VSI attached to Subnet A, with VMware VM IPs (.50, .60) as secondary reserved IPs on the VNI. The idea: VPC would proxy-ARP for .50, deliver traffic to the L2 VPN VSI's Subnet A NIC, and the kernel would IP-forward to VMware via the bridge.

### What Works

VPC proxy-ARP works — test-vsi-1 sends an ARP for .50 and gets a valid MAC response (ens9's MAC). The fabric also **delivers the data packet to ens9** — tcpdump on ens9 shows ICMP echo requests arriving from test-vsi-1. Both proxy-ARP and packet delivery are based solely on the API reservation — guest IP configuration is not required for either.

### What Fails

The **Linux kernel** drops the delivered packet because it has no local route for .50. From the kernel's perspective, the packet's destination IP is not "mine", so it's either discarded or forwarded (if `ip_forward=1`). The two failure modes:

**Without .50 configured on ens9:** The fabric delivers the packet to ens9 (confirmed via tcpdump), but the kernel has no local route for .50 and drops it. Ping shows 100% loss despite packets being visible on the NIC.

**With .50 configured on ens9:** The fabric delivers and the kernel accepts the packet as "my own IP" — the ping reply comes from the L2 VPN VSI itself, not from VMware VM-A. The packet never reaches the bridge or the tunnel.

### Why Forwarding Cannot Work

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

**Root cause:** The fabric delivers based on API reservation alone — no hypervisor introspection, no guest-state detection. The fabric does not require a guest IP configuration before it delivers. It always delivers to the VNI that owns the reserved IP, but the **kernel** drops packets for IPs it doesn't own. In the [VPC L2 behavior results](vpc-l2-behavior.md), tcpdump on ens3 showed two ICMP packets arriving for an API-reserved IP with no guest configuration.

The practical outcome is unchanged — secondary IPs cannot be used for forwarding — but the reason is kernel behavior, not fabric behavior.

## TEE+DROP: same-subnet forwarding

Since the fabric delivers to the Subnet A VNI that owns the reserved IP, and iptables PREROUTING runs before the kernel's local delivery decision, `iptables TEE+DROP` redirects the packet to VMware before the kernel accepts it. This is the production mechanism for VPC Subnet A → VMware traffic.

**The fabric delivers to the specific VNI.** When multiple VNIs exist on Subnet A, a reserved IP on VNI #2 (ens10) is delivered exclusively to ens10, never ens9. This means TEE+DROP rules must specify the correct `-i <interface>` per IP.

```bash
# On L2 VPN VSI — Subnet A VNIs have VMware IPs as reserved IPs
# TEE copies packet to VMware bridge IP (192.168.10.253) via br0/vxlan0
# DROP discards the local copy so kernel never accepts it

# Static: bridge gateway (always present, on first Subnet A interface)
iptables -t mangle -A PREROUTING -i ens9 -d 192.168.10.253 -j TEE --gateway 192.168.10.253
iptables -t mangle -A PREROUTING -i ens9 -d 192.168.10.253 -j DROP

# Auto-managed by route daemon: VMware VM IPs (discovered from br0 neighbor table)
# Each rule targets the specific interface for the VNI that owns the IP:
iptables -t mangle -A PREROUTING -i ens9 -d 192.168.10.50 -j TEE --gateway 192.168.10.253   # VNI #1
iptables -t mangle -A PREROUTING -i ens9 -d 192.168.10.50 -j DROP
iptables -t mangle -A PREROUTING -i ens10 -d 192.168.10.70 -j TEE --gateway 192.168.10.253  # VNI #2
iptables -t mangle -A PREROUTING -i ens10 -d 192.168.10.70 -j DROP
```

**Traffic flow (confirmed working):**
1. test-vsi-1 sends to .50 → VPC proxy-ARPs (VNI MAC, from reserved IP binding) → fabric delivers to the VNI's interface
2. iptables PREROUTING: TEE copies packet to gateway 192.168.10.253 (VMware L2 VPN Host br0 IP)
3. TEE copy routes via `192.168.10.0/24 dev br0` → ARP resolves .253 on vxlan0 → copy goes to VMware
4. iptables DROP discards the original (kernel never accepts .50 locally)
5. VMware VM-A receives packet (src=.5, dst=.50), processes and replies
6. Reply (src=.50, dst=.5) → VMware bridge → vxlan0 → L2 VPN VSI → /32 dev ens9 → VPC fabric → test-vsi-1

**Requirements:**
1. ARP for VMware bridge IP (192.168.10.253) must be resolved on br0 via vxlan0 BEFORE adding TEE rules — the bridge setup script pre-populates this with a ping
2. ICMP `send_redirects` must be disabled on br0 and all — otherwise intermediate nodes send ICMP redirects that cause first-packet loss
3. **Proxy ARP on br0** — enabled so VMware hosts can resolve VPC VSI IPs. Linux proxy ARP responds when the route for the requested IP points to a *different* interface than the one the ARP arrived on. Since /32 routes for VPC VSIs point to a Subnet A interface (not br0), the kernel responds to VMware-side ARPs on br0 with the bridge MAC.
4. **/32 routes must use `dev <subnet_a_iface>`** (not `via gateway dev br0`) — this is what makes proxy ARP work (different interface condition). The route daemon creates these automatically, always using the first Subnet A interface.
5. **New Subnet A interfaces start DOWN** — the daemon must `ip link set <iface> up` after creating and attaching a new VNI. The bridge setup script also brings up all Subnet A interfaces at boot.

**Why this approach avoids VPC detection:**
The ip rule priority test proved VPC monitors the kernel's FIB/routing state. But iptables TEE+DROP operates in the **netfilter** layer, which is separate from the routing tables. VPC's hypervisor introspection does not appear to monitor netfilter rules.

**Adding new VMware VMs:** Automatic. The route daemon discovers new VMware VMs from the br0 neighbor table each poll cycle (60s). When a new IP appears, the daemon finds a VNI with available capacity and reserves the IP on it. If all VNIs are full (8 IPs per VNI), the daemon creates a new VNI on Subnet A, attaches it to the VSI, and reserves the IP there. TEE+DROP rules target the correct interface for each VNI. When a VM disappears (neighbor FAILED/absent for 5 consecutive cycles), the daemon removes the reservation and rules. State is persisted to `/var/lib/l2ext/vmware-ips.state` (format: `IP:VNI_ID:IFACE`) for boot restoration. **Limit: 8 IPs per VNI** (1 primary + 7 secondary). Max VNIs = profile NIC limit - 1 (cx3d-24x60: 9 VNIs = ~60 VMware VM IPs).

**Adding new VPC VSIs:** The /32 route daemon picks up new VSIs automatically within one poll cycle (60s). Proxy ARP on br0 handles VMware-side ARP resolution — no manual ARP entries needed.
