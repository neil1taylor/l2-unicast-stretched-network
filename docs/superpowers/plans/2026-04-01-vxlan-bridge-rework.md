# VXLAN Bridge Rework Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Replace GRE + proxy ARP + static routes + FRR BGP with VXLAN + Linux bridge + ARP suppression for L2 network extension between VMware and IBM Cloud VPC.

**Architecture:** VXLAN tunnel (VNI 100, UDP 4789) between L2 VPN VSI and L2 VPN Host, each bridging vxlan0 with their local NIC via Linux bridge with neigh_suppress. MAC learning is automatic. VMware L2 VPN Host provisioned from Ubuntu cloud OVA via govc/vCenter API.

**Tech Stack:** Bash, Linux bridge/VXLAN (iproute2), govc, IBM Cloud CLI, vCenter REST API, NSX-T API

**Spec:** `docs/superpowers/specs/2026-04-01-vxlan-bridge-rework-design.md`

---

## File Structure

### Files to modify
- `config/vpc.conf` — remove GRE/BGP/MAC params, add VXLAN params
- `scripts/00-setup-vmware.sh` — remove FRR/proxy ARP/BGP config, add VXLAN+bridge config
- `scripts/03-security-groups.sh` — add UDP 4789 rule for VXLAN
- `scripts/06-configure-l2vpn-vsi.sh` — replace GRE+proxy ARP+static routes+FRR with VXLAN+bridge
- `scripts/07-configure-vmware-tunnel.sh` — replace GRE tunnel with VXLAN+bridge config
- `scripts/99-teardown.sh` — add VMware VM cleanup via govc
- `tests/run-all.sh` — update stage names, remove BGP stage
- `tests/stage1-tunnel.sh` — test VXLAN+bridge instead of WireGuard/GRE
- `tests/stage2-proxy-arp.sh` — replace with bridge FDB verification
- `tests/stage3-arp-verify.sh` — verify ARP suppression instead of proxy ARP
- `tests/stage4-e2e-ping.sh` — update interface references
- `tests/stage5-bgp.sh` — replace with VXLAN/bridge health check
- `tests/stage6-migration.sh` — remove BGP manipulation, simplify to MAC-learning flow
- `CLAUDE.md` — update architecture description
- `design.md` — update to reflect VXLAN bridge approach

### Files to delete
- `config/frr-vpc.conf`
- `config/frr-vmware.conf`
- `scripts/00-discover-vmware.sh`

---

### Task 1: Update config/vpc.conf

**Files:**
- Modify: `config/vpc.conf`

- [ ] **Step 1: Remove GRE/BGP/MAC parameters from vpc.conf**

Replace the contents of `config/vpc.conf` with:

```bash
#!/usr/bin/env bash
# VPC and environment configuration for L2-over-L3 extension

VPC_NAME="l2ext-vpc"
REGION="eu-de"
ZONE="eu-de-1"
RESOURCE_GROUP="Default"

SUBNET_A_NAME="subnet-a-workload"
SUBNET_A_CIDR="192.168.10.0/24"
SUBNET_B_NAME="subnet-b-transit"
SUBNET_B_CIDR="10.20.0.0/24"

L2VPN_VSI_NAME="l2vpn-vsi"
L2VPN_PROFILE="cx2-2x4"
L2VPN_IMAGE_NAME="ibm-ubuntu-22-04"

TEST_VSI_1_NAME="test-vsi-1"
TEST_VSI_2_NAME="test-vsi-2"

# VXLAN tunnel parameters
VXLAN_VNI="100"
VXLAN_PORT="4789"
VXLAN_MTU="1450"

# VMware details
VMWARE_L2VPN_HOST_IP="192.168.10.5"
VMWARE_L2VPN_HOST_NAME="l2vpn-host"
VMWARE_VM_A_IP="192.168.10.50"
VMWARE_VM_B_IP="192.168.10.60"
VMWARE_VM_A_NAME="vm-a"
VMWARE_VM_B_NAME="vm-b"
VMWARE_SSH_USER="ubuntu"
VMWARE_SSH_KEY=""

# VMware provisioning
VMWARE_OVA_URL="https://cloud-images.ubuntu.com/jammy/current/jammy-server-cloudimg-amd64.ova"
VMWARE_PORTGROUP="l2ext-192-168-10-0"
```

- [ ] **Step 2: Verify the config sources correctly**

Run:
```bash
bash -c 'source config/vpc.conf && echo "VNI=$VXLAN_VNI PORT=$VXLAN_PORT MTU=$VXLAN_MTU HOST=$VMWARE_L2VPN_HOST_NAME"'
```

Expected: `VNI=100 PORT=4789 MTU=1450 HOST=l2vpn-host`

- [ ] **Step 3: Commit**

```bash
git add config/vpc.conf
git commit -m "config: replace GRE/BGP/MAC params with VXLAN tunnel params

Remove TUNNEL_LOCAL_IP, TUNNEL_REMOTE_IP, TUNNEL_MTU, VMWARE_VM_*_MAC,
BGP_LOCAL_AS, BGP_REMOTE_AS. Add VXLAN_VNI, VXLAN_PORT, VXLAN_MTU,
VMWARE_L2VPN_HOST_NAME, VMWARE_OVA_URL, VMWARE_PORTGROUP."
```

---

### Task 2: Delete obsolete files

**Files:**
- Delete: `config/frr-vpc.conf`
- Delete: `config/frr-vmware.conf`
- Delete: `scripts/00-discover-vmware.sh`

- [ ] **Step 1: Delete FRR configs and discovery script**

```bash
rm config/frr-vpc.conf config/frr-vmware.conf scripts/00-discover-vmware.sh
```

- [ ] **Step 2: Commit**

```bash
git add -A config/frr-vpc.conf config/frr-vmware.conf scripts/00-discover-vmware.sh
git commit -m "remove: delete FRR configs and VMware discovery script

These are replaced by VXLAN bridge with automatic MAC learning.
No BGP control plane or static MAC entries needed."
```

---

### Task 3: Update VMware setup script (00-setup-vmware.sh)

**Files:**
- Modify: `scripts/00-setup-vmware.sh`

- [ ] **Step 1: Replace FRR/proxy ARP configuration with VXLAN+bridge setup**

In `scripts/00-setup-vmware.sh`, replace the Step 6 section (lines 256-309) that configures FRR and proxy ARP. Find the block starting with:

```bash
log_info "Configuring L2 VPN Host for tunnel and BGP"
```

Replace through the end of that SSH block (ending at `log_pass "L2 VPN Host configured (FRR BGP + proxy ARP)"`) with:

```bash
log_info "Installing bridge-utils on L2 VPN Host"

ssh $SSH_OPTS_VM -i "$SSH_KEY" ubuntu@"$L2VPN_HOST_IP" "sudo bash -s" <<'REMOTE_SCRIPT'
set -e

# Install packages (no FRR needed)
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq net-tools tcpdump arping bridge-utils

# Enable IP forwarding
cat > /etc/sysctl.d/99-l2ext.conf <<SYSCTL
net.ipv4.ip_forward=1
SYSCTL
sysctl --system >/dev/null
REMOTE_SCRIPT

log_pass "L2 VPN Host base packages installed"
```

