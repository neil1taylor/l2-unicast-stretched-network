# Deploy a stretched L2 network from VMware to IBM Cloud VPC

Stretch one layer 2 subnet from VMware into IBM Cloud VPC with bash scripts, so VMs keep their IP addresses while you migrate them one by one.

By the end of this tutorial you will have:

- A VMware workload segment (192.168.10.0/24) stretched into an IBM Cloud VPC through a WireGuard and VXLAN tunnel.
- An L2 VPN virtual server instance (VSI) in the VPC, with a route daemon that keeps VMware IP addresses reachable.
- Two test VSIs in the VPC and two VMs in VMware that reach each other across the tunnel.
- A passing test run for every layer of the stack.

Each step tells you what it does, what to run, what to check, and what to do if it fails. For the technical deep dive (traffic flows, VPC fabric behavior, troubleshooting), see [design.md](../design.md).

![Stretched network between VMware and IBM Cloud VPC](images/tutorial-stretched-network.drawio.svg)

[Download the diagram](images/tutorial-stretched-network.drawio.svg). Bold items are what this tutorial creates. Grey items already exist. The numbers match the key below.

1. The L2 VPN VSI joins Subnet B to a bridge, `br0`.
2. WireGuard and VXLAN carry the bridged frames through the Transit Gateway.
3. The L2 VPN Host in VMware joins the NSX workload segment to the same tunnel.
4. Test VSIs on Subnet A and VMs in VMware reach each other with the same 192.168.10.0/24 addresses.

## Terms used in this tutorial

- **L2 stretched network:** one layer 2 subnet that exists in two places, here VMware and VPC.
- **VSI:** a virtual server instance, an IBM Cloud VPC virtual machine.
- **Transit Gateway (TGW):** the IBM Cloud service that connects the VPC to the VMware network over private IP addresses.
- **WireGuard:** an encrypted UDP tunnel. It carries the VXLAN traffic between the two sides.
- **VXLAN:** a way to carry layer 2 frames inside UDP packets. Here it runs inside the WireGuard tunnel.
- **Bridge (`br0`):** a Linux software switch that joins the VPC network interface and the VXLAN tunnel into one layer 2 segment.
- **NSX T1 and T0 gateways:** VMware NSX routers. The T1 is the default gateway of the stretched segment, and the T0 connects to the IBM Cloud private and public networks.
- **Route daemon:** a service on the L2 VPN VSI that finds VMware IP addresses and reserves them in the VPC so the VPC fabric delivers traffic to the VSI.
- **Trusted profile:** an IBM Cloud IAM identity that a VSI uses to call the VPC API without a stored API key.

## Before you begin

Make sure you have everything ready. Missing a prerequisite mid-deployment is the most common cause of wasted time.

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

