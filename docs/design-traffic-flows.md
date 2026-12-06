# Follow traffic through the VMware to VPC stretched network

<!-- evidence: none -->

The six traffic flows of the stretched layer 2 network, the gateway each one uses, and how ARP suppression, migration and Transit Gateway prefix filters work.

![Diagram: a packet from VM-A on VMware passes the L2 VPN Host bridge, the WireGuard tunnel through the Transit Gateway and the L2 VPN VSI, and reaches test-vsi-1 in VPC. The reverse flow uses TEE and DROP.](images/design-traffic-flows.drawio.svg)

[Download the diagram](images/design-traffic-flows.drawio.svg) to edit it in draw.io. Bold names are on the VM to VSI flow. The numbers match the key in the diagram: 1 is the flow from the VM (solid line), 2 is the flow back to the VM (dashed line) and 3 is test-vsi-1, the VSI at both ends.

## Terms used in this page

- **Bridge (`br0`):** a Linux software switch that joins the local network interface and the VXLAN interface.
- **ARP suppression (`neigh_suppress`):** the bridge answers ARP requests from its neighbour cache instead of forwarding them.
- **/32 route:** a route for exactly one IP address.
- **Prefix filter:** a Transit Gateway rule that allows or blocks route prefixes.
- **NSX T1:** the VMware gateway at 192.168.10.1.

The bridge on each side acts like a switch with two ports — the local NIC and the VXLAN tunnel (vxlan0). When a frame arrives on one port, the bridge learns the source MAC and forwards to the correct port based on the destination MAC.

## Gateways

| Gateway | Role |
|---------|------|
| **NSX T1** (192.168.10.1) | Default gateway for all of 192.168.10.0/24 — internet, inter-subnet, everything. Both VMware VMs and VPC VSIs use it. |
| **L2 VPN VSI** (192.168.10.254) | Bridges VPC ↔ VMware at L2 (unicast only). IP-forwards return traffic to Subnet A VSIs via /32 routes. |
| **VPC fabric** | Same-subnet L2 delivery for VPC-to-VPC only (Subnet A VSIs talking to each other). |

There is no Public Gateway or Floating IP on the VPC side. All internet traffic for the stretched segment flows through VMware's NSX gateway.

## Traffic Flows

Six traffic flows exist in this architecture. All cross-site flows traverse the L2 VPN VSI and the VXLAN-over-WireGuard tunnel.

### 1. VM → VSI (e.g., VM-A .50 → test-vsi-1 .5)

VMware-initiated traffic to a VPC Subnet A VSI.

**Outbound:**
1. VM-A sends to .5 — NSX sees .5 in the local segment
2. MAC for .5 is unknown — MAC discovery profile floods ARP to all ports including ens224
3. L2 VPN Host bridge: ARP flooded to vxlan0 → WireGuard → VPC br0
4. Proxy ARP on VPC br0 responds (route to .5 via ens9 — different interface from br0)
5. VM-A sends data → ens224 → br0 → vxlan0 → WireGuard → VPC br0
6. L2 VPN VSI kernel: /32 route `192.168.10.5 dev ens9` → VPC fabric → **delivered to test-vsi-1**

**Return (.5 → .50):**
7. test-vsi-1 replies to .50 — VPC fabric delivers to the Subnet A VNI that owns .50
8. iptables TEE copies packet to VMware bridge (.253) via br0, DROP discards local copy
9. br0 → vxlan0 → WireGuard → VMware bridge delivers to VM-A

### 2. VSI → VM (e.g., test-vsi-1 .5 → VM-A .50) — TEE+DROP

VPC fabric drops direct same-subnet traffic to .50 (no VSI owns it). The TEE+DROP workaround uses a reserved IP on one of the L2 VPN VSI's Subnet A VNIs.

**Outbound:**
1. test-vsi-1 sends to .50 — VPC proxy-ARPs (ens9 VNI has .50 as reserved IP)
2. Fabric delivers packet to ens9 on the L2 VPN VSI
3. iptables PREROUTING: TEE copies packet to gateway .253 (VMware bridge MAC) via br0
4. iptables DROP discards the local copy (kernel never accepts .50)
5. br0 → vxlan0 → WireGuard → VMware bridge delivers to VM-A

**Return (.50 → .5):**
6. Same as flow 1 outbound — VM-A replies → proxy ARP → tunnel → /32 dev ens9 → test-vsi-1

### 3. External → VSI (e.g., internet → test-vsi-1 .5)

Inbound internet traffic reaches VPC Subnet A VSIs through VMware — there is no Public Gateway or Floating IP on VPC.

**Inbound:**
1. Internet → NSX T0 → T1 (192.168.10.1) → workload segment
2. T1 routes to .5 — MAC unknown → MAC discovery floods ARP
3. Proxy ARP on VPC br0 responds → VMware sends data → tunnel → VPC br0
4. iptables mark: src not in 192.168.10.0/24 → fwmark 200 → policy table 200
5. Table 200: default via 192.168.20.1 → Subnet B gateway → VPC inter-subnet → **delivered to test-vsi-1**

