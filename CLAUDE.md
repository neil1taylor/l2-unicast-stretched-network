# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

L2 unicast stretched network between VMware on-premises and IBM Cloud VPC — extends VMware's 192.168.10.0/24 segment into VPC so VMs can be migrated one-by-one while retaining their IP addresses. Same concept as VMware HCX, but unicast-only (no BUM traffic — VPC doesn't support it).

VMware remains the network owner: NSX T1 (192.168.10.1) is the default gateway for the entire stretched segment, including VPC VSIs. All internet and external traffic flows through VMware.

Connectivity between VMware and VPC is via an existing **Transit Gateway** (private IPs, no public internet). Management access to VSIs is via **VPN**.

## Architecture

```
VPC Subnet A (192.168.10.0/24)   VPC Subnet B (192.168.20.0/24)             VMware
┌──────────────────┐             ┌─────────────────────┐                 ┌──────────────────────┐
│ test-vsi-1 (.5)  │             │ L2 VPN VSI          │                 │ L2 VPN Host          │
│ test-vsi-2 (.6)  │  VPC fabric │ ens9 ─── TEE+DROP ──┤                 │          ┌── ens224  │
│                  ├────────────►│ (Subnet A VNI)      │                 │   br0 ──┤  (NSX)    │
│                  │             │ ens3 ──┐            │                 │   │     └── vxlan0   │
└──────────────────┘             │        ├─ br0       │                 │   (ens224 MAC on br0)│
                                 │ vxlan0─┘  │         │                 │         │            │
                                 │   (VNI MAC on br0)  │                 │         │            │
                                 │           │         │                 │         │            │
                                 │         wg0 ════════╪═══ TGW ════════╪═══════ wg0           │
                                 │  (encrypted UDP)    │                 │  ens192 (10.134.159.122)│
                                 └─────────────────────┘                 │  (classic VLAN 832)  │
                                                                         └──────────────────────┘
                                                                           │
                                                                         VM-A (192.168.10.50)
                                                                         VM-B (192.168.10.60)
```

#### VPC → VMware data path

1. Test VSI ARPs for VMware IP — VPC fabric proxy-ARPs (IP must be reserved on ens9 VNI; auto-managed by route daemon)
2. Test VSI sends packet to VPC virtual router — VPC delivers to ens9 (reserved IP match)
3. iptables TEE copies packet to gateway .253 (VMware bridge MAC) via br0, then DROP
4. Packet crosses br0 → vxlan0 → wg0 → TGW → VMware wg0 → vxlan0 → br0 → ens224 → VM

#### VMware → VPC return path (VM traffic)

1. VM sends reply — ARPs for VPC VSI IP on local segment
2. ARP flooded via NSX unknown unicast → ens224 → br0 → vxlan0 → WireGuard → VPC br0
3. Proxy ARP on VPC br0 responds (route to VSI IP exists via ens9 — different interface)
4. Reply arrives on br0, kernel forwards via /32 route → ens9 → VPC fabric → test VSI

#### VPC → Internet (via VMware T1/T0)

1. Test VSI sends to internet — VPC custom route `0.0.0.0/0 → 192.168.20.4` delivers to ens3/br0
2. Kernel forwards via default route → .253 (VMware bridge) via br0 → vxlan0 → WireGuard → VMware
3. VMware bridge → T1 (.1) → T0 → SNAT (158.177.127.5) → internet

#### Internet → VPC return path

1. Internet → T0 (reverse SNAT) → T1 → NSX workload segment → VMware bridge
2. VMware bridge → vxlan0 → WireGuard → VPC br0
3. Reply has non-local source (e.g., 1.1.1.1) — **iptables mark + policy routing** sends it via Subnet B gateway (symmetric with the request path)
4. VPC inter-subnet routes from Subnet B → test VSI on Subnet A

**Why policy routing is needed:** VPC infrastructure-level TCP conntrack requires symmetric paths. If the reply exits via ens9 (Subnet A), VPC drops TCP because the request arrived via ens3 (Subnet B). ICMP works either way but TCP does not. The iptables mark (`! -s 192.168.10.0/24 -d 192.168.10.0/24`) distinguishes internet replies from VMware VM replies, so each uses the correct return path.

### Key Design Decisions

