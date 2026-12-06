# L2 Unicast Stretched Network: VMware to IBM Cloud VPC

<!-- evidence: none -->

Migrate VMs one at a time from VMware on-premises to IBM Cloud VPC and keep their IP addresses, using a unicast-only stretched layer 2 network.

![Diagram: the L2 VPN VSI in VPC and the L2 VPN Host in VMware are joined by a WireGuard tunnel through the Transit Gateway, so VSIs and VMs share 192.168.10.0/24.](docs/images/design.drawio.svg)

[Download the diagram](docs/images/design.drawio.svg) to edit it in draw.io. Bold names are the components that this project builds; grey is the Transit Gateway.

## Why

VMware HCX extends a network segment at Layer 2 so VMs can move between sites without changing IPs, MACs, or default gateways. HCX cannot be used with IBM Cloud VPC — VPC is not a VMware environment.

This project provides the same migration model using open-source components (WireGuard, VXLAN, Linux bridge). The one significant difference: **VPC has no BUM traffic** (broadcast, unknown unicast, multicast), so this is a unicast-only stretched network. ARP suppression replaces broadcast discovery, and a polling daemon replaces GARP-based MAC mobility.

VMware remains the network owner. The NSX T1 gateway (192.168.10.1) is the default gateway for the entire stretched segment — both VMware VMs and VPC VSIs. All internet and external connectivity flows through VMware.

See [design.md](design.md) for the full technical design, traffic flows, and troubleshooting.

## Architecture

```
VPC Subnet B (192.168.20.0/24)             VMware (192.168.10.0/24)
┌─────────────────────┐                 ┌──────────────────────┐
│ L2 VPN VSI          │                 │ L2 VPN Host          │
│ ens3 ──┐            │                 │          ┌── ens224  │
│        ├─ br0       │                 │   br0 ──┤            │
│ vxlan0─┘  │         │                 │   │     └── vxlan0   │
│   (VNI MAC on br0)  │                 │   (ens224 MAC on br0)│
│           │         │                 │         │            │
│         wg0 ════════╪═══ TGW ════════╪═══════ wg0           │
│  (encrypted UDP)    │                 │  ens192 (10.134.159.122)│
└─────────────────────┘                 │  (classic VLAN 832)  │
                                        └──────────────────────┘
                                          │
                                        VM-A (192.168.10.50)
                                        VM-B (192.168.10.60)
```

## How It Works

VXLAN carries L2 frames between the two sites via a bridge (br0) on each side. WireGuard encrypts the VXLAN so the VPC fabric's source validation and unknown unicast rules don't block bridged VMware frames.

Each VMware IP must be reserved on a Subnet A VNI via the VPC API — the fabric only proxy-ARPs and delivers traffic for API-reserved IPs. Without the reservation, VSIs can't even ARP for VMware destinations. Infrastructure IPs (.253, .254) are reserved statically during provisioning. VMware VM IPs are auto-managed by the route daemon, which discovers them from the br0 neighbor table and creates/removes VNI reservations dynamically. When a VNI fills (8 IPs max), the daemon automatically creates a new VNI on Subnet A and attaches it to the VSI — scaling up to the profile's NIC limit (e.g., 9 Subnet A VNIs on cx3d-24x60 = ~60 VMware VMs).

The VPC fabric delivers packets to the specific VNI that owns the reserved IP. When a packet arrives on a Subnet A interface, iptables TEE copies it to the VMware bridge MAC via br0, then DROP discards the original. This bridges the gap between the Subnet A interface (where VPC fabric delivers) and br0 (where the tunnel is). The route daemon manages TEE+DROP rules per-interface for each auto-discovered VMware VM.

/32 routes via the first Subnet A interface are created for each VPC VSI on Subnet A. These are more specific than the /24 on br0, so return traffic from VMware routes to the VPC fabric instead of looping back into the tunnel. They also enable proxy ARP on br0 — Linux only proxy-ARPs when the route points to a different interface than where the ARP arrived.

The route daemon watches for both VPC VSIs (via the VPC API) and VMware VMs (via the br0 neighbor table), dynamically managing /32 routes, multi-VNI reservations, and per-interface TEE+DROP rules as machines come and go.

## Quick Start

### Prerequisites

- IBM Cloud CLI with VPC infrastructure plugin (`ibmcloud plugin install vpc-infrastructure`)
- `jq`, `ssh`, `scp`, `curl`
- `.env` file with IBM Cloud API key, vCenter, and NSX credentials (see `.env.example`)
- Existing Transit Gateway connecting VPC and VMware

### Deploy

```bash
# 1. VMware setup
bash scripts/build/01-setup-vmware.sh

# 2. Generate SSH key and provision VPC
bash scripts/build/02-generate-ssh-key.sh
bash scripts/build/03-vpc-provision.sh
bash scripts/build/04-tgw-connection.sh
bash scripts/build/05-security-groups.sh
bash scripts/build/06-l2vpn-vsi-provision.sh
bash scripts/build/07-trusted-profile.sh
bash scripts/build/08-custom-routes.sh
bash scripts/build/09-test-vsi-provision.sh

# 3. Configure WireGuard + VXLAN bridges (run in order)
bash scripts/build/10-configure-l2vpn-vsi.sh
bash scripts/build/11-configure-vmware-tunnel.sh

# 3b. Deploy health & config web UI (optional)
bash scripts/build/12-deploy-health-server.sh

# 4. Test
bash scripts/test/run-all.sh
bash scripts/test/run-all.sh --with-migration

# 5. Teardown
bash scripts/build/99-teardown.sh
```