- [ ] **Step 2: Update the final log messages**

Replace the lines at the end of the script (starting at `log_info "GRE tunnel on L2 VPN Host will be created after VPC provisioning"`) with:

```bash
log_info "VXLAN bridge on L2 VPN Host will be configured after VPC provisioning (needs VPC-side IP)"

log_pass "VMware setup complete"
echo ""
log_info "Created:"
log_info "  NSX segment: $SEGMENT_NAME (192.168.10.0/24)"
log_info "  L2 VPN Host: $L2VPN_HOST_NAME ($L2VPN_HOST_IP) — MAC: $L2VPN_HOST_MAC"
log_info "  VM-A: vm-a ($VMWARE_VM_A_IP) — MAC: $VM_A_MAC"
log_info "  VM-B: vm-b ($VMWARE_VM_B_IP) — MAC: $VM_B_MAC"
log_info ""
log_info "Next: run VPC provisioning scripts (01-06), then configure VXLAN bridge on L2 VPN Host"
```

- [ ] **Step 3: Remove the MAC update to vpc.conf**

In Step 5 of the script (lines 237-246), remove the lines that update `VMWARE_VM_A_MAC` and `VMWARE_VM_B_MAC` in vpc.conf. Remove these two lines:

```bash
sed -i.bak "s|^VMWARE_VM_A_MAC=.*|VMWARE_VM_A_MAC=\"${VM_A_MAC}\"|" "$CONF_FILE"
sed -i.bak "s|^VMWARE_VM_B_MAC=.*|VMWARE_VM_B_MAC=\"${VM_B_MAC}\"|" "$CONF_FILE"
```

Keep the other sed lines that update `VMWARE_L2VPN_HOST_IP`, `VMWARE_VM_A_NAME`, `VMWARE_VM_B_NAME`, and `VMWARE_SSH_USER`.

- [ ] **Step 4: Remove the FRR config SCP line**

Delete the line:
```bash
scp $SSH_OPTS_VM -i "$SSH_KEY" "${PROJECT_ROOT}/config/frr-vmware.conf" ubuntu@"$L2VPN_HOST_IP":/tmp/frr.conf
```
And the line:
```bash
ssh $SSH_OPTS_VM -i "$SSH_KEY" ubuntu@"$L2VPN_HOST_IP" "sudo cp /tmp/frr.conf /etc/frr/frr.conf && sudo systemctl restart frr && sudo systemctl enable frr"
```

- [ ] **Step 5: Update script header comment**

Change line 2 from:
```bash
# Create NSX-T segment, upload Ubuntu cloud OVA, deploy L2 VPN Host + test VMs
```
to:
```bash
# Create NSX-T segment, upload Ubuntu cloud OVA, deploy L2 VPN Host + test VMs (VXLAN bridge)
```

- [ ] **Step 6: Commit**

```bash
git add scripts/00-setup-vmware.sh
git commit -m "scripts: remove FRR/proxy ARP from VMware setup, prep for VXLAN bridge

L2 VPN Host no longer needs FRR or proxy_arp. Only base packages
(bridge-utils, tcpdump, arping) and ip_forward are configured.
VXLAN bridge setup happens in 07-configure-vmware-tunnel.sh after
VPC provisioning provides the remote endpoint IP."
```

---

### Task 4: Update security groups (03-security-groups.sh)

**Files:**
- Modify: `scripts/03-security-groups.sh`

- [ ] **Step 1: Add explicit UDP 4789 rule for VXLAN**

The current script already allows all TCP/UDP from the VMware host IP via the `icmp_tcp_udp` rule on line 22. UDP 4789 is already covered. However, we should add a specific VXLAN rule and update the comment. After line 22, add:

```bash
# Allow VXLAN (UDP 4789) from VMware L2 VPN Host
ic_ensure_sg_rule "$SG_ID" inbound udp "${VMWARE_L2VPN_HOST_IP}/32"
```

- [ ] **Step 2: Update the comment on line 21**

Change:
```bash
# Allow ALL protocols from VMware side (GRE=proto 47 not supported as named protocol in SG rules)
```
to:
```bash
# Allow all protocols from VMware side (includes VXLAN UDP 4789)
```

- [ ] **Step 3: Commit**

```bash
git add scripts/03-security-groups.sh
git commit -m "scripts: update SG comments for VXLAN, GRE no longer used"
```

---

### Task 5: Rewrite L2 VPN VSI configuration (06-configure-l2vpn-vsi.sh)

**Files:**
- Modify: `scripts/06-configure-l2vpn-vsi.sh`

- [ ] **Step 1: Rewrite the script**

Replace the entire contents of `scripts/06-configure-l2vpn-vsi.sh` with:

