# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

L2 unicast stretched network between VMware on-premises and IBM Cloud VPC — extends VMware's 192.168.10.0/24 segment into VPC so VMs can be migrated one-by-one while retaining their IP addresses. Same concept as VMware HCX, but unicast-only (no BUM traffic — VPC doesn't support it).

VMware remains the network owner: NSX T1 (192.168.10.1) is the default gateway for the entire stretched segment, including VPC VSIs. All internet and external traffic flows through VMware.

Connectivity between VMware and VPC is via an existing **Transit Gateway** (private IPs, no public internet). Management access to VSIs is via **VPN**.

## Architecture

```
VPC Subnet B (192.168.20.0/24)             VMware
┌─────────────────────┐                 ┌──────────────────────┐
│ L2 VPN VSI          │                 │ L2 VPN Host          │
│ ens3 ──┐            │                 │          ┌── ens224  │
│        ├─ br0       │                 │   br0 ──┤  (NSX)    │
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

### Key Design Decisions

- **WireGuard** encrypts the VXLAN transport — required because VPC fabric blocks unencrypted VXLAN unicast IP payloads
- **VXLAN** runs over WireGuard IPs (172.16.255.1 ↔ 172.16.255.2), not directly over the underlay
- **Bridge MAC** must match the physical NIC MAC: VNI MAC on VPC, ens224 MAC on VMware — otherwise the respective fabric (VPC/NSX) drops frames
- **NSX MAC discovery profile** with `mac_learning_enabled` + `unknown_unicast_flooding_enabled` on the workload segment — required so NSX forwards frames with unknown (VPC) MACs
- **T1 gateway** (`l2ext-t1`) — edge-backed with locale service, hosts the workload segment (192.168.10.0/24, gateway .1). L2 VPN Host connects ens224 (workload NIC) to this T1.
- **IP spoofing** enabled on VPC L2 VPN VSI VNI — required for forwarding bridged frames
- **T0 SNAT rules** required for workload VMs to reach BCR — the BCR has no return route for the overlay subnet (192.168.10.0/24). Three tiers: dest 10.0.0.0/8 → private uplink (10.85.32.68), dest 161.26.0.0/16 → private uplink, catch-all → public IP (158.177.127.5). Public SNAT IP is a dedicated address, NOT the T0 uplink interface IP (.2)
- **Classic VLAN transport** — L2 VPN Host ens192 connects to classic VLAN 832 (portable subnet 10.134.159.120/29). WireGuard traffic flows directly: classic VLAN → BCR → TGW → VPC, bypassing NSX entirely.

### T0 Routing

The T0 has static routes to the BCR and BGP-learned routes from TGW:
- **Static**: `10.0.0.0/8`, `161.26.0.0/16`, `166.8.0.0/14` → BCR private (10.85.32.65); `0.0.0.0/0` → BCR public (158.177.127.1)
- **BGP** (from TGW, AS 65521): VPC subnet prefixes (e.g., `10.234.0.0/22`) — more specific than /8 static, so TGW wins for VPC-bound traffic
- T1 connected routes (`192.168.10.0/24`) redistributed into BGP via `TIER1_CONNECTED`

### VPN Access

Management VPN is `roks-virt-vpn-server` on `vpc-eu-de-roks` (separate VPC, same TGW). Client pool `10.22.0.0/20`, VPN server IP `10.234.0.4`. VPN routes use `translate` action (SNAT to VPC IP) for `10.0.0.0/8`, `172.16.0.0/16`, `192.168.0.0/16`. DNS servers: `10.234.0.5`, `10.234.4.4`.

### Network Details

- VPC Subnet A: 192.168.10.0/24 (workload VSIs)
- VPC Subnet B: 192.168.20.0/24 (transit, hosts L2 VPN VSI)
- VMware workload segment: 192.168.10.0/24 (overlapping with Subnet A by design)
- Classic transport: 10.134.159.120/29 on VLAN 832 (gateway 10.134.159.121)
- WireGuard tunnel: 172.16.255.1/30 (VPC) ↔ 172.16.255.2/30 (VMware), port 51820
- VXLAN: VNI 100, port 4789, MTU 1350 (over WireGuard)

## Running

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

# 3b. Deploy health/config web UI
bash scripts/build/12-deploy-health-server.sh

# 4. Test
bash scripts/test/run-all.sh
bash scripts/test/run-all.sh --with-migration

# 5. Teardown
bash scripts/build/99-teardown.sh
```