### Enable Jumbo Frames

VPC, Transit Gateway, and VMware all support MTU 9000. To enable:

```bash
# In config/vpc.conf, change:
JUMBO_FRAMES="true"

# Then re-run scripts 06 and 07 to apply
```

This eliminates the MTU penalty from tunnel encapsulation (inner MTU goes from 1350 to 8800).

## Configuration

| File | Purpose |
|------|---------|
| `config/vpc.conf` | All tuneable parameters: CIDRs, WireGuard, VXLAN, VMware details, jumbo frames |
| `.env` | Credentials: IBM Cloud API key, vCenter/NSX usernames and passwords (**never commit**) |
| `state/resources.env` | Runtime state: resource IDs captured during provisioning (used for idempotency and teardown) |

## Project Structure

### Build Scripts (`scripts/build/`, run sequentially)

| Script | Purpose |
|--------|---------|
| `01-setup-vmware.sh` | NSX T1 gateway, segments, MAC discovery profile, OVA deploy, VMs |
| `02-generate-ssh-key.sh` | Generate SSH key pair for VSI access |
| `03-vpc-provision.sh` | VPC, subnets, SSH key upload |
| `04-tgw-connection.sh` | Add VPC to Transit Gateway with prefix filters |
| `05-security-groups.sh` | Security group rules (WireGuard UDP, ICMP, VPC CIDRs) |
| `06-l2vpn-vsi-provision.sh` | L2 VPN VSI on Subnet B, enable IP spoofing |
| `07-trusted-profile.sh` | Trusted profile for route daemon (instance identity auth, no API key on VSI) |
| `08-custom-routes.sh` | Egress custom route on Subnet A (`0.0.0.0/0 → L2 VPN VSI`) |
| `09-test-vsi-provision.sh` | Test VSIs on Subnet A |
| `10-configure-l2vpn-vsi.sh` | WireGuard + VXLAN bridge on L2 VPN VSI, deploy route daemon |
| `11-configure-vmware-tunnel.sh` | WireGuard + VXLAN bridge on VMware L2 VPN Host, static ARP entries |
| `12-deploy-health-server.sh` | Deploy health & config web UI to both L2 VPN devices ([docs](https://github.com/neil1taylor/l2-unicast-stretched-network/blob/main/docs/health-ui.md)) |
| `99-teardown.sh` | Delete all resources in reverse dependency order |

### Daemon (deployed to L2 VPN VSI by script 10)

| File | Purpose |
|------|---------|
| `scripts/build/l2vpn-route-daemon.sh` | Polls VPC API and br0 neighbor table; manages /32 routes for VPC VSIs, multi-VNI reservations and per-interface TEE+DROP rules for VMware VMs; auto-creates VNIs when capacity is exhausted |
| `scripts/build/l2vpn-route-daemon.service` | Systemd unit for the route daemon |
| `scripts/build/l2vpn-vsi-bridge.service` | Systemd unit for the VXLAN-over-WireGuard bridge |

### Libraries

| File | Purpose |
|------|---------|
| `lib/common.sh` | Logging, .env loading, state management, prerequisite checks |
| `lib/ibmcloud.sh` | Idempotent IBM Cloud CLI wrappers (all use `--output json \| jq`) |
| `lib/ssh.sh` | SSH/SCP helpers for VPC VSIs and VMware host (via jump host) |
| `lib/vcenter.sh` | vCenter REST API for VM power operations |

### Tests (`scripts/test/`)

| Test | What it verifies |
|------|-----------------|
| `01-tunnel.sh` | WireGuard tunnel and VXLAN bridge connectivity |
| `02-bridge-fdb.sh` | Bridge FDB entries and MAC learning |
| `03-routing-health.sh` | Route daemon, /32 routes, policy routing, proxy ARP and default route |
| `04-arp-verify.sh` | ARP suppression: the bridge answers ARP from its cache |
| `05-e2e-ping.sh` | End-to-end ping (VPC ↔ VMware) |
| `06-e2e-tcp.sh` | End-to-end TCP (VPC ↔ VMware) |
| `07-internet-via-vmware.sh` | Internet egress through the VMware T1 and T0 gateways |
| `08-vxlan-health.sh` | VXLAN tunnel health and counters |
| `09-migration.sh` | Full migration flow with iperf3 bandwidth comparison |
| `run-all.sh` | Runs stages 1 to 8; `--with-migration` adds stage 9 |

## Documentation

- **[Tutorial part 1](https://github.com/neil1taylor/l2-unicast-stretched-network/blob/main/docs/tutorial.md)** and **[part 2](https://github.com/neil1taylor/l2-unicast-stretched-network/blob/main/docs/tutorial-part-2.md)** — Step-by-step deployment guide in two parts: prerequisites, each step with expected output, verification, troubleshooting, teardown, and recovery
- **[design.md](design.md)** — Full technical design: HCX comparison, VPC fabric internals, all 6 traffic flows, /32 route architecture, performance considerations, troubleshooting
- **[Terraform and Ansible guide](docs/terraform-ansible-guide.md)** — The same deployment with Terraform and Ansible instead of the numbered scripts
- **[VPC L2 behavior](docs/vpc-l2-behavior.md)** — VPC L2 fabric behavior findings from testing
- **[Health UI](https://github.com/neil1taylor/l2-unicast-stretched-network/blob/main/docs/health-ui.md)** — Health & config web UI: deployment, API reference, config change workflow, troubleshooting
