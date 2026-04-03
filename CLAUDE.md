# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

Automation for simulating HCX-style L2 network extension over L3 between VMware on-premises and IBM Cloud VPC. Uses VXLAN-over-WireGuard tunnels with Linux bridge to allow VMs to retain their IP addresses during migration — MAC learning handles forwarding automatically.

Connectivity between VMware and VPC is via an existing **Transit Gateway** (private IPs, no public internet). Management access to VSIs is via **VPN**.

## Architecture

```
VPC Subnet B (10.20.0.0/24)             VMware (192.168.10.0/24)
┌─────────────────────┐                 ┌──────────────────────┐
│ L2 VPN VSI          │                 │ L2 VPN Host          │
│ ens3 ──┐            │                 │          ┌── ens224  │
│        ├─ br0       │                 │   br0 ──┤            │
│ vxlan0─┘  │         │                 │   │     └── vxlan0   │
│   (VNI MAC on br0)  │                 │   (ens224 MAC on br0)│
│           │         │                 │         │            │
│         wg0 ════════╪═══ TGW ════════╪═══════ wg0           │
│  (encrypted UDP)    │                 │  ens192 (192.168.2.12)│
└─────────────────────┘                 └──────────────────────┘
                                          │
                                        VM-A (192.168.10.50)
                                        VM-B (192.168.10.60)
```

### Key Design Decisions

- **WireGuard** encrypts the VXLAN transport — required because VPC fabric blocks unencrypted VXLAN unicast IP payloads
- **VXLAN** runs over WireGuard IPs (172.16.255.1 ↔ 172.16.255.2), not directly over the underlay
- **Bridge MAC** must match the physical NIC MAC: VNI MAC on VPC, ens224 MAC on VMware — otherwise the respective fabric (VPC/NSX) drops frames
- **NSX MAC discovery profile** with `mac_learning_enabled` + `unknown_unicast_flooding_enabled` on the workload segment — required so NSX forwards frames with unknown (VPC) MACs
- **Transport segment** (192.168.2.0/24) on a dedicated distributed-only T1 (`l2ext-t1`) — carries WireGuard-encrypted VXLAN traffic via TGW, separate from the overlapping workload segment
- **IP spoofing** enabled on VPC L2 VPN VSI VNI — required for forwarding bridged frames

### Network Details

- VPC Subnet A: 192.168.10.0/24 (workload VSIs)
- VPC Subnet B: 10.20.0.0/24 (transit, hosts L2 VPN VSI)
- VMware workload segment: 192.168.10.0/24 (overlapping with Subnet A by design)
- VMware transport segment: 192.168.2.0/24 (carries WireGuard tunnel via TGW, non-overlapping)
- WireGuard tunnel: 172.16.255.1/30 (VPC) ↔ 172.16.255.2/30 (VMware), port 51820
- VXLAN: VNI 100, port 4789, MTU 1350 (over WireGuard)

## Running

```bash
# 1. VMware setup (NSX T1, segments, MAC discovery profile, OVA deploy, VMs)
bash scripts/00-setup-vmware.sh

# 2. Generate SSH key and provision VPC
bash scripts/00-generate-ssh-key.sh
bash scripts/01-vpc-provision.sh
bash scripts/02-l2vpn-vsi-provision.sh
bash scripts/03-security-groups.sh
bash scripts/04-custom-routes.sh
bash scripts/05-test-vsi-provision.sh

# 3. Configure WireGuard + VXLAN bridges (run in order)
bash scripts/06-configure-l2vpn-vsi.sh
bash scripts/07-configure-vmware-tunnel.sh

# 4. Test
bash tests/run-all.sh
bash tests/run-all.sh --with-migration

# 5. Teardown
bash scripts/99-teardown.sh
```

## Code Structure

- `lib/` — Shared shell libraries sourced by all scripts
  - `common.sh` — Logging (to stderr), .env loading, state management
  - `ibmcloud.sh` — Idempotent IBM Cloud CLI wrappers (all use `--output json | jq`)
  - `ssh.sh` — SSH/SCP helpers for VPC VSIs (`ubuntu@`, sudo via pipe) and VMware host
  - `vcenter.sh` — vCenter REST API for VM power operations
- `config/vpc.conf` — All tuneable parameters (CIDRs, WireGuard, VXLAN, VMware details)
- `scripts/` — Numbered provisioning scripts (run sequentially)
- `tests/` — Numbered test stages (run via `run-all.sh` or individually)
- `state/resources.env` — Runtime state: captured resource IDs for idempotency and teardown
- `.env` — Credentials (**never commit**)

## Key Patterns

- All provisioning functions are idempotent: check-by-name before create, cleanup before recreate
- State is persisted to `state/resources.env` as KEY=VALUE pairs, sourced by subsequent scripts
- IBM Cloud CLI always uses `--output json` piped through `jq` (no tabular text parsing)
- VPC VNI operations (IP spoofing) use the REST API directly — CLI `instance-network-interface-update` doesn't work with VNI model
- Bridge setup on VPC runs via `nohup` script because adding ens3 to br0 briefly drops SSH
- VMware commands use `govc guest.run` as fallback when SSH via TGW is unreliable
- SSH to VMware uses jump host: `-J ubuntu@${L2VPN_PRIVATE_IP} ubuntu@${VMWARE_L2VPN_HOST_IP}`

## Security Note

`.env` contains real IBM Cloud API keys and vCenter/NSX credentials. Never reference these values in outputs or commits.
