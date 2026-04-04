# Step-by-Step Deployment Guide

This tutorial walks you through deploying the L2 unicast stretched network from scratch. Each step tells you what it does, what to run, what success looks like, and what to do if it fails.

For the technical deep dive (traffic flows, VPC fabric behavior, troubleshooting), see [design.md](../design.md).

## Prerequisites

Before you start, make sure you have everything ready. Missing a prerequisite mid-deployment is the most common cause of wasted time.

### Quick Check

Run the prereq script to validate everything at once:

```bash
bash scripts/build/00-check-prereqs.sh
```

This checks CLI tools, IBM Cloud plugins, `.env` credentials, IBM Cloud authentication, vCenter/NSX connectivity, the Transit Gateway, and SSH key state. Fix any `[FAIL]` items before proceeding.

You can also check subsets:
```bash
bash scripts/build/00-check-prereqs.sh --vpc      # VPC-only (skip VMware checks)
bash scripts/build/00-check-prereqs.sh --vmware    # VMware-only (skip VPC checks)
```

If everything passes, skip ahead to [Phase 1: Preparation](#phase-1-preparation). The sections below explain what the script checks and how to install anything that's missing.

### Tools

Install these on your workstation:

```bash
# IBM Cloud CLI
curl -fsSL https://clis.cloud.ibm.com/install/linux | sh
ibmcloud plugin install vpc-infrastructure
ibmcloud plugin install tg

# Verify
ibmcloud version
jq --version
ssh -V
curl --version
```

You also need `govc` (VMware CLI) for VMware operations:
```bash
# macOS
brew install govc

# Linux
curl -L -o /usr/local/bin/govc https://github.com/vmware/govmomi/releases/latest/download/govc_Linux_x86_64.tar.gz
```

### Credentials (.env file)

Create a `.env` file in the project root. This file is git-ignored and must never be committed.

```bash
# IBM Cloud
IC_API_KEY="your-ibm-cloud-api-key"

# vCenter
vCenter_IP_address="10.x.x.x"
vCenter_username="administrator@vsphere.local"
vCenter_password="your-password"

# NSX Manager
NSX_Manager_IP_address="10.x.x.x"
NSX_Manager_username="admin"
NSX_Manager_password="your-password"
```

### Infrastructure

These must already exist before you start:

- [ ] **IBM Cloud account** with VPC infrastructure access in `eu-de` region
- [ ] **Transit Gateway** (`tgw-de`) connecting VPC and VMware on-premises
- [ ] **VMware environment** with NSX-T, accessible from the Transit Gateway
- [ ] **VPN access** to VPC (for SSH to VSIs)
- [ ] **Network segments available**: 192.168.10.0/24 (workload), 192.168.20.0/24 (VPC transit), classic VLAN 832 (10.134.159.120/29, transport)

### Configuration

Review `scripts/build/00-vpc.conf` and adjust if your environment differs from the defaults (region, CIDRs, instance profiles, NSX gateway names). The defaults work for the standard `eu-de` setup.

Jumbo frames are enabled by default (`JUMBO_FRAMES="true"`). If your environment does not support MTU 9000 on the TGW and VMware underlay, disable them:
```bash
# In scripts/build/00-vpc.conf
JUMBO_FRAMES="false"
```

---

## Phase 1: Preparation

### Step 1: Generate SSH Key

**What this does:** Creates an SSH key pair (`state/l2ext_key`) that will be used for all VSI and VMware host access.

```bash
bash scripts/build/02-generate-ssh-key.sh
```

**Expected output:**
```
[INFO]  SSH key setup complete
```

**Verify:**
```bash
ls -la state/l2ext_key state/l2ext_key.pub
```
You should see both files. The private key should be `600` permissions.

**If it fails:** Check that the `state/` directory exists. The script creates it if needed, but permissions issues on the parent directory can cause problems.

---

## Phase 2: VMware Setup

### Step 2: VMware Setup

**What this does:** Configures the VMware side — creates the NSX T1 gateway (`l2ext-t1`), workload and transport segments, enables the MAC discovery profile (required for the bridge to work), deploys the L2 VPN Host VM and workload VMs (VM-A, VM-B) from an Ubuntu OVA.

This is the longest step. It downloads an OVA, deploys three VMs, and waits for them to boot.

```bash
bash scripts/build/01-setup-vmware.sh
```

**Expected output (key lines):**
```
[PASS]  T1 gateway created: l2ext-t1
[PASS]  Segment created: l2ext-192-168-10-0
[PASS]  Segment created: l2ext-transport
[PASS]  MAC learning + unknown unicast flooding enabled on l2ext-192-168-10-0
[PASS]  VM 'vm-a' deployed and powered on
[PASS]  VM 'vm-b' deployed and powered on
[PASS]  L2 VPN Host 'l2vpn-host' deployed
[PASS]  VMware setup complete
```

**Verify:**
```bash
# Check VMs are visible in vCenter
govc vm.info vm-a vm-b l2vpn-host
```
All three VMs should show `poweredOn`.

**If it fails:**
- **OVA download fails:** Check internet access from your workstation. You can download the OVA manually and place it in the path shown in the error.
- **VM deployment fails:** Check that the datastore and cluster in `scripts/build/00-vpc.conf` are correct, or leave them empty for auto-discovery.
- **MAC discovery profile fails:** NSX API credentials may be wrong. Check `NSX_Manager_IP_address`, `NSX_Manager_username`, `NSX_Manager_password` in `.env`.

---

## Phase 3: VPC Provisioning

### Step 3: VPC and Subnets

**What this does:** Creates the VPC (`l2ext-vpc`), Subnet A (192.168.10.0/24 for workload), Subnet B (192.168.20.0/24 for transit), and uploads the SSH key to IBM Cloud.

```bash
bash scripts/build/03-vpc-provision.sh
```

**Expected output:**
```
[INFO]  Logged in successfully
[INFO]  VPC created: r010-...
[INFO]  Subnet created: 02b7-... (l2ext-subnet-a)
[INFO]  Subnet created: 02b7-... (l2ext-subnet-b)
[INFO]  SSH key uploaded: r010-...
[INFO]  VPC provisioning complete
```

**Verify:**
```bash
ibmcloud is vpcs | grep l2ext
ibmcloud is subnets | grep l2ext-subnet
```

**If it fails:** Usually an API key or region issue. Check `IC_API_KEY` in `.env` and `REGION` in `scripts/build/00-vpc.conf`.

---

### Step 3a: Transit Gateway Connection

**What this does:** Adds the VPC to the existing Transit Gateway (`tgw-de`) with prefix filters. A deny-by-default filter with an explicit permit for Subnet B (192.168.20.0/24) ensures only the transit subnet is advertised — not the overlapping workload subnet.

```bash
bash scripts/build/04-tgw-connection.sh
```

**Expected output:**
```
[INFO]  TGW connection created
[INFO]  Prefix filter added: permit 192.168.20.0/24
```

**Verify:**
```bash
ibmcloud tg connections tgw-de --output json | jq '.[] | select(.name | contains("l2ext"))'
```

**If it fails:** Check that the Transit Gateway name matches `TGW_NAME` in `scripts/build/00-vpc.conf` and that the VPC was created in step 03.

---

### Step 4: Security Groups

**What this does:** Creates a named security group (`l2ext-sg`) and adds inbound rules to allow WireGuard (UDP 51820) from the VMware host, ICMP for testing, and TCP/UDP from VPC CIDRs. Must run before the VSI provisioning step so the VSI can be assigned to this SG.

```bash
bash scripts/build/05-security-groups.sh
```

**Expected output:**
```
[INFO]  Creating security group 'l2ext-sg'
[INFO]  Security group created: r010-...
[INFO]  Adding SG rule: inbound icmp_tcp_udp from 10.134.159.122/32
[INFO]  Adding SG rule: inbound icmp from 0.0.0.0/0
```

**Verify:**
```bash
ibmcloud is security-group l2ext-sg --output json | jq '.id'
```

**If it fails:** Check that `state/resources.env` has a valid `VPC_ID` from step 03.

---

### Step 5: L2 VPN VSI

**What this does:** Creates the L2 VPN VSI on Subnet B. This is the VPC-side bridge endpoint — all traffic between VPC and VMware flows through it. Also enables IP spoofing on the VNI (required for forwarding bridged frames with non-VSI source IPs). Also serves as the SSH jump host for reaching VMware.

```bash
bash scripts/build/06-l2vpn-vsi-provision.sh
```

**Expected output:**
```
[INFO]  Instance created: 02b7_...
[INFO]  Instance 02b7_... is running
[INFO]  L2 VPN VSI provisioning complete
[INFO]    IP: 192.168.20.4
[INFO]    IP spoofing: enabled
```

**Verify:**
```bash
# SSH to the VSI (via VPN)
ssh -i state/l2ext_key ubuntu@192.168.20.4 "hostname"
```
Should return the VSI hostname. If SSH times out, check your VPN connection.

**If it fails:**
- **Instance creation fails:** Check that the image name (`ibm-ubuntu-22-04`) and profile (`cx2-2x4`) exist in your region: `ibmcloud is images --visibility public | grep ubuntu`
- **IP spoofing fails:** The script uses the VPC REST API directly. Check that the IAM token is valid (re-run `ibmcloud login`).

---

### Step 6: Trusted Profile

**What this does:** Creates an IBM Cloud Trusted Profile bound to the L2 VPN VSI. This lets the route daemon (deployed later) authenticate to the VPC API using instance identity — no API key stored on the VSI. Also enables the metadata service on the VSI.

```bash
bash scripts/build/07-trusted-profile.sh
```

**Expected output:**
```
[PASS]  Metadata service enabled
[PASS]  Trusted profile created: Profile-...
[PASS]  Compute resource rule added
[PASS]  Viewer policy attached
[INFO]  Trusted profile setup complete
```

**Verify:**
```bash
ibmcloud iam trusted-profiles | grep l2vpn-route-daemon
```

**If it fails:** The most common issue is that the L2 VPN VSI ID in `state/resources.env` doesn't match a real instance. Re-run script 06 if the VSI was deleted and recreated.

---

### Step 7: Custom Routes

**What this does:** Creates an egress custom route on Subnet A: `0.0.0.0/0 → L2 VPN VSI`. This steers all traffic from Subnet A VSIs through the L2 VPN VSI, which bridges it to VMware. The NSX T1 gateway (192.168.10.1) becomes the default gateway for the entire stretched segment.

```bash
bash scripts/build/08-custom-routes.sh
```

**Expected output:**
```
[INFO]  Routing table created: ...
[INFO]  Subnet A now uses routing table ...
[INFO]  Egress route created: ...
[INFO]  Routes on Subnet A routing table:
  egress-via-l2vpn: 0.0.0.0/0 → 192.168.20.4
```

**Verify:**
```bash
# Check the routing table is associated with Subnet A
ibmcloud is subnet l2ext-subnet-a --output json | jq -r '.routing_table.name'

# Check the egress route exists
ibmcloud is vpc-routing-table-routes l2ext-vpc l2ext-egress-rt --output json | jq -r '.[] | "\(.name): \(.destination) → \(.next_hop.address)"'
```
The subnet should show routing table `l2ext-egress-rt`, and the route should show `l2ext-egress-via-l2vpn: 0.0.0.0/0 → 192.168.20.4`.

**If it fails:** Check that `L2VPN_PRIVATE_IP` is set in `state/resources.env` (from step 06). If the L2 VPN VSI was recreated with a different IP, re-run this script to update the route's next hop.

---

### Step 8: Test VSIs

**What this does:** Creates test VSIs on Subnet A (l2ext-test-vsi-1, l2ext-test-vsi-2). These are used to verify the stretched network works — they simulate workload VSIs that have migrated from VMware to VPC.

```bash
bash scripts/build/09-test-vsi-provision.sh
```

**Expected output:**
```
[INFO]  Test VSI provisioning complete
```

**Verify:**
```bash
ibmcloud is instances | grep l2ext-test-vsi
```
Both should show `running`.

```bash
# SSH to test VSIs (via VPN)
ssh -i state/l2ext_key ubuntu@$(grep TEST_VSI_1_IP state/resources.env | cut -d= -f2) "hostname"
ssh -i state/l2ext_key ubuntu@$(grep TEST_VSI_2_IP state/resources.env | cut -d= -f2) "hostname"
```

**If it fails:**
- **Instance creation fails:** Same causes as step 06 — check the image name and profile exist in your region.
- **SSH times out:** The test VSIs are on Subnet A (192.168.10.0/24). Until the tunnel is configured (steps 10-11), you can only reach them via VPN if your VPN routes include that subnet. SSH access through the bridge becomes available after Phase 3.

---

## Phase 4: Tunnel Configuration

This is where the L2 bridge gets built. These scripts must run in order — script 11 needs the WireGuard public key generated by script 10.

### Step 9: Configure L2 VPN VSI

**What this does:** On the L2 VPN VSI:
1. Installs WireGuard and bridge utilities
2. Creates the WireGuard tunnel (wg0)
3. Creates the VXLAN tunnel (vxlan0) inside WireGuard
4. Bridges ens3 + vxlan0 into br0 (this briefly drops SSH — the script handles it)
5. Deploys the /32 route daemon (systemd service)
6. Configures TEE+DROP iptables rules for VSI→VM traffic

```bash
bash scripts/build/10-configure-l2vpn-vsi.sh
```

**Expected output (key lines):**
```
[PASS]  VXLAN bridge configured successfully
[PASS]  Route daemon running — 2 /32 routes active
[PASS]  TEE+DROP configured: 3 TEE rules on <secondary-iface>
[INFO]  L2 VPN VSI configuration complete
[INFO]    WireGuard: 192.168.20.4 → 10.134.159.122 (port 51820)
[INFO]    VXLAN: 172.16.255.1 → 172.16.255.2 (VNI 100, MTU 8800, over WireGuard)
[INFO]  VPC WireGuard public key (needed for script 11):
[INFO]    c5upoyGN...
```

**Verify:**
```bash
# Check bridge is up
ssh -i state/l2ext_key ubuntu@192.168.20.4 "sudo bridge link show"

# Check route daemon
ssh -i state/l2ext_key ubuntu@192.168.20.4 "sudo systemctl status l2vpn-route-daemon"

# Check /32 routes exist
ssh -i state/l2ext_key ubuntu@192.168.20.4 "ip route show | grep '/32 via'"
```

**If it fails:**
- **SSH timeout during bridge setup:** The script waits 15s for SSH to recover after bridging ens3. If your network is slower, the script may time out. Re-run it — the setup is idempotent.
- **Route daemon not active:** Check `journalctl -u l2vpn-route-daemon` on the VSI. Usually a metadata service or trusted profile issue.

---

### Step 10: Configure VMware Tunnel

**What this does:** On the VMware L2 VPN Host:
1. Installs WireGuard and bridge utilities
2. Creates the WireGuard tunnel (wg0) and peers with the VPC side
3. Creates the VXLAN tunnel + bridge (ens224 + vxlan0 → br0)
4. Adds static ARP entries for VPC Subnet A VSIs on the VMware bridge and VMs
5. Disables ICMP redirects

```bash
bash scripts/build/11-configure-vmware-tunnel.sh
```

**Expected output (key lines):**
```
[PASS]  WireGuard tunnel UP
[PASS]  VMware-side VXLAN bridge configured
[INFO]    Static ARP: VPC Subnet A VSIs → VPC br0 MAC on all VMware hosts
```

**Verify:**
```bash
# Ping across the WireGuard tunnel (from VPC VSI)
ssh -i state/l2ext_key ubuntu@192.168.20.4 "ping -c 3 172.16.255.2"

# Ping a VMware VM across the full bridge (from L2 VPN VSI)
ssh -i state/l2ext_key ubuntu@192.168.20.4 "ping -c 3 192.168.10.50"
```

Both should show 0% packet loss. If the WireGuard ping fails but the tunnel was UP, check that the Transit Gateway is routing 10.134.159.120/29 (classic VLAN 832) correctly via the BCR.

**If it fails:**
- **SSH to VMware fails:** The script connects via jump host (`-J ubuntu@192.168.20.4`). Make sure the WireGuard tunnel from step 10 is up and 10.134.159.122 is reachable from the L2 VPN VSI.
- **WireGuard tunnel not UP:** Check that security group allows UDP 51820 inbound (step 05). Verify the VMware host firewall isn't blocking it.
- **Bridge ping fails:** WireGuard may be up but VXLAN is misconfigured. Check `bridge fdb show dev vxlan0` on both sides.

---

## Phase 5: Testing

### Run All Tests

The test suite verifies every layer of the stack.

```bash
bash scripts/test/run-all.sh
```

**What each stage tests:**

| Stage | What it checks | Pass criteria |
|-------|---------------|---------------|
| 01 - Tunnel | WireGuard connectivity (172.16.255.x) | 0% packet loss |
| 02 - Bridge FDB | MAC learning across the bridge | Dynamic MAC entries on vxlan0 port |
| 03 - ARP Verify | ARP resolution for VMware VMs from VPC | ARP replies received |
| 04 - E2E Ping | Full path: VPC ↔ VMware via bridge | Ping from L2 VPN VSI to VMware VMs succeeds |
| 05 - VXLAN Health | WireGuard handshake, VXLAN counters, bridge ports | All counters non-zero, ports attached |

**Expected output:**
```
[PASS]  Stage 1 PASSED: WireGuard tunnel healthy
[PASS]  Stage 2 PASSED: Bridge FDB has learned MACs
[PASS]  Stage 3 PASSED: ARP resolution working
[PASS]  Stage 4 PASSED: End-to-end ping working
[PASS]  Stage 5 PASSED: WireGuard, VXLAN, and bridge healthy
```

All stages should show `PASSED`. If any stage fails, the output shows the specific check that failed — fix that before continuing.

### Migration Test (Optional)

This test simulates migrating VM-A from VMware to VPC — powers off the VM, provisions a new VSI with the same IP, and runs iperf3 to compare tunnel vs local bandwidth.

```bash
bash scripts/test/run-all.sh --with-migration
```

This adds stage 06 which takes several minutes (VSI provisioning + bandwidth tests). Expected bandwidth:
- Pre-migration (through tunnel): 200-400 Mbps
- Post-migration (VPC local): 2-5 Gbps

---

## Phase 6: Teardown

### Full Teardown

Deletes all resources in reverse dependency order — VMware VMs, NSX objects, VPC VSIs, subnets, routes, VPC, SSH key, and trusted profile.

```bash
bash scripts/build/99-teardown.sh
```

**Expected output:**
```
[INFO]  Deleting trusted profile: Profile-...
[INFO]  Cleaning up VMware VMs
[INFO]  Deleted VMware VM: l2vpn-host
[INFO]  Deleted VMware VM: vm-a
[INFO]  Deleted VMware VM: vm-b
[INFO]  Deleting instance: 02b7_... (l2ext-test-vsi-2)
[INFO]  Deleting instance: 02b7_... (l2ext-test-vsi-1)
[INFO]  Deleting instance: 02b7_... (l2ext-l2vpn-vsi)
...
[INFO]  Teardown complete
```

The script waits for dependencies (e.g., instances must be deleted before subnets). Total time is typically 2-3 minutes.

### Partial Teardown

If you only want to tear down part of the environment:

**Tear down tunnel only (keep VPC resources):**
```bash
# Remove bridge and WireGuard on VPC side
ssh -i state/l2ext_key ubuntu@192.168.20.4 "sudo systemctl stop l2vpn-route-daemon; sudo ip link del br0; sudo ip link del wg0"

# Remove bridge and WireGuard on VMware side (via jump host)
ssh -i state/l2ext_key -J ubuntu@192.168.20.4 ubuntu@10.134.159.122 "sudo ip link del br0; sudo ip link del wg0"
```
Then re-run scripts 10 and 11 to rebuild.

**Tear down VPC only (keep VMware):**
```bash
# Delete VPC resources (VSIs, subnets, routes, VPC)
# The teardown script handles this — but skip the VMware section by
# removing the VMware VMs from state/resources.env first
```

---

## Recovery and Re-Running

### Scripts Are Idempotent

Every provisioning script checks whether the resource already exists before creating it. You can safely re-run any script without duplicating resources. This means:

- **If a script fails partway through:** Fix the issue and re-run the same script.
- **If you want to change configuration:** Edit `scripts/build/00-vpc.conf` and re-run the affected script.
- **If you're unsure what state you're in:** Re-run from the failed step onward.

### Resuming From a Specific Step

If you stopped partway through (e.g., closed your terminal), you can resume from any step. The `state/resources.env` file tracks all created resource IDs. As long as this file exists, subsequent scripts know what was already created.

```bash
# Check what's been created
cat state/resources.env

# Resume from step 5 (for example)
bash scripts/build/05-security-groups.sh
bash scripts/build/06-l2vpn-vsi-provision.sh
# ... continue from here
```

### Common Recovery Scenarios

**WireGuard tunnel went down:**
```bash
# Re-run tunnel configuration on both sides
bash scripts/build/10-configure-l2vpn-vsi.sh
bash scripts/build/11-configure-vmware-tunnel.sh
```

**Route daemon stopped:**
```bash
ssh -i state/l2ext_key ubuntu@192.168.20.4 "sudo systemctl restart l2vpn-route-daemon"
# Check logs
ssh -i state/l2ext_key ubuntu@192.168.20.4 "sudo journalctl -u l2vpn-route-daemon --no-pager -n 20"
```

**New VSI on Subnet A doesn't have a /32 route:**

The route daemon polls every 60 seconds. Wait one minute, then check:
```bash
ssh -i state/l2ext_key ubuntu@192.168.20.4 "ip route show | grep '/32 via'"
```
If the route still doesn't appear, check the daemon logs for API errors.

**VMware host unreachable from L2 VPN VSI:**

This usually means the Transit Gateway routing is broken. Check:
```bash
# From L2 VPN VSI
ssh -i state/l2ext_key ubuntu@192.168.20.4 "ping -c 3 10.134.159.122"
```
If this fails, the issue is at the TGW/BCR/classic VLAN layer, not the tunnel. Check that the classic VLAN 832 portable subnet (10.134.159.120/29) is routable via the BCR and TGW.