- **WireGuard** encrypts the VXLAN transport — required because VPC fabric validates source MAC/IP and drops unknown unicast, which would block bridged VMware traffic
- **VXLAN** runs over WireGuard IPs (172.16.255.1 ↔ 172.16.255.2), not directly over the underlay
- **Bridge MAC** must match the physical NIC MAC: VNI MAC on VPC, ens224 MAC on VMware — otherwise the respective fabric (VPC/NSX) drops frames
- **NSX MAC discovery profile** with `mac_learning_enabled` + `unknown_unicast_flooding_enabled` on the workload segment — required so NSX forwards frames with unknown (VPC) MACs
- **T1 gateway** (`l2ext-t1`) — edge-backed with locale service, hosts the workload segment (192.168.10.0/24, gateway .1). L2 VPN Host connects ens224 (workload NIC) to this T1.
- **IP spoofing** enabled on **both** VPC L2 VPN VSI VNIs (ens3 primary + ens9 secondary) — ens9 for forwarding bridged VMware VM frames, ens3 for forwarding internet reply traffic with non-VPC source IPs back to VPC via Subnet B
- **Reserved IPs on Subnet A VNIs** — VMware IPs must be reserved on a Subnet A VNI via the VPC API for the fabric to proxy-ARP and deliver traffic (see `docs/vpc-l2-behavior.md` tests 06/07). Custom routes cannot substitute — without a reservation, the fabric never responds to ARP. Infrastructure IPs (.253 bridge gateway, .254 bridge overlay) are statically reserved by script 06. **VMware VM IPs are auto-managed** by the route daemon (`l2vpn-route-daemon.sh`), which discovers VMs from the br0 neighbor table and creates/removes VNI reservations + TEE+DROP iptables rules dynamically. **Limit: 8 IPs per VNI** (1 primary + 7 secondary). When a VNI fills, the daemon automatically creates a new VNI on Subnet A and attaches it to the VSI. **Fabric delivers to the specific VNI** that owns the reserved IP — TEE+DROP rules must specify the correct `-i` interface per IP. Max VNIs = profile NIC limit - 1 (one NIC for Subnet B). cx3d-24x60 profile: 10 NICs = 9 Subnet A VNIs = ~60 VMware VM IPs.
- **Proxy ARP on br0** — enabled so the L2 VPN VSI responds to VMware-side ARPs for VPC VSI IPs, providing the return path through the tunnel
- **Subnet A interface /24 route removal** — the kernel auto-creates a `192.168.10.0/24 dev ensX` route on each Subnet A interface that conflicts with `192.168.10.0/24 dev br0`. Without removal, TEE'd packets resolve the gateway via the wrong interface instead of br0, creating an infinite loop. The bridge setup script removes this route on ALL Subnet A interfaces at startup.
- **/32 routes via ens9** — the route daemon creates `192.168.10.X/32 dev ens9` for each VPC VSI on Subnet A. These are more specific than the /24 on br0, so VPC-bound replies route via ens9 to the VPC fabric. Using `dev ens9` (not `via gateway dev br0`) is required for proxy ARP — Linux only proxy-ARPs when the route points to a different interface than the one the ARP arrived on.
- **Auto-managed VMware IPs** — the route daemon (`l2vpn-route-daemon.sh`) polls `ip neigh show dev br0` each cycle to discover VMware VM IPs. When a new IP appears (not infrastructure, not a VPC VSI), the daemon finds a VNI with capacity (or creates one), reserves the IP, and adds TEE+DROP iptables rules on the correct interface. When a VM disappears (neighbor FAILED/absent for 5 consecutive cycles), the daemon removes the reservation and rules. State is persisted to `/var/lib/l2ext/vmware-ips.state` (format: `IP:VNI_ID:IFACE` per line) for boot restoration. VNI list tracked in `/var/lib/l2ext/vni-list.state`. At boot, the daemon re-maps VNI IDs to interface names by matching MACs (handles interface name changes across reboots).
- **Policy routing for internet replies** — iptables marks packets arriving on br0 with non-local source IPs (`! -s 192.168.10.0/24 -d 192.168.10.0/24`, fwmark 200). `ip rule fwmark 200 table 200` routes them via Subnet B gateway (192.168.20.1) instead of ens9. This ensures symmetric VPC paths for TCP — VPC's infrastructure conntrack drops TCP replies that arrive on a different interface than the request. VMware VM replies (source in 192.168.10.0/24) are NOT marked and continue using the ens9 /32 routes.
- **L2 VPN VSI default route via VMware bridge** — `default via 192.168.10.253 dev br0` sends all forwarded internet traffic through the tunnel to VMware T1/T0. Management routes (10.0.0.0/8, 161.26.0.0/16, 166.8.0.0/14, 169.254.169.254/32) are explicit via Subnet B gateway to keep SSH, API, DNS, and metadata on VPC.
- **VMware bridge default route via T1** — `default via 192.168.10.1 dev br0` on the VMware L2 VPN Host so forwarded traffic reaches T1/T0. WireGuard underlay route (`192.168.20.0/24 via 10.134.159.121 dev ens192`) keeps tunnel traffic on the classic VLAN, avoiding circular dependency through NSX.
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
- Trusted profile CR links use the IAM REST API — the CLI's `trusted-profile-rule-create --conditions` wraps values in extra JSON quotes, causing claim rules to silently fail to match
- Route daemon authenticates via the VPC metadata service (`169.254.169.254/instance_identity/v1/iam_token`) — the external IAM endpoint (`iam.cloud.ibm.com/identity/token`) is blocked by account-level client ID enforcement (BXNIM0454E)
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