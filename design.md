# Design a unicast layer 2 stretch from VMware to VPC

<!-- evidence: none -->

Design of a layer 2 network that VMware extends into IBM Cloud VPC with a VXLAN-over-WireGuard bridge, so VMs migrate one at a time and keep their IP addresses.

![Diagram: the L2 VPN VSI in a VPC and the L2 VPN Host in VMware each run a bridge, a VXLAN interface and a WireGuard interface. The WireGuard tunnel crosses the Transit Gateway. VSIs in VPC Subnet A and VMs on the NSX segment share 192.168.10.0/24.](docs/images/design.drawio.svg)

[Download the diagram](docs/images/design.drawio.svg) to edit it in draw.io. Bold names are the components of the design; grey is the Transit Gateway that already exists. The numbers match the key in the diagram: 1 is the shared 192.168.10.0/24 network, 2 is the L2 VPN VSI, 3 is the tunnel and 4 is the L2 VPN Host.

## Terms used in this page

- **L2 VPN VSI:** the Linux virtual server instance (VSI) in VPC that bridges VPC to VMware at layer 2.
- **L2 VPN Host:** the Linux VM on VMware that bridges the NSX workload segment to the tunnel.
- **BUM traffic:** broadcast, unknown unicast and multicast frames. VPC does not deliver them.
- **VXLAN:** a tunnel format that carries layer 2 frames inside UDP packets.
- **WireGuard:** an encrypted tunnel. It carries the VXLAN packets between the two sites.
- **NSX T1:** the VMware NSX tier-1 gateway at 192.168.10.1, the default gateway of the whole stretched segment.
- **Transit Gateway:** the IBM Cloud service that connects VPC to the VMware network over private addresses.

The [glossary](docs/design-glossary.md) defines every networking term that the design pages use.

## The problem: Migrating VMs Without Changing IPs

When migrating VMs from VMware on-premises to IBM Cloud VPC, the ideal approach is VMware HCX. HCX extends a VMware network segment into the target environment at Layer 2, so VMs keep their IP addresses, MAC addresses, and default gateway during migration. VMs can be moved one at a time — no big-bang cutover, no DNS changes, no firewall rule rewrites. The source network (VMware) remains the owner: its gateway handles all routing, internet, and external connectivity for both local and migrated VMs.

HCX cannot be used with IBM Cloud VPC. HCX requires a compatible target (VMware Cloud, HCX-enabled partner clouds). VPC is not a VMware environment — it has no ESXi hosts, no NSX, no HCX connector.

## The design: an HCX-equivalent for VPC without BUM

This project provides the same migration model as HCX — extend the VMware network (192.168.10.0/24) into VPC, migrate VMs one-by-one, VMware stays the network owner — but built with open-source components (WireGuard, VXLAN, Linux bridge) instead of HCX.

The one significant difference: **VPC has no BUM traffic** (broadcast, unknown unicast, multicast). HCX relies on BUM for ARP discovery and GARP-based MAC mobility during migration. This project replaces those with unicast equivalents:

| HCX Mechanism | VPC Equivalent |
|---|---|
| Broadcast ARP discovery | ARP suppression (`neigh_suppress on`) — bridge caches and answers locally |
| GARP for MAC mobility on migration | /32 route daemon — polls VPC API, updates routes within 60s |
| HCX tunnel (encrypted) | VXLAN-over-WireGuard tunnel |
| HCX appliance pair | L2 VPN VSI (VPC) + L2 VPN Host (VMware) with Linux bridges |

**VMware remains the network owner.** The NSX T1 gateway (192.168.10.1) is the default gateway for the entire stretched segment — both VMware VMs and VPC VSIs. All internet traffic, inter-subnet routing, and external connectivity flows through VMware. VPC Subnet A VSIs are logically on the VMware segment; they just happen to run on VPC compute.

The approach uses:

- **VXLAN-over-WireGuard tunnel** between a Linux VSI in VPC (L2 VPN VSI) and a Linux VM on VMware (L2 VPN Host) — WireGuard encrypts the transport because VPC fabric blocks unencrypted VXLAN
- **Linux bridges** (br0) on both sides bridging the local NIC with vxlan0 — MAC learning handles forwarding automatically
- **NSX MAC discovery profile** (`mac_learning_enabled` + `unknown_unicast_flooding_enabled`) on the workload segment so NSX forwards frames with unknown (VPC) MACs
- **ARP suppression** (`neigh_suppress on`) to replace broadcast-based ARP — the bridge caches answers and responds locally
- **/32 return routes** on the L2 VPN VSI so that traffic from VMware to VPC Subnet A VSIs routes via the VPC gateway instead of back through the bridge — managed automatically by a polling daemon
- **VPC egress custom route** (`0.0.0.0/0 → L2 VPN VSI`) on Subnet A so all VSI traffic flows through the bridge to VMware's gateway

## Architecture

The block shows addresses, interfaces and the tunnel for both sites.

```
VPC (eu-de)                                  VMware On-Premises
─────────────────────────────────            ──────────────────────────────
Subnet A  192.168.10.0/24                    Workload Segment  192.168.10.0/24
  test-vsi-1  192.168.10.5 (VPC-assigned)       VM-A  192.168.10.50
  test-vsi-2  192.168.10.6 (VPC-assigned)       VM-B  192.168.10.60
  Egress CR 0.0.0.0/0 → L2 VPN VSI
                                             L2 VPN Host (Ubuntu, 2 NICs)
Subnet B  192.168.20.0/24 (transit)               ens192: 10.134.159.122 (classic VLAN 832) │
  L2 VPN VSI (cx3d-24x60, 10 NICs)             ens224: workload segment ──┐
  ens3 (192.168.20.x) ─┐                                                    br0
                     br0 (neigh_suppress)                           vxlan0 ─┘
  vxlan0 ────────────┘                           vxlan0 ─┘
  ens9..ens17: Subnet A VNIs (auto-managed, up to 9)
       │                                              │
       └── VXLAN VNI 100 (172.16.255.1 ↔ 172.16.255.2) ──┘
              │                                    │
            wg0 ══════ WireGuard (encrypted) ════ wg0
         192.168.20.x ──────── TGW ──────── 10.134.159.122
                          (port 51820)

Classic VLAN transport: VLAN 832, 10.134.159.120/29 — WireGuard flows via BCR → TGW → VPC, bypassing NSX
NSX MAC discovery profile required on workload segment (mac_learning + unknown_unicast_flooding)
```

## Where the detail is

- [How VPC treats layer 2 traffic](docs/vpc-l2-behavior.md): the measured behaviour of the VPC fabric.
- [How the VPC fabric shapes the stretched network design](docs/design-vpc-fabric.md): why each part of the design is needed.
- [Follow traffic through the VMware to VPC stretched network](docs/design-traffic-flows.md): the six traffic flows, ARP suppression, migration and prefix filters.
- [Glossary](docs/design-glossary.md): the layer 2, tunnelling and VPC terms.
- [Terraform and Ansible guide](docs/terraform-ansible-guide.md) and the [tutorial](docs/tutorial.md): how to build it.

## Where these come from

- IBM Cloud VPC Custom Routes: https://cloud.ibm.com/docs/vpc?topic=vpc-create-vpc-route
- IBM Cloud VPC IP Spoofing: https://cloud.ibm.com/docs/vpc?topic=vpc-ip-spoofing-about
- NSX-T API Reference: https://developer.vmware.com/apis/nsx-t
- VMware PowerCLI Reference: https://developer.vmware.com/docs/powercli
- IBM Cloud VPC Networking Concepts: https://cloud.ibm.com/docs/vpc?topic=vpc-about-networking-for-vpc
- IBM Cloud VPC Network Flows: https://cloud.ibm.com/docs/vpc-journey?topic=vpc-journey-vpc-network-flows
- Building a vendor-agnostic flow-based SDN for IBM Cloud: https://developer.ibm.com/articles/awb-building-vendor-agnostic-flow-based-sdn-ibm-cloud/
