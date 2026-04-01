# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

Automation for simulating HCX-style L2 network extension over L3 between VMware on-premises and IBM Cloud VPC. Uses VXLAN tunnels with Linux bridge and ARP suppression (neigh_suppress) to allow VMs to retain their IP addresses during migration — MAC learning handles forwarding automatically.

Connectivity between VMware and VPC is via an existing **Transit Gateway** (`tgw-de`, private IPs, no public internet). The VPC TGW connection uses a **deny-by-default prefix filter** with an explicit permit for 10.20.0.0/24 only — this prevents the overlapping 192.168.10.0/24 from conflicting with the VMware-side route. Management access to VSIs is via **VPN**.

## Architecture

- VPC Subnet A: 192.168.10.0/24 (workload VSIs) — egress CR routes all traffic via L2 VPN VSI
- VPC Subnet B: 10.20.0.0/24 (transit, hosts L2 VPN VSI)
- VMware VLAN: 192.168.10.0/24 (overlapping with Subnet A by design)
- VXLAN tunnel: VNI 100, UDP 4789 between L2 VPN VSI (Subnet B, 10.20.0.x) and VMware L2 VPN Host (management NIC, 192.168.2.12), private IPs over TGW
- VMware L2 VPN Host has two NICs: management (192.168.2.x, VXLAN underlay) and workload (192.168.10.0/24 segment, bridged with vxlan0)
- Linux bridge (br0) on both sides bridges vxlan0 with local NIC
- ARP suppression (neigh_suppress) prevents broadcast flooding across tunnel at scale
- MAC learning is automatic — no static ARP entries or BGP needed
- IP spoofing must be enabled on L2 VPN VSI NIC — without it VPC drops all forwarded packets

## Running

```bash
# 1. VMware setup (NSX segment, OVA deploy, L2 VPN Host + test VMs)
bash scripts/00-setup-vmware.sh

# 2. Generate SSH key and provision VPC
bash scripts/00-generate-ssh-key.sh
bash scripts/01-vpc-provision.sh
bash scripts/02-l2vpn-vsi-provision.sh
bash scripts/03-security-groups.sh
bash scripts/04-custom-routes.sh
bash scripts/05-test-vsi-provision.sh

# 3. Configure VXLAN bridges (both sides)
bash scripts/06-configure-l2vpn-vsi.sh
bash scripts/07-configure-vmware-tunnel.sh

# 4. Test
bash tests/run-all.sh                          # Stages 1-5
bash tests/run-all.sh --with-migration         # Stages 1-6 (includes vCenter power ops)
bash tests/run-all.sh --with-migration --no-cleanup  # Keep migrated VSI after test

# 5. Teardown
bash scripts/99-teardown.sh
```

## Code Structure

- `lib/` — Shared shell libraries sourced by all scripts
  - `common.sh` — Logging, .env loading, state management
  - `ibmcloud.sh` — Idempotent IBM Cloud CLI wrappers (all use `--output json | jq`)
  - `ssh.sh` — SSH/SCP helpers for VPC VSIs and VMware host
  - `vcenter.sh` — vCenter REST API for VM power operations
- `config/vpc.conf` — All tuneable parameters (CIDRs, names, VXLAN settings, VMware IPs)
- `scripts/` — Numbered provisioning scripts (run sequentially)
- `tests/` — Numbered test stages (run via `run-all.sh` or individually)
- `state/resources.env` — Runtime state: captured resource IDs for idempotency and teardown
- `.env` — Credentials (**never commit**)

## Key Patterns

- All provisioning functions are idempotent: check-by-name before create, bridge/vxlan cleanup before recreate
- State is persisted to `state/resources.env` as KEY=VALUE pairs, sourced by subsequent scripts
- IBM Cloud CLI always uses `--output json` piped through `jq` (no tabular text parsing)
- Stage 6 migration test uses vCenter REST API (`/rest/vcenter/vm/`) for VM power ops; MAC learning handles traffic convergence after GARP

## Security Note

`.env` contains real IBM Cloud API keys and vCenter/NSX credentials. Never reference these values in outputs or commits.
