# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

Automation for simulating HCX-style L2 network extension over L3 between VMware on-premises and IBM Cloud VPC. Uses GRE tunnels, proxy ARP, /32 host routes, and FRR BGP to allow VMs to retain their IP addresses during migration — without native L2 bridging.

Connectivity between VMware and VPC is via an existing **Transit Gateway** (private IPs, no public internet). Management access to VSIs is via **VPN**.

## Architecture

- VPC Subnet A: 192.168.10.0/24 (workload VSIs) — egress CR routes all traffic via L2 VPN VSI
- VPC Subnet B: 10.20.0.0/24 (transit, hosts L2 VPN VSI)
- VMware VLAN: 192.168.10.0/24 (overlapping with Subnet A by design)
- GRE tunnel: 169.254.100.1 (VPC) ↔ 169.254.100.2 (VMware), private IPs over TGW
- BGP: AS 65001 (VPC) ↔ AS 65002 (VMware) over tunnel link
- IP spoofing must be enabled on L2 VPN VSI NIC — without it VPC drops all forwarded packets

## Running

```bash
# 1. Discover VMware VMs (queries vCenter API, populates config/vpc.conf)
bash scripts/00-discover-vmware.sh

# 2. Generate SSH key and provision (run in order)
bash scripts/00-generate-ssh-key.sh
bash scripts/01-vpc-provision.sh
bash scripts/02-l2vpn-vsi-provision.sh
bash scripts/03-security-groups.sh
bash scripts/04-custom-routes.sh
bash scripts/05-test-vsi-provision.sh
bash scripts/06-configure-l2vpn-vsi.sh

# 3. Test
bash tests/run-all.sh                          # Stages 1-5
bash tests/run-all.sh --with-migration         # Stages 1-6 (includes vCenter power ops)
bash tests/run-all.sh --with-migration --no-cleanup  # Keep migrated VSI after test

# 4. Teardown
bash scripts/99-teardown.sh
```

## Code Structure

- `lib/` — Shared shell libraries sourced by all scripts
  - `common.sh` — Logging, .env loading, state management
  - `ibmcloud.sh` — Idempotent IBM Cloud CLI wrappers (all use `--output json | jq`)
  - `ssh.sh` — SSH/SCP helpers for VPC VSIs and VMware host
  - `vcenter.sh` — vCenter REST API for VM power operations
- `config/vpc.conf` — All tuneable parameters (CIDRs, names, VMware IPs/MACs)
- `config/frr-*.conf` — FRR BGP configurations
- `scripts/` — Numbered provisioning scripts (run sequentially)
- `tests/` — Numbered test stages (run via `run-all.sh` or individually)
- `state/resources.env` — Runtime state: captured resource IDs for idempotency and teardown
- `.env` — Credentials (**never commit**)

## Key Patterns

- All provisioning functions are idempotent: check-by-name before create, `ip neigh replace` / `ip route replace` for static entries
- State is persisted to `state/resources.env` as KEY=VALUE pairs, sourced by subsequent scripts
- IBM Cloud CLI always uses `--output json` piped through `jq` (no tabular text parsing)
- Stage 6 migration test uses vCenter REST API (`/rest/vcenter/vm/`) for VM power ops and SSH to VMware L2 VPN Host for BGP route manipulation

## Security Note

`.env` contains real IBM Cloud API keys and vCenter/NSX credentials. Never reference these values in outputs or commits.