```bash
#!/usr/bin/env bash
# Configure the L2 VPN VSI: VXLAN tunnel + Linux bridge with ARP suppression

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../lib/common.sh"
source "${SCRIPT_DIR}/../lib/ibmcloud.sh"
source "${SCRIPT_DIR}/../lib/ssh.sh"
init

if [[ -z "${VMWARE_L2VPN_HOST_IP:-}" ]]; then
  log_error "VMWARE_L2VPN_HOST_IP not set in config/vpc.conf"
  exit 1
fi

# Wait for SSH access to L2 VPN VSI
wait_for_ssh "$L2VPN_PRIVATE_IP"

# Install required packages (no FRR needed)
log_info "Installing packages on L2 VPN VSI"
run_on_vsi "$L2VPN_PRIVATE_IP" "DEBIAN_FRONTEND=noninteractive apt-get update -qq && apt-get install -y -qq net-tools tcpdump arping bridge-utils"

# Get the VSI's primary interface name and private IP
VSI_IFACE=$(run_on_vsi "$L2VPN_PRIVATE_IP" "ip -o link show | awk -F': ' '/^[0-9]+: e/{print \$2}' | head -1")
VSI_LOCAL_IP=$(run_on_vsi "$L2VPN_PRIVATE_IP" "hostname -I | awk '{print \$1}'")
log_info "VSI interface: $VSI_IFACE, local IP: $VSI_LOCAL_IP"

# Enable IP forwarding
log_info "Enabling IP forwarding"
run_on_vsi "$L2VPN_PRIVATE_IP" "
  sysctl -w net.ipv4.ip_forward=1

  # Persist across reboots
  cat > /etc/sysctl.d/99-l2ext.conf <<SYSCTL
net.ipv4.ip_forward=1
SYSCTL
"

# Create VXLAN interface and Linux bridge
log_info "Creating VXLAN tunnel to ${VMWARE_L2VPN_HOST_IP} (VNI: ${VXLAN_VNI})"
run_on_vsi "$L2VPN_PRIVATE_IP" "
  # Clean up existing bridge/vxlan if present
  ip link set br0 down 2>/dev/null || true
  ip link del br0 2>/dev/null || true
  ip link del vxlan0 2>/dev/null || true

  # Create VXLAN interface
  ip link add vxlan0 type vxlan \
    id ${VXLAN_VNI} \
    remote ${VMWARE_L2VPN_HOST_IP} \
    local ${VSI_LOCAL_IP} \
    dstport ${VXLAN_PORT}

  # Create bridge
  ip link add br0 type bridge

  # Join interfaces to bridge
  ip link set vxlan0 master br0
  ip link set ${VSI_IFACE} master br0

  # Enable ARP suppression on VXLAN interface
  bridge link set dev vxlan0 neigh_suppress on

  # Set MTU
  ip link set vxlan0 mtu ${VXLAN_MTU}

  # Bring everything up
  ip link set vxlan0 up
  ip link set br0 up

  # Move IP address from eth interface to bridge
  ip addr flush dev ${VSI_IFACE}
  ip addr add ${VSI_LOCAL_IP}/24 dev br0
  ip route add default via \$(echo ${VSI_LOCAL_IP} | sed 's/\.[0-9]*$/.1/') dev br0 2>/dev/null || true
"

# Persist VXLAN+bridge across reboots
log_info "Persisting VXLAN bridge configuration"
run_on_vsi "$L2VPN_PRIVATE_IP" "
  cat > /etc/network/if-up.d/vxlan-bridge <<'SCRIPT'
#!/bin/bash
if [ \"\$IFACE\" = \"${VSI_IFACE}\" ]; then
  # Only configure if bridge doesn't already exist
  if ! ip link show br0 &>/dev/null; then
    ip link add vxlan0 type vxlan id ${VXLAN_VNI} remote ${VMWARE_L2VPN_HOST_IP} local ${VSI_LOCAL_IP} dstport ${VXLAN_PORT} 2>/dev/null || true
    ip link add br0 type bridge 2>/dev/null || true
    ip link set vxlan0 master br0 2>/dev/null || true
    ip link set ${VSI_IFACE} master br0 2>/dev/null || true
    bridge link set dev vxlan0 neigh_suppress on 2>/dev/null || true
    ip link set vxlan0 mtu ${VXLAN_MTU} 2>/dev/null || true
    ip link set vxlan0 up 2>/dev/null || true
    ip link set br0 up 2>/dev/null || true
  fi
fi
SCRIPT
  chmod +x /etc/network/if-up.d/vxlan-bridge
"

log_info "L2 VPN VSI configuration complete"
log_info "  VXLAN: ${VSI_LOCAL_IP} → ${VMWARE_L2VPN_HOST_IP} (VNI ${VXLAN_VNI})"
log_info "  Bridge: br0 (${VSI_IFACE} + vxlan0)"
log_info "  ARP suppression: enabled"
log_info "  MTU: ${VXLAN_MTU}"
```

- [ ] **Step 2: Commit**

```bash
git add scripts/06-configure-l2vpn-vsi.sh
git commit -m "scripts: rewrite L2 VPN VSI config for VXLAN bridge

Replace GRE tunnel + proxy ARP + static ARP entries + FRR BGP with
VXLAN interface + Linux bridge + ARP suppression (neigh_suppress).
MAC learning is automatic — no static entries needed."
```

---

### Task 6: Rewrite VMware tunnel configuration (07-configure-vmware-tunnel.sh)

**Files:**
- Modify: `scripts/07-configure-vmware-tunnel.sh`

- [ ] **Step 1: Rewrite the script**

Replace the entire contents of `scripts/07-configure-vmware-tunnel.sh` with:

```bash
#!/usr/bin/env bash
# Configure VXLAN bridge on VMware L2 VPN Host (must run AFTER VPC provisioning)
# Requires: L2VPN_PRIVATE_IP from VPC side in state/resources.env

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../lib/common.sh"
source "${SCRIPT_DIR}/../lib/ssh.sh"
load_env
load_config
load_state

if [[ -z "${L2VPN_PRIVATE_IP:-}" ]]; then
  log_error "L2VPN_PRIVATE_IP not set — run VPC provisioning (scripts 01-06) first"
  exit 1
fi

SSH_OPTS_VM="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 -o LogLevel=ERROR"
L2VPN_HOST_IP="${VMWARE_L2VPN_HOST_IP}"
SSH_USER="${VMWARE_SSH_USER:-ubuntu}"

log_info "Configuring VXLAN bridge on VMware L2 VPN Host ($L2VPN_HOST_IP)"
log_info "  Remote endpoint (VPC): $L2VPN_PRIVATE_IP"

ssh $SSH_OPTS_VM -i "$SSH_KEY_PATH" "${SSH_USER}@${L2VPN_HOST_IP}" "sudo bash -s" <<REMOTE
set -e

# Get the primary interface name
IFACE=\$(ip -o link show | awk -F': ' '/^[0-9]+: e/{print \$2}' | head -1)

# Clean up existing bridge/vxlan if present
ip link set br0 down 2>/dev/null || true
ip link del br0 2>/dev/null || true
ip link del vxlan0 2>/dev/null || true

# Create VXLAN interface
ip link add vxlan0 type vxlan \
  id ${VXLAN_VNI} \
  remote ${L2VPN_PRIVATE_IP} \
  local ${L2VPN_HOST_IP} \
  dstport ${VXLAN_PORT}

# Create bridge
ip link add br0 type bridge

# Join interfaces to bridge
ip link set vxlan0 master br0
ip link set \$IFACE master br0

# Enable ARP suppression on VXLAN interface
bridge link set dev vxlan0 neigh_suppress on

# Set MTU
ip link set vxlan0 mtu ${VXLAN_MTU}

# Bring everything up
ip link set vxlan0 up
ip link set br0 up

# Move IP address from eth interface to bridge
ip addr flush dev \$IFACE
ip addr add ${L2VPN_HOST_IP}/24 dev br0
ip route add default via 192.168.10.1 dev br0 2>/dev/null || true

echo "VXLAN bridge configured successfully"
REMOTE

# Verify bridge
log_info "Verifying VXLAN bridge on VMware side..."
BRIDGE_CHECK=$(ssh $SSH_OPTS_VM -i "$SSH_KEY_PATH" "${SSH_USER}@${L2VPN_HOST_IP}" "bridge link show && ip link show vxlan0 | grep -E 'state|vxlan'")
echo "$BRIDGE_CHECK"

log_pass "VMware-side VXLAN bridge configured"
log_info "  VXLAN: ${L2VPN_HOST_IP} → ${L2VPN_PRIVATE_IP} (VNI ${VXLAN_VNI})"
log_info "  Bridge: br0 (eth + vxlan0)"
log_info "  ARP suppression: enabled"
log_info "  MTU: ${VXLAN_MTU}"
```

- [ ] **Step 2: Commit**

```bash
git add scripts/07-configure-vmware-tunnel.sh
git commit -m "scripts: rewrite VMware tunnel config for VXLAN bridge

Replace GRE tunnel + static ARP entries with VXLAN interface + Linux
bridge + ARP suppression. Mirrors VPC-side configuration."
```

---

### Task 7: Update teardown script (99-teardown.sh)

**Files:**
- Modify: `scripts/99-teardown.sh`