**Return (.5 → internet):**
6. Same as flow 5 outbound — test-vsi-1 → custom route → L2 VPN VSI → tunnel → T1 → T0 → internet

### 4. External → VM (e.g., internet → VM-A .50)

Standard VMware routing — no bridge involvement.

**Inbound:**
1. Internet → NSX T0 → T1 → workload segment → VM-A

**Return (.50 → internet):**
2. VM-A → default GW .1 → NSX T1 → T0 → internet

### 5. VSI → External (e.g., test-vsi-1 .5 → internet)

All internet egress from Subnet A VSIs flows through VMware's NSX T1/T0. External IP = T0 SNAT address (158.177.127.5).

**Outbound:**
1. test-vsi-1 sends to internet — VPC custom route `0.0.0.0/0 → 192.168.20.4` delivers to ens3/br0
2. L2 VPN VSI kernel: default route `via 192.168.10.253 dev br0` → VMware bridge
3. br0 → vxlan0 → WireGuard → VMware bridge (.253)
4. VMware bridge: default route `via 192.168.10.1 dev br0` → NSX T1 → T0 → SNAT → internet

**Return (internet → .5):**
5. Internet → T0 (reverse SNAT) → T1 → workload segment → VMware bridge
6. VMware bridge → vxlan0 → WireGuard → VPC br0
7. iptables mark: src=internet IP (not in 192.168.10.0/24) → fwmark 200 → policy table 200
8. Table 200: default via 192.168.20.1 → Subnet B gateway → VPC inter-subnet → **delivered to test-vsi-1**

> **Why policy routing:** VPC infrastructure TCP conntrack requires symmetric paths. The request arrives via ens3/Subnet B (custom route). If the reply exits via a Subnet A interface, VPC drops TCP (conntrack mismatch). ICMP works either way but TCP does not. The iptables mark (`! -s 192.168.10.0/24 -d 192.168.10.0/24`) routes internet replies via Subnet B (symmetric), while VMware VM replies (source in 192.168.10.0/24) use the /32 routes via the first Subnet A interface. IP spoofing on both ens3 (primary VNI) and all Subnet A VNIs is required to allow forwarding packets with non-local source IPs.

### 6. VM → External (e.g., VM-A .50 → internet)

Standard VMware routing — no bridge involvement.

**Outbound:**
1. VM-A → default GW .1 → NSX T1 → T0 → internet

**Return (internet → .50):**
2. Internet → NSX T0 → T1 → workload segment → VM-A

## ARP Suppression

Without suppression, every ARP broadcast floods across the tunnel. With hundreds of VMs, that's a lot of noise. With `neigh_suppress on`, the bridge **caches ARP answers** it has seen. Next time someone ARPs for the same IP, the bridge answers locally — the request never crosses the tunnel.

## Migration

1. **Power off** VM-A on VMware — MAC ages out of bridge FDB, neighbor entry becomes FAILED
2. **Route daemon** detects .50 is stale after 5 consecutive cycles (~5 min) — removes VNI reserved IP and TEE+DROP rules
3. **Provision** a new VPC VSI on Subnet A with the same IP (192.168.10.50)
4. **Route daemon** detects the new VSI within 60s — adds /32 route for .50 → VPC gateway
5. Return traffic to .50 now routes via /32 → VPC gateway → new VSI instead of the tunnel
6. Outbound from new VSI: egress CR → L2 VPN VSI → VMware → NSX T1 → internet (same as flow 5)

## Transit Gateway Prefix Filters

Both the VPC (Subnet A: 192.168.10.0/24) and VMware (VLAN: 192.168.10.0/24) advertise the same prefix. Without filtering, the TGW would see a routing conflict. To resolve this:

| TGW Connection | Default Filter | Explicit Permits |
|---|---|---|
| `l2ext-vpc` (VPC) | **deny** | 192.168.20.0/24 only (transit subnet for VXLAN underlay) |
| VMware/classic + GRE edges | permit | all (includes 192.168.10.0/24) |

The VPC connection denies all prefixes by default, then permits only Subnet B (192.168.20.0/24). This means:
- The TGW sees 192.168.10.0/24 **only from VMware** — no conflict
- The TGW sees 192.168.20.0/24 from VPC — the VXLAN tunnel underlay routes correctly
- All L2 forwarding between the overlapping subnets is handled by the VXLAN bridge, not TGW routing

The WireGuard outer transport uses 10.134.159.122 (classic VLAN 832 on ens192) as the VMware endpoint — this avoids the overlapping 192.168.10.0/24 prefix. WireGuard traffic flows directly from the classic VLAN to the BCR, then via TGW to VPC, bypassing NSX entirely. The L2 VPN Host connects ens192 to classic VLAN 832 (portable subnet 10.134.159.120/29, gateway 10.134.159.121) and ens224 to the NSX workload segment. VXLAN runs inside WireGuard using tunnel IPs (172.16.255.1 ↔ 172.16.255.2), not directly over the underlay.