If everything passes, skip ahead to [Step 1: Generate SSH key](#step-1-generate-ssh-key). The sections below explain what the script checks and how to install anything that's missing.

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

## Step 1: Generate SSH Key

**What this does:** Creates an SSH key pair (`state/l2ext_key`) that will be used for all VSI and VMware host access.

```bash
bash scripts/build/02-generate-ssh-key.sh
```

The expected output is:
```
[INFO]  SSH key setup complete
```

To check the result, run:
```bash
ls -la state/l2ext_key state/l2ext_key.pub
```
Both files exist, and the private key has `600` permissions.

**If it fails:** Check that the `state/` directory exists. The script creates it if needed, but permissions issues on the parent directory can cause problems.

## Step 2: Set up VMware

**What this does:** Configures the VMware side — creates the NSX T1 gateway (`l2ext-t1`), workload and transport segments, enables the MAC discovery profile (required for the bridge to work), deploys the L2 VPN Host VM and workload VMs (VM-A, VM-B) from an Ubuntu OVA.

This is the longest step. It downloads an OVA, deploys three VMs, and waits for them to boot.

```bash
bash scripts/build/01-setup-vmware.sh
```

The script prints one `[PASS]` line for each item it completes and ends with an `[INFO]` line saying the step is complete. A `[FAIL]` line names the check that failed.

To check the result, run:
```bash
# Check VMs are visible in vCenter
govc vm.info vm-a vm-b l2vpn-host
```
All three VMs show `poweredOn`.

**If it fails:**
- **OVA download fails:** Check internet access from your workstation. You can download the OVA manually and place it in the path shown in the error.
- **VM deployment fails:** Check that the datastore and cluster in `scripts/build/00-vpc.conf` are correct, or leave them empty for auto-discovery.
- **MAC discovery profile fails:** NSX API credentials may be wrong. Check `NSX_Manager_IP_address`, `NSX_Manager_username`, `NSX_Manager_password` in `.env`.

## Step 3: VPC and Subnets

**What this does:** Creates the VPC (`l2ext-vpc`), Subnet A (192.168.10.0/24 for workload), Subnet B (192.168.20.0/24 for transit), and uploads the SSH key to IBM Cloud.

```bash
bash scripts/build/03-vpc-provision.sh
```

The expected output is:
```
[INFO]  Logged in successfully
[INFO]  VPC created: r010-...
[INFO]  Subnet created: 02b7-... (l2ext-subnet-a)
[INFO]  Subnet created: 02b7-... (l2ext-subnet-b)
[INFO]  SSH key uploaded: r010-...
[INFO]  VPC provisioning complete
```

To check the result, run:
```bash
ibmcloud is vpcs | grep l2ext
ibmcloud is subnets | grep l2ext-subnet
```

**If it fails:** Usually an API key or region issue. Check `IC_API_KEY` in `.env` and `REGION` in `scripts/build/00-vpc.conf`.

---

## Step 4: Transit Gateway Connection

**What this does:** Adds the VPC to the existing Transit Gateway (`tgw-de`) with prefix filters. A deny-by-default filter with an explicit permit for Subnet B (192.168.20.0/24) ensures only the transit subnet is advertised — not the overlapping workload subnet.

```bash
bash scripts/build/04-tgw-connection.sh
```

The expected output is:
```
[INFO]  TGW connection created
[INFO]  Prefix filter added: permit 192.168.20.0/24
```

To check the result, run:
```bash
ibmcloud tg connections tgw-de --output json | jq '.[] | select(.name | contains("l2ext"))'
```

**If it fails:** Check that the Transit Gateway name matches `TGW_NAME` in `scripts/build/00-vpc.conf` and that the VPC was created by script 03.

---

## Step 5: Security Groups

**What this does:** Creates a named security group (`l2ext-sg`) and adds inbound rules to allow WireGuard (UDP 51820) from the VMware host, ICMP for testing, and TCP/UDP from VPC CIDRs. Must run before the VSI provisioning step so the VSI can be assigned to this SG.

```bash
bash scripts/build/05-security-groups.sh
```

The expected output is:
```
[INFO]  Creating security group 'l2ext-sg'
[INFO]  Security group created: r010-...
[INFO]  Adding SG rule: inbound icmp_tcp_udp from 10.134.159.122/32
[INFO]  Adding SG rule: inbound icmp from 0.0.0.0/0
```

To check the result, run:
```bash
ibmcloud is security-group l2ext-sg --output json | jq '.id'
```

**If it fails:** Check that `state/resources.env` has a valid `VPC_ID` from script 03.

---

## Step 6: L2 VPN VSI

**What this does:** Creates the L2 VPN VSI on Subnet B. This is the VPC-side bridge endpoint — all traffic between VPC and VMware flows through it. Also enables IP spoofing on the VNI (required for forwarding bridged frames with non-VSI source IPs). Also serves as the SSH jump host for reaching VMware.

```bash
bash scripts/build/06-l2vpn-vsi-provision.sh
```

The expected output is:
```
[INFO]  Instance created: 02b7_...
[INFO]  Instance 02b7_... is running
[INFO]  L2 VPN VSI provisioning complete
[INFO]    IP: 192.168.20.4
[INFO]    IP spoofing: enabled
```

To check the result, run:
```bash
# SSH to the VSI (via VPN)
ssh -i state/l2ext_key ubuntu@192.168.20.4 "hostname"
```
The command prints the VSI hostname. If SSH times out, check your VPN connection.

**If it fails:**
- **Instance creation fails:** Check that the image name (`ibm-ubuntu-22-04`) and profile (`cx2-2x4`) exist in your region: `ibmcloud is images --visibility public | grep ubuntu`
- **IP spoofing fails:** The script uses the VPC REST API directly. Check that the IAM token is valid (re-run `ibmcloud login`).

---

## Step 7: Trusted Profile

**What this does:** Creates an IBM Cloud Trusted Profile bound to the L2 VPN VSI. This lets the route daemon (deployed later) authenticate to the VPC API using instance identity — no API key stored on the VSI. Also enables the metadata service on the VSI.

```bash
bash scripts/build/07-trusted-profile.sh
```

The script prints one `[PASS]` line for each item it completes and ends with an `[INFO]` line saying the step is complete. A `[FAIL]` line names the check that failed.

To check the result, run:
```bash
ibmcloud iam trusted-profiles | grep l2vpn-route-daemon
```

**If it fails:** The most common issue is that the L2 VPN VSI ID in `state/resources.env` doesn't match a real instance. Re-run script 06 if the VSI was deleted and recreated.

---

## Step 8: Custom Routes

**What this does:** Creates an egress custom route on Subnet A: `0.0.0.0/0 → L2 VPN VSI`. This steers all traffic from Subnet A VSIs through the L2 VPN VSI, which bridges it to VMware. The NSX T1 gateway (192.168.10.1) becomes the default gateway for the entire stretched segment.

```bash
bash scripts/build/08-custom-routes.sh
```

The expected output is:
```
[INFO]  Routing table created: ...
[INFO]  Subnet A now uses routing table ...
[INFO]  Egress route created: ...
[INFO]  Routes on Subnet A routing table:
  egress-via-l2vpn: 0.0.0.0/0 → 192.168.20.4
```

To check the result, run:
```bash
# Check the routing table is associated with Subnet A
ibmcloud is subnet l2ext-subnet-a --output json | jq -r '.routing_table.name'

# Check the egress route exists
ibmcloud is vpc-routing-table-routes l2ext-vpc l2ext-egress-rt --output json | jq -r '.[] | "\(.name): \(.destination) → \(.next_hop.address)"'
```
The subnet shows routing table `l2ext-egress-rt`, and the route shows `l2ext-egress-via-l2vpn: 0.0.0.0/0 → 192.168.20.4`.

**If it fails:** Check that `L2VPN_PRIVATE_IP` is set in `state/resources.env` (from script 06). If the L2 VPN VSI was recreated with a different IP, re-run this script to update the route's next hop.

---

## Step 9: Test VSIs

**What this does:** Creates test VSIs on Subnet A (l2ext-test-vsi-1, l2ext-test-vsi-2). These are used to verify the stretched network works — they simulate workload VSIs that have migrated from VMware to VPC.

```bash
bash scripts/build/09-test-vsi-provision.sh
```

The expected output is:
```
[INFO]  Test VSI provisioning complete
```

To check the result, run:
```bash
ibmcloud is instances | grep l2ext-test-vsi
```
Both show `running`.

```bash
# SSH to test VSIs (via VPN)
ssh -i state/l2ext_key ubuntu@$(grep TEST_VSI_1_IP state/resources.env | cut -d= -f2) "hostname"
ssh -i state/l2ext_key ubuntu@$(grep TEST_VSI_2_IP state/resources.env | cut -d= -f2) "hostname"
```

**If it fails:**
- **Instance creation fails:** Same causes as Step 6 — check the image name and profile exist in your region.
- **SSH times out:** The test VSIs are on Subnet A (192.168.10.0/24). Until the tunnel is configured (Steps 10 and 11), you can only reach them via VPN if your VPN routes include that subnet. SSH access through the bridge becomes available after Step 11.

Steps 10 and 11 build the L2 bridge. Run them in order — script 11 needs the WireGuard public key generated by script 10.

## Step 10: Configure L2 VPN VSI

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

The script prints one `[PASS]` line for each item it completes and ends with an `[INFO]` line saying the step is complete. A `[FAIL]` line names the check that failed.

To check the result, run:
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

## Step 11: Configure VMware Tunnel

**What this does:** On the VMware L2 VPN Host:
1. Installs WireGuard and bridge utilities
2. Creates the WireGuard tunnel (wg0) and peers with the VPC side
3. Creates the VXLAN tunnel + bridge (ens224 + vxlan0 → br0)
4. Enables proxy ARP on br0 so VMware hosts can resolve VPC VSI IPs
5. Disables ICMP redirects

```bash
bash scripts/build/11-configure-vmware-tunnel.sh
```

The script prints one `[PASS]` line for each item it completes and ends with an `[INFO]` line saying the step is complete. A `[FAIL]` line names the check that failed.

To check the result, run:
```bash
# Ping across the WireGuard tunnel (from VPC VSI)
ssh -i state/l2ext_key ubuntu@192.168.20.4 "ping -c 3 172.16.255.2"

# Ping a VMware VM across the full bridge (from L2 VPN VSI)
ssh -i state/l2ext_key ubuntu@192.168.20.4 "ping -c 3 192.168.10.50"
```

Both show 0% packet loss. If the WireGuard ping fails but the tunnel was UP, check that the Transit Gateway is routing 10.134.159.120/29 (classic VLAN 832) correctly via the BCR.

**If it fails:**
- **SSH to VMware fails:** The script connects via jump host (`-J ubuntu@192.168.20.4`). Make sure the WireGuard tunnel from step 10 is up and 10.134.159.122 is reachable from the L2 VPN VSI.
- **WireGuard tunnel not UP:** Check that security group allows UDP 51820 inbound (script 05). Verify the VMware host firewall isn't blocking it.
- **Bridge ping fails:** WireGuard may be up but VXLAN is misconfigured. Check `bridge fdb show dev vxlan0` on both sides.

## Step 12: Run all tests

The test suite verifies every layer of the stack.

```bash
bash scripts/test/run-all.sh
```

The table lists what each stage tests.

| Stage | What it checks | Pass criteria |
|-------|---------------|---------------|
| 01 - Tunnel | WireGuard connectivity (172.16.255.x) | 0% packet loss |
| 02 - Bridge FDB | MAC learning across the bridge | Dynamic MAC entries on vxlan0 port |
| 03 - ARP Verify | ARP resolution for VMware VMs from VPC | ARP replies received |
| 04 - E2E Ping | Full path: VPC ↔ VMware via bridge | Ping from L2 VPN VSI to VMware VMs succeeds |
| 05 - VXLAN Health | WireGuard handshake, VXLAN counters, bridge ports | All counters non-zero, ports attached |

The script prints one `[PASS]` line for each item it completes and ends with an `[INFO]` line saying the step is complete. A `[FAIL]` line names the check that failed.

Every stage shows `PASSED`. If any stage fails, the output shows the specific check that failed — fix that before continuing.

### Migration test (optional)

This test simulates migrating VM-A from VMware to VPC — powers off the VM, provisions a new VSI with the same IP, and runs iperf3 to compare tunnel vs local bandwidth.

```bash
bash scripts/test/run-all.sh --with-migration
```

This adds stage 06 which takes several minutes (VSI provisioning + bandwidth tests). Expected bandwidth:
- Pre-migration (through tunnel): 200-400 Mbps
- Post-migration (VPC local): 2-5 Gbps

---

## Clean up

### Full Teardown

Deletes all resources in reverse dependency order — VMware VMs, NSX objects, VPC VSIs, subnets, routes, VPC, SSH key, and trusted profile.

```bash
bash scripts/build/99-teardown.sh
```

The expected output is:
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

Tear down tunnel only (keep VPC resources)::
```bash
# Remove bridge and WireGuard on VPC side
ssh -i state/l2ext_key ubuntu@192.168.20.4 "sudo systemctl stop l2vpn-route-daemon; sudo ip link del br0; sudo ip link del wg0"

# Remove bridge and WireGuard on VMware side (via jump host)
ssh -i state/l2ext_key -J ubuntu@192.168.20.4 ubuntu@10.134.159.122 "sudo ip link del br0; sudo ip link del wg0"
```
Then re-run scripts 10 and 11 to rebuild.

Tear down VPC only (keep VMware)::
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

# Resume at the security groups (for example)
bash scripts/build/05-security-groups.sh
bash scripts/build/06-l2vpn-vsi-provision.sh
# ... continue from here
```

### Common Recovery Scenarios

#### WireGuard tunnel went down
```bash
# Re-run tunnel configuration on both sides
bash scripts/build/10-configure-l2vpn-vsi.sh
bash scripts/build/11-configure-vmware-tunnel.sh
```

#### Route daemon stopped
```bash
ssh -i state/l2ext_key ubuntu@192.168.20.4 "sudo systemctl restart l2vpn-route-daemon"
# Check logs
ssh -i state/l2ext_key ubuntu@192.168.20.4 "sudo journalctl -u l2vpn-route-daemon --no-pager -n 20"
```

#### New VSI on Subnet A doesn't have a /32 route

The route daemon polls every 60 seconds. Wait one minute, then check:
```bash
ssh -i state/l2ext_key ubuntu@192.168.20.4 "ip route show | grep '/32 via'"
```
If the route still doesn't appear, check the daemon logs for API errors.

#### VMware host unreachable from L2 VPN VSI

This usually means the Transit Gateway routing is broken. Check:
```bash
# From L2 VPN VSI
ssh -i state/l2ext_key ubuntu@192.168.20.4 "ping -c 3 10.134.159.122"
```
If this fails, the issue is at the TGW/BCR/classic VLAN layer, not the tunnel. Check that the classic VLAN 832 portable subnet (10.134.159.120/29) is routable via the BCR and TGW.