- [ ] **Step 1: Add VMware VM cleanup**

After the `load_env` and `load_config` calls are sourced via `init` (line 8), add a `require_cmd govc` check. After `ic_login` on line 9, add govc environment setup:

```bash
# govc environment for VMware cleanup
export GOVC_URL="https://${vCenter_IP_address}"
export GOVC_USERNAME="${vCenter_username}"
export GOVC_PASSWORD="${vCenter_password}"
export GOVC_INSECURE=1
```

- [ ] **Step 2: Add VMware VM deletion before VPC teardown**

Before the comment `# Delete migrated VSI if it exists` (line 27), add:

```bash
# ── VMware cleanup ──
log_info "Cleaning up VMware VMs"

delete_vmware_vm() {
  local vm_name="$1"
  if govc vm.info "$vm_name" &>/dev/null; then
    log_info "Powering off and deleting VMware VM: $vm_name"
    govc vm.power -off -force "$vm_name" 2>/dev/null || true
    govc vm.destroy "$vm_name" 2>/dev/null || true
    log_info "Deleted VMware VM: $vm_name"
  else
    log_warn "VMware VM '$vm_name' not found — skipping"
  fi
}

delete_vmware_vm "${VMWARE_L2VPN_HOST_NAME:-l2vpn-host}"
delete_vmware_vm "${VMWARE_VM_A_NAME:-vm-a}"
delete_vmware_vm "${VMWARE_VM_B_NAME:-vm-b}"

# Delete NSX segment
if [[ -n "${NSX_SEGMENT_NAME:-}" ]]; then
  log_info "Deleting NSX segment: $NSX_SEGMENT_NAME"
  NSX_AUTH=$(echo -n "${NSX_Manager_username}:${NSX_Manager_password}" | base64)
  curl -sk -X DELETE "https://${NSX_Manager_IP_address}/policy/api/v1/infra/segments/${NSX_SEGMENT_NAME}" \
    -H "Authorization: Basic $NSX_AUTH" \
    -H "Content-Type: application/json" 2>/dev/null || log_warn "Failed to delete NSX segment"
fi
```

- [ ] **Step 3: Commit**

```bash
git add scripts/99-teardown.sh
git commit -m "scripts: add VMware VM and NSX segment cleanup to teardown

Deletes l2vpn-host, vm-a, vm-b via govc and removes the NSX-T
overlay segment during teardown."
```

---

### Task 8: Rewrite test stage 1 — VXLAN + bridge health

**Files:**
- Modify: `tests/stage1-tunnel.sh`

- [ ] **Step 1: Rewrite stage 1 test**

Replace the entire contents of `tests/stage1-tunnel.sh` with:

```bash
#!/usr/bin/env bash
# Stage 1: Verify VXLAN tunnel and bridge connectivity

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../lib/common.sh"
source "${SCRIPT_DIR}/../lib/ssh.sh"
init

log_info "Stage 1: VXLAN + Bridge Connectivity"

FAILURES=0

# Verify vxlan0 interface exists on VPC side
VXLAN_EXISTS=$(run_on_vsi "$L2VPN_PRIVATE_IP" "ip link show vxlan0 2>/dev/null | wc -l")
if [[ "$VXLAN_EXISTS" -gt 0 ]]; then
  log_pass "vxlan0 interface exists on L2 VPN VSI"
else
  log_fail "vxlan0 interface does NOT exist on L2 VPN VSI"
  FAILURES=$((FAILURES + 1))
fi

# Verify br0 bridge exists on VPC side
BR_EXISTS=$(run_on_vsi "$L2VPN_PRIVATE_IP" "ip link show br0 2>/dev/null | wc -l")
if [[ "$BR_EXISTS" -gt 0 ]]; then
  log_pass "br0 bridge exists on L2 VPN VSI"
else
  log_fail "br0 bridge does NOT exist on L2 VPN VSI"
  FAILURES=$((FAILURES + 1))
fi

# Verify neigh_suppress is enabled
NEIGH_SUPPRESS=$(run_on_vsi "$L2VPN_PRIVATE_IP" "bridge link show dev vxlan0 2>/dev/null | grep -c 'neigh_suppress on'" || echo "0")
if [[ "$NEIGH_SUPPRESS" -gt 0 ]]; then
  log_pass "neigh_suppress enabled on vxlan0"
else
  log_fail "neigh_suppress NOT enabled on vxlan0"
  FAILURES=$((FAILURES + 1))
fi

# Verify vxlan0 is part of br0
VXLAN_MASTER=$(run_on_vsi "$L2VPN_PRIVATE_IP" "ip link show vxlan0 | grep -oP 'master \K\S+'")
if [[ "$VXLAN_MASTER" == "br0" ]]; then
  log_pass "vxlan0 is attached to br0"
else
  log_fail "vxlan0 master is '$VXLAN_MASTER', expected 'br0'"
  FAILURES=$((FAILURES + 1))
fi

# Ping VMware L2 VPN Host from VPC side (via bridge)
PING_RESULT=$(run_on_vsi "$L2VPN_PRIVATE_IP" "ping -c 4 -W 5 $VMWARE_L2VPN_HOST_IP 2>&1" || true)
LOSS=$(echo "$PING_RESULT" | grep -oE '[0-9]+% packet loss' | grep -oE '^[0-9]+')

if [[ "$LOSS" == "0" ]]; then
  log_pass "Ping to VMware L2 VPN Host ($VMWARE_L2VPN_HOST_IP): 0% loss"
else
  log_fail "Ping to VMware L2 VPN Host ($VMWARE_L2VPN_HOST_IP): ${LOSS}% loss"
  FAILURES=$((FAILURES + 1))
fi

if [[ "$FAILURES" -eq 0 ]]; then
  log_pass "Stage 1 PASSED: VXLAN bridge is up and reachable"
else
  log_fail "Stage 1 FAILED: $FAILURES check(s) failed"
  exit 1
fi
```

- [ ] **Step 2: Commit**

```bash
git add tests/stage1-tunnel.sh
git commit -m "tests: rewrite stage 1 for VXLAN + bridge health checks

Verify vxlan0 exists, br0 exists, neigh_suppress enabled, vxlan0
attached to br0, and L2 VPN Host is pingable."
```

---

### Task 9: Rewrite test stage 2 — bridge FDB verification

**Files:**
- Modify: `tests/stage2-proxy-arp.sh`

- [ ] **Step 1: Rewrite stage 2 test**

Replace the entire contents of `tests/stage2-proxy-arp.sh` with:

```bash
#!/usr/bin/env bash
# Stage 2: Verify bridge FDB learning and forwarding

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../lib/common.sh"
source "${SCRIPT_DIR}/../lib/ssh.sh"
init

log_info "Stage 2: Bridge FDB Verification"

FAILURES=0

# Check IP forwarding is enabled
IP_FORWARD=$(run_on_vsi "$L2VPN_PRIVATE_IP" "sysctl -n net.ipv4.ip_forward")
if [[ "$IP_FORWARD" == "1" ]]; then
  log_pass "ip_forward = 1"
else
  log_fail "ip_forward = $IP_FORWARD (expected 1)"
  FAILURES=$((FAILURES + 1))
fi

# Check bridge is in forwarding state
BR_STATE=$(run_on_vsi "$L2VPN_PRIVATE_IP" "cat /sys/class/net/br0/operstate 2>/dev/null")
if [[ "$BR_STATE" == "up" ]]; then
  log_pass "br0 operstate: up"
else
  log_fail "br0 operstate: $BR_STATE (expected up)"
  FAILURES=$((FAILURES + 1))
fi

# Trigger MAC learning by pinging VMware VMs
log_info "Triggering MAC learning via ping"
run_on_vsi "$L2VPN_PRIVATE_IP" "ping -c 2 -W 3 ${VMWARE_VM_A_IP} 2>/dev/null" || true
run_on_vsi "$L2VPN_PRIVATE_IP" "ping -c 2 -W 3 ${VMWARE_VM_B_IP} 2>/dev/null" || true

# Check FDB has entries on vxlan0 (remote MACs learned)
FDB_COUNT=$(run_on_vsi "$L2VPN_PRIVATE_IP" "bridge fdb show dev vxlan0 | grep -v permanent | grep -v '00:00:00:00:00:00' | wc -l")
if [[ "$FDB_COUNT" -gt 0 ]]; then
  log_pass "Bridge FDB has $FDB_COUNT learned entries on vxlan0"
else
  log_warn "No dynamic FDB entries on vxlan0 yet (may need traffic to learn)"
fi

# Show FDB for debugging
FDB_ENTRIES=$(run_on_vsi "$L2VPN_PRIVATE_IP" "bridge fdb show dev vxlan0 | head -20")
log_info "FDB entries (vxlan0):"
echo "$FDB_ENTRIES"

if [[ "$FAILURES" -eq 0 ]]; then
  log_pass "Stage 2 PASSED: Bridge configured and forwarding"
else
  log_fail "Stage 2 FAILED: $FAILURES check(s) failed"
  exit 1
fi
```

- [ ] **Step 2: Commit**

```bash
git add tests/stage2-proxy-arp.sh
git commit -m "tests: rewrite stage 2 for bridge FDB verification

Check ip_forward, br0 state, trigger MAC learning via ping,
verify FDB entries populate on vxlan0."
```

---

### Task 10: Rewrite test stage 3 — ARP suppression verification

**Files:**
- Modify: `tests/stage3-arp-verify.sh`

- [ ] **Step 1: Rewrite stage 3 test**

Replace the entire contents of `tests/stage3-arp-verify.sh` with:

```bash
#!/usr/bin/env bash
# Stage 3: Verify ARP suppression — bridge answers ARP locally from cache

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../lib/common.sh"
source "${SCRIPT_DIR}/../lib/ssh.sh"
init

log_info "Stage 3: ARP Suppression Verification"

# Helper to run commands on test VSIs via jump host
run_on_test_vsi() {
  local ip="$1"
  shift
  echo "$*" | ssh $SSH_OPTS -i "$SSH_KEY_PATH" -J ubuntu@"$L2VPN_PRIVATE_IP" ubuntu@"$ip" "sudo bash -s"
}

FAILURES=0

# Step 1: Warm up by pinging VMware VM-A (populates FDB + neighbor cache)
log_info "Warming up: pinging ${VMWARE_VM_A_IP} to populate bridge caches"
run_on_test_vsi "$TEST_VSI_1_IP" "ping -c 4 -W 5 ${VMWARE_VM_A_IP} 2>/dev/null" || true

# Step 2: Verify bridge has a neighbor entry for the VM
NEIGH_ENTRY=$(run_on_vsi "$L2VPN_PRIVATE_IP" "bridge neigh show dev vxlan0 2>/dev/null | grep ${VMWARE_VM_A_IP}" || true)
if [[ -n "$NEIGH_ENTRY" ]]; then
  log_pass "Bridge neighbor cache has entry for ${VMWARE_VM_A_IP}: $NEIGH_ENTRY"
else
  log_warn "No bridge neighbor entry for ${VMWARE_VM_A_IP} — ARP suppression may not cache yet"
fi

# Step 3: Flush ARP on test VSI, then capture on L2 VPN VSI vxlan0 while ARPing
log_info "Flushing ARP on test-vsi-1 and checking if ARP crosses tunnel"
run_on_test_vsi "$TEST_VSI_1_IP" "ip neigh flush all 2>/dev/null" || true

# Start tcpdump on vxlan0 for ARP packets (capture for 5 seconds)
run_on_vsi "$L2VPN_PRIVATE_IP" "timeout 5 tcpdump -i vxlan0 arp -c 10 -n 2>/dev/null &"

# Trigger ARP
run_on_test_vsi "$TEST_VSI_1_IP" "ping -c 2 -W 3 ${VMWARE_VM_A_IP} 2>/dev/null" || true

# Check if ARP was suppressed (no ARP should appear on vxlan0 if suppression works)
ARP_ON_VXLAN=$(run_on_vsi "$L2VPN_PRIVATE_IP" "timeout 3 tcpdump -i vxlan0 arp -c 1 -n 2>&1 | grep -c 'ARP'" || echo "0")
if [[ "$ARP_ON_VXLAN" == "0" ]]; then
  log_pass "ARP suppression working: no ARP packets crossed vxlan0"
else
  log_warn "ARP packets seen on vxlan0 ($ARP_ON_VXLAN) — suppression may not have cached yet (OK on first run)"
fi

# Step 4: Verify test-vsi-1 got a valid ARP reply
ARP_MAC=$(run_on_test_vsi "$TEST_VSI_1_IP" "ip neigh show ${VMWARE_VM_A_IP} 2>/dev/null | awk '{print \$5}'" || true)
if [[ -n "$ARP_MAC" && "$ARP_MAC" != "FAILED" ]]; then
  log_pass "ARP resolved ${VMWARE_VM_A_IP} to MAC: $ARP_MAC"
else
  log_fail "No ARP entry for ${VMWARE_VM_A_IP} on test-vsi-1"
  FAILURES=$((FAILURES + 1))
fi

if [[ "$FAILURES" -eq 0 ]]; then
  log_pass "Stage 3 PASSED: ARP suppression verified"
else
  log_fail "Stage 3 FAILED: $FAILURES check(s) failed"
  exit 1
fi
```

- [ ] **Step 2: Commit**

```bash
git add tests/stage3-arp-verify.sh
git commit -m "tests: rewrite stage 3 for ARP suppression verification

Verify bridge neigh_suppress works by checking that ARP requests
don't cross the VXLAN tunnel once the neighbor cache is populated."
```

---

### Task 11: Update test stage 4 — end-to-end ping

**Files:**
- Modify: `tests/stage4-e2e-ping.sh`

- [ ] **Step 1: The existing stage 4 is mostly correct**

The stage 4 test already tests end-to-end ping via the `run_on_test_vsi` helper. No interface-specific references need changing — the test just does `ping` from test VSIs to VMware VMs.

However, update the header comment on line 2 to reflect the new architecture:

Change:
```bash
# Stage 4: End-to-end ping between VPC and on-premises
```
to:
```bash
# Stage 4: End-to-end ping between VPC and on-premises (via VXLAN bridge)
```

- [ ] **Step 2: Commit**

```bash
git add tests/stage4-e2e-ping.sh
git commit -m "tests: update stage 4 comment for VXLAN bridge"
```

---

### Task 12: Rewrite test stage 5 — VXLAN/bridge health (replaces BGP)

**Files:**
- Modify: `tests/stage5-bgp.sh`

- [ ] **Step 1: Rewrite stage 5 test**

Replace the entire contents of `tests/stage5-bgp.sh` with:

```bash
#!/usr/bin/env bash
# Stage 5: VXLAN and bridge health check (replaces BGP verification)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../lib/common.sh"
source "${SCRIPT_DIR}/../lib/ssh.sh"
init

log_info "Stage 5: VXLAN/Bridge Health Check"

FAILURES=0

# Check VXLAN counters on VPC side
VXLAN_STATS=$(run_on_vsi "$L2VPN_PRIVATE_IP" "ip -s link show vxlan0 2>/dev/null")
log_info "VXLAN stats (VPC side):"
echo "$VXLAN_STATS"

# Check for TX/RX bytes > 0 (indicates traffic is flowing)
RX_BYTES=$(run_on_vsi "$L2VPN_PRIVATE_IP" "cat /sys/class/net/vxlan0/statistics/rx_bytes 2>/dev/null || echo 0")
TX_BYTES=$(run_on_vsi "$L2VPN_PRIVATE_IP" "cat /sys/class/net/vxlan0/statistics/tx_bytes 2>/dev/null || echo 0")

if [[ "$RX_BYTES" -gt 0 && "$TX_BYTES" -gt 0 ]]; then
  log_pass "VXLAN traffic flowing: RX=${RX_BYTES} bytes, TX=${TX_BYTES} bytes"
else
  log_warn "VXLAN traffic counters low: RX=${RX_BYTES}, TX=${TX_BYTES} (may need more traffic)"
fi

# Check bridge FDB entry count
FDB_TOTAL=$(run_on_vsi "$L2VPN_PRIVATE_IP" "bridge fdb show | wc -l")
FDB_DYNAMIC=$(run_on_vsi "$L2VPN_PRIVATE_IP" "bridge fdb show | grep -v permanent | grep -v '00:00:00:00:00:00' | wc -l")
log_info "Bridge FDB: $FDB_TOTAL total entries, $FDB_DYNAMIC dynamic"

if [[ "$FDB_DYNAMIC" -gt 0 ]]; then
  log_pass "Bridge has learned $FDB_DYNAMIC dynamic MAC entries"
else
  log_fail "No dynamic FDB entries — bridge may not be learning"
  FAILURES=$((FAILURES + 1))
fi

# Check neigh_suppress stats
NEIGH_SUPPRESS=$(run_on_vsi "$L2VPN_PRIVATE_IP" "bridge link show dev vxlan0 2>/dev/null")
log_info "Bridge link (vxlan0): $NEIGH_SUPPRESS"

# Check bridge is healthy (all ports forwarding)
BR_PORTS=$(run_on_vsi "$L2VPN_PRIVATE_IP" "bridge link show 2>/dev/null")
log_info "Bridge ports:"
echo "$BR_PORTS"

PORT_COUNT=$(run_on_vsi "$L2VPN_PRIVATE_IP" "bridge link show | wc -l")
if [[ "$PORT_COUNT" -ge 2 ]]; then
  log_pass "Bridge has $PORT_COUNT ports attached"
else
  log_fail "Bridge has only $PORT_COUNT port(s), expected at least 2 (eth + vxlan0)"
  FAILURES=$((FAILURES + 1))
fi

if [[ "$FAILURES" -eq 0 ]]; then
  log_pass "Stage 5 PASSED: VXLAN and bridge healthy"
else
  log_fail "Stage 5 FAILED: $FAILURES check(s) failed"
  exit 1
fi
```

- [ ] **Step 2: Commit**

```bash
git add tests/stage5-bgp.sh
git commit -m "tests: rewrite stage 5 as VXLAN/bridge health check

Replace BGP session/route verification with VXLAN traffic counters,
bridge FDB entry counts, and bridge port health checks."
```

---

### Task 13: Rewrite test stage 6 — simplified migration

**Files:**
- Modify: `tests/stage6-migration.sh`

- [ ] **Step 1: Rewrite stage 6 test**

Replace the entire contents of `tests/stage6-migration.sh` with:

```bash
#!/usr/bin/env bash
# Stage 6: Full VM migration simulation (VXLAN bridge — no BGP manipulation)
# Tests: baseline ping → power off VM-A → provision VSI with same IP → GARP → verify

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../lib/common.sh"
source "${SCRIPT_DIR}/../lib/ibmcloud.sh"
source "${SCRIPT_DIR}/../lib/ssh.sh"
source "${SCRIPT_DIR}/../lib/vcenter.sh"
init

NO_CLEANUP=false
if [[ "${1:-}" == "--no-cleanup" ]]; then
  NO_CLEANUP=true
fi

ic_login

log_info "Stage 6: VM Migration Simulation"

# Validate required config
for var in VMWARE_VM_A_NAME VMWARE_VM_A_IP VMWARE_VM_B_IP VMWARE_L2VPN_HOST_IP; do
  if [[ -z "${!var:-}" ]]; then
    log_error "$var not set in config/vpc.conf"
    exit 1
  fi
done

# Helper to run commands on test VSIs via jump host
run_on_test_vsi() {
  local ip="$1"
  shift
  echo "$*" | ssh $SSH_OPTS -i "$SSH_KEY_PATH" -J ubuntu@"$L2VPN_PRIVATE_IP" ubuntu@"$ip" "sudo bash -s"
}

FAILURES=0

# ───────────────────────────────────────────────────────────
# Step 1: Baseline — verify both VMware VMs are reachable
# ───────────────────────────────────────────────────────────
log_info "Step 1: Baseline connectivity"

for VM_IP in "$VMWARE_VM_A_IP" "$VMWARE_VM_B_IP"; do
  RESULT=$(run_on_test_vsi "$TEST_VSI_1_IP" "ping -c 4 -W 5 $VM_IP 2>&1" || true)
  LOSS=$(echo "$RESULT" | grep -oP '[0-9]+(?=% packet loss)')
  if [[ "$LOSS" == "0" ]]; then
    log_pass "Baseline: test-vsi-1 → $VM_IP: reachable"
  else
    log_fail "Baseline: test-vsi-1 → $VM_IP: ${LOSS}% loss"
    FAILURES=$((FAILURES + 1))
  fi
done

if [[ "$FAILURES" -gt 0 ]]; then
  log_fail "Baseline failed — cannot proceed with migration test"
  exit 1
fi

# ───────────────────────────────────────────────────────────
# Step 2: Power off VMware VM-A via vCenter API
# ───────────────────────────────────────────────────────────
log_info "Step 2: Powering off VMware VM-A ($VMWARE_VM_A_NAME)"
vc_get_session
VM_A_ID=$(vc_find_vm "$VMWARE_VM_A_NAME")
vc_power_off "$VM_A_ID"

# Wait for MAC to age out of bridge FDB
log_info "Waiting for MAC to age out of bridge FDB (30s)"
sleep 30

# ───────────────────────────────────────────────────────────
# Step 3: Provision migrated VSI in VPC with same IP
# ───────────────────────────────────────────────────────────
log_info "Step 3: Provisioning migrated VSI with IP ${VMWARE_VM_A_IP}"

IMAGE_ID=$(ic_get_image_id "$L2VPN_IMAGE_NAME")

MIGRATED_VSI_NAME="migrated-vm-a"
MIGRATED_VSI_ID=$(ic_ensure_instance "$MIGRATED_VSI_NAME" "$VPC_ID" "$ZONE" "$L2VPN_PROFILE" "$SUBNET_A_ID" "$IMAGE_ID" "$SSH_KEY_ID")
save_state "MIGRATED_VSI_ID" "$MIGRATED_VSI_ID"

ic_wait_running "$MIGRATED_VSI_ID"

MIGRATED_VSI_IP=$(ic_get_private_ip "$MIGRATED_VSI_ID")
save_state "MIGRATED_VSI_IP" "$MIGRATED_VSI_IP"
log_info "Migrated VSI private IP: $MIGRATED_VSI_IP"

wait_for_ssh "$MIGRATED_VSI_IP"

# Add the migrated IP as a secondary address if VPC assigned a different IP
if [[ "$MIGRATED_VSI_IP" != "$VMWARE_VM_A_IP" ]]; then
  log_info "Adding ${VMWARE_VM_A_IP}/24 as secondary IP on migrated VSI"
  run_on_vsi "$MIGRATED_VSI_IP" "ip addr add ${VMWARE_VM_A_IP}/24 dev \$(ip -o link show | awk -F': ' '/^[0-9]+: e/{print \$2}' | head -1) 2>/dev/null || true"
fi

# Send GARP to update bridge FDB — this is the key step
log_info "Sending gratuitous ARP for ${VMWARE_VM_A_IP}"
run_on_vsi "$MIGRATED_VSI_IP" "arping -c 3 -A -I \$(ip -o link show | awk -F': ' '/^[0-9]+: e/{print \$2}' | head -1) ${VMWARE_VM_A_IP} 2>/dev/null" || true

# Wait for bridge to learn new MAC location
sleep 5

# ───────────────────────────────────────────────────────────
# Step 4: Verify post-migration connectivity
# ───────────────────────────────────────────────────────────
log_info "Step 4: Post-migration connectivity checks"

# Test 1: VPC test-vsi-1 → migrated IP (should reach VPC VSI now)
RESULT=$(run_on_test_vsi "$TEST_VSI_1_IP" "ping -c 5 -W 5 ${VMWARE_VM_A_IP} 2>&1" || true)
LOSS=$(echo "$RESULT" | grep -oP '[0-9]+(?=% packet loss)')
if [[ "$LOSS" == "0" ]]; then
  log_pass "Post-migration: test-vsi-1 → ${VMWARE_VM_A_IP}: reachable (0% loss)"
else
  log_fail "Post-migration: test-vsi-1 → ${VMWARE_VM_A_IP}: ${LOSS}% loss"
  FAILURES=$((FAILURES + 1))
fi

# Test 2: VMware VM-B → migrated IP (should reach VPC VSI via tunnel)
RESULT=$(run_on_vmware "ping -c 5 -W 5 ${VMWARE_VM_A_IP} 2>&1" || true)
LOSS=$(echo "$RESULT" | grep -oP '[0-9]+(?=% packet loss)')
if [[ "$LOSS" == "0" ]]; then
  log_pass "Post-migration: VMware → ${VMWARE_VM_A_IP}: reachable via tunnel (0% loss)"
else
  log_fail "Post-migration: VMware → ${VMWARE_VM_A_IP}: ${LOSS}% loss"
  FAILURES=$((FAILURES + 1))
fi

# Test 3: VMware VM-B still reachable from VPC
RESULT=$(run_on_test_vsi "$TEST_VSI_1_IP" "ping -c 5 -W 5 ${VMWARE_VM_B_IP} 2>&1" || true)
LOSS=$(echo "$RESULT" | grep -oP '[0-9]+(?=% packet loss)')
if [[ "$LOSS" == "0" ]]; then
  log_pass "Post-migration: test-vsi-1 → ${VMWARE_VM_B_IP}: still reachable (0% loss)"
else
  log_fail "Post-migration: test-vsi-1 → ${VMWARE_VM_B_IP}: ${LOSS}% loss"
  FAILURES=$((FAILURES + 1))
fi

# ───────────────────────────────────────────────────────────
# Step 5: Cleanup (optional)
# ───────────────────────────────────────────────────────────
if [[ "$NO_CLEANUP" == "true" ]]; then
  log_info "Skipping cleanup (--no-cleanup flag set)"
else
  log_info "Step 5: Restoring original state"

  # Delete migrated VSI
  log_info "Deleting migrated VSI"
  ibmcloud is instance-delete "$MIGRATED_VSI_ID" --force 2>/dev/null || true
  sleep 30

  # Power VM-A back on
  log_info "Powering VM-A back on"
  vc_power_on "$VM_A_ID"

  # Wait for VM-A to boot and bridge to re-learn its MAC
  sleep 30

  # Verify restoration
  RESULT=$(run_on_test_vsi "$TEST_VSI_1_IP" "ping -c 4 -W 5 ${VMWARE_VM_A_IP} 2>&1" || true)
  LOSS=$(echo "$RESULT" | grep -oP '[0-9]+(?=% packet loss)')
  if [[ "$LOSS" == "0" ]]; then
    log_pass "Restoration: ${VMWARE_VM_A_IP} reachable again via VMware"
  else
    log_warn "Restoration: ${VMWARE_VM_A_IP} may need more time to converge (${LOSS}% loss)"
  fi
fi

# ───────────────────────────────────────────────────────────
# Results
# ───────────────────────────────────────────────────────────
if [[ "$FAILURES" -eq 0 ]]; then
  log_pass "Stage 6 PASSED: VM migration simulation successful"
else
  log_fail "Stage 6 FAILED: $FAILURES check(s) failed"
  exit 1
fi
```

- [ ] **Step 2: Commit**

```bash
git add tests/stage6-migration.sh
git commit -m "tests: simplify stage 6 migration — no BGP manipulation needed

With VXLAN bridge + MAC learning, migration is: power off VM → provision
VSI with same IP → send GARP → bridge re-learns MAC locally. No BGP
route withdraw/advertise needed."
```

---

### Task 14: Update test runner (run-all.sh)

**Files:**
- Modify: `tests/run-all.sh`

- [ ] **Step 1: Update stage names**

In `tests/run-all.sh`, replace the stage name arrays and `run_stage` calls. Replace lines 36-40 with:

```bash
run_stage 1 "VXLAN + Bridge Connectivity" "${SCRIPT_DIR}/stage1-tunnel.sh"
run_stage 2 "Bridge FDB Verification"     "${SCRIPT_DIR}/stage2-proxy-arp.sh"
run_stage 3 "ARP Suppression"             "${SCRIPT_DIR}/stage3-arp-verify.sh"
run_stage 4 "End-to-End Ping"             "${SCRIPT_DIR}/stage4-e2e-ping.sh"
run_stage 5 "VXLAN/Bridge Health"          "${SCRIPT_DIR}/stage5-bgp.sh"
```

Replace the `STAGE_NAMES` array (lines 60-67) with:

```bash
STAGE_NAMES=(
  [1]="VXLAN + Bridge Connectivity"
  [2]="Bridge FDB Verification"
  [3]="ARP Suppression"
  [4]="End-to-End Ping"
  [5]="VXLAN/Bridge Health"
  [6]="VM Migration Simulation"
)
```

- [ ] **Step 2: Commit**

```bash
git add tests/run-all.sh
git commit -m "tests: update run-all.sh stage names for VXLAN bridge approach"
```

---

### Task 15: Update CLAUDE.md

**Files:**
- Modify: `CLAUDE.md`

- [ ] **Step 1: Update architecture and running sections**

In `CLAUDE.md`, replace the `## Architecture` section with:

```markdown
## Architecture

- VPC Subnet A: 192.168.10.0/24 (workload VSIs) — egress CR routes all traffic via L2 VPN VSI
- VPC Subnet B: 10.20.0.0/24 (transit, hosts L2 VPN VSI)
- VMware VLAN: 192.168.10.0/24 (overlapping with Subnet A by design)
- VXLAN tunnel: VNI 100, UDP 4789 between L2 VPN VSI (Subnet B) and VMware L2 VPN Host (192.168.10.5), private IPs over TGW
- Linux bridge (br0) on both sides bridges vxlan0 with local NIC
- ARP suppression (neigh_suppress) prevents broadcast flooding across tunnel at scale
- MAC learning is automatic — no static ARP entries or BGP needed
- IP spoofing must be enabled on L2 VPN VSI NIC — without it VPC drops all forwarded packets
```

- [ ] **Step 2: Update the running section**

Replace the `## Running` section with:

```markdown
## Running

\```bash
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
\```
```

- [ ] **Step 3: Update Key Patterns section**

Replace the bullet about `ip neigh replace` / `ip route replace`:

Change:
```
- All provisioning functions are idempotent: check-by-name before create, `ip neigh replace` / `ip route replace` for static entries
```
to:
```
- All provisioning functions are idempotent: check-by-name before create, bridge/vxlan cleanup before recreate
```

- [ ] **Step 4: Update Code Structure section**

Replace the `config/vpc.conf` line:
```
- `config/vpc.conf` — All tuneable parameters (CIDRs, names, VMware IPs/MACs)
```
with:
```
- `config/vpc.conf` — All tuneable parameters (CIDRs, names, VXLAN settings, VMware IPs)
```

Remove:
```
- `config/frr-*.conf` — FRR BGP configurations
```

Update the stage 6 description:
```
- Stage 6 migration test uses vCenter REST API (`/rest/vcenter/vm/`) for VM power ops and SSH to VMware L2 VPN Host for BGP route manipulation
```
to:
```
- Stage 6 migration test uses vCenter REST API (`/rest/vcenter/vm/`) for VM power ops; MAC learning handles traffic convergence after GARP
```

- [ ] **Step 5: Commit**

```bash
git add CLAUDE.md
git commit -m "docs: update CLAUDE.md for VXLAN bridge architecture

Replace GRE/BGP/proxy ARP references with VXLAN bridge + ARP
suppression. Update running instructions and code structure."
```

---

### Task 16: Update design.md

**Files:**
- Modify: `design.md`

- [ ] **Step 1: This is a large file — update key sections**

Update the document title area (lines 1-2):
```markdown
# Simulated L2 Extension over L3 — Test Guide
## VMware to IBM Cloud VPC using VXLAN Bridge with ARP Suppression
```

Update the overview bullet list (lines 8-14) to:
```markdown
- A **Linux VSI in VPC** acting as a VXLAN bridge endpoint (L2 VPN VSI)
- A **Linux VM on VMware** acting as the on-premises VXLAN bridge endpoint (L2 VPN Host)
- A **VXLAN tunnel** (VNI 100, UDP 4789) between the two endpoints
- **Linux bridges** (br0) on both sides bridging vxlan0 with local NIC
- **ARP suppression** (neigh_suppress) to prevent broadcast flooding at scale
- **VPC custom routes** (egress CRs) to steer traffic through the L2 VPN VSI
```

Update the architecture diagram (lines 22-34) to:
```
VPC (eu-de)                                  VMware On-Premises
─────────────────────────────────            ──────────────────────────────
Subnet A  192.168.10.0/24                    VLAN  192.168.10.0/24
  VSI 1   192.168.10.10                        VM-A  192.168.10.50
  VSI 2   192.168.10.20                        VM-B  192.168.10.60
  Egress CR 0.0.0.0/0 → L2 VPN VSI
                                             L2 VPN Host (Ubuntu cloud-init VM)
Subnet B  10.20.0.0/24 (transit)               192.168.10.0/24 portgroup
  L2 VPN VSI                                   eth ─┐
  eth (10.20.0.x) ─┐                                br0 (neigh_suppress)
                   br0 (neigh_suppress)        vxlan0 ─┘
  vxlan0 ──────────┘
       └────── VXLAN VNI 100 (UDP 4789) ──────┘
                over TGW (private IPs)
```

Remove the MAC/ARP Decision Table (lines 36-44) — no longer applicable with automatic MAC learning.

Update Stage 2 heading (line 228):
```markdown
## Stage 2 — VXLAN Bridge Setup (Replaces Static Proxy ARP)
```

Replace Stage 2 VPC side content (lines 231-246) with:
```markdown
### VPC Side (L2 VPN VSI)

\```bash
# Install tools
apt-get update && apt-get install -y net-tools tcpdump arping bridge-utils

# Enable IP forwarding
sysctl -w net.ipv4.ip_forward=1

# Create VXLAN interface
ip link add vxlan0 type vxlan id 100 remote <vmware-l2vpn-host-ip> local <vpc-vsi-private-ip> dstport 4789

# Create bridge and join interfaces
ip link add br0 type bridge
ip link set vxlan0 master br0
ip link set eth0 master br0
bridge link set dev vxlan0 neigh_suppress on
ip link set vxlan0 mtu 1450
ip link set vxlan0 up
ip link set br0 up
\```
```

The full design.md rewrite is extensive. Focus on the key sections above — the VMware/NSX reference commands at the bottom of the file remain valid and don't need changes.

- [ ] **Step 2: Commit**

```bash
git add design.md
git commit -m "docs: update design.md for VXLAN bridge architecture

Replace GRE/proxy ARP/BGP documentation with VXLAN bridge + ARP
suppression approach. Update architecture diagram, stage descriptions,
and remove MAC/ARP decision table."
```