## Code Structure

- `lib/` — Shared shell libraries sourced by all scripts
  - `common.sh` — Logging (to stderr), .env loading, state management
  - `ibmcloud.sh` — Idempotent IBM Cloud CLI wrappers (all use `--output json | jq`)
  - `ssh.sh` — SSH/SCP helpers for VPC VSIs (`ubuntu@`, sudo via pipe) and VMware host
  - `vcenter.sh` — vCenter REST API for VM power operations
- `scripts/build/00-vpc.conf` — All tuneable parameters (CIDRs, WireGuard, VXLAN, VMware details)
- `scripts/build/` — Numbered build/provisioning scripts (run sequentially)
- `scripts/test/` — Numbered test stages (run via `run-all.sh` or individually)
- `scripts/experiments/` — One-off experiments and utilities
- `state/resources.env` — Runtime state: captured resource IDs for idempotency and teardown
- `.env` — Credentials (**never commit**)
- `l2vpn-health/` — FastAPI + htmx health dashboard and config management web UI
  - `app/` — FastAPI application (models, health collectors, config manager, routes)
  - `static/` — Vendored htmx and CSS
  - `tests/` — pytest test suite (run with `cd l2vpn-health && python -m pytest`)
  - `install.sh` — Device-local installer (venv, systemd, TLS, auth)
  - `rollback-watchdog.sh` — Standalone config rollback script (runs via systemd-run)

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

## Working Principles

### Available Tools
- **IBM Cloud CLI** (`ibmcloud`) — authenticated via credentials in `.env`
- **OpenShift CLI** (`oc`) and **kubectl** — kubeconfig loaded from `.env` or local context
- Source `.env` at the start of any session requiring IBM Cloud or cluster access

### Be methodical
Work step by step. Plan before executing. Confirm the current state of resources
before modifying them. Do not assume — observe.

### No shortcuts
Do not skip validation steps, omit error handling, or defer cleanup.
If the correct approach is slower, take the correct approach.

### Complete each step before proceeding
Do not move to the next task until the current one is confirmed complete.
Use CLI output and resource state to verify, not assumption.

### Verify before and after
Before modifying a resource, describe or inspect it first.
After modifying it, confirm the change took effect.
Never assume a command succeeded — check the output.

### Stay in scope
Only modify files, resources, or configuration directly relevant to the current task.
Do not refactor, rename, or reorganise unrelated code while working on something else.
If you notice a problem outside the current scope, note it — do not fix it uninstructed.

### When uncertain, stop
If the correct next step is unclear, do not guess or pick the most likely path.
State what is unclear and ask. A short pause is better than a wrong action that
requires rollback.

### Treat destructive operations with extra care
Before deleting, overwriting, or replacing any resource or file, state what you are
about to do and why. For IBM Cloud resources, prefer dry-run or plan output where
available before applying changes.

### Track progress explicitly
For multi-step tasks, maintain a brief running summary of what has been completed,
what is in progress, and what remains. This makes it easier to resume if a session
is interrupted.

### Do not suppress or work around errors
If a command fails, diagnose the failure. Do not retry with a slightly different
approach hoping it works. Do not catch errors silently. Understand why something
failed before deciding how to proceed.

### Do not act on assumptions
If you are about to use a name, path, flag, or identifier that you have not
explicitly confirmed in this session, confirm it first. Guessing and then
correcting is not methodical work.

### Research before acting
Do not assume the names, paths, syntax, or behaviour of tools, plugins, CLIs,
or APIs. Before using something for the first time in a session, verify it.
Discovering the correct approach *after* a failed attempt is avoidable — avoid it.