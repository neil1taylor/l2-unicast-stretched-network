# Deploy a stretched L2 network from VMware to IBM Cloud VPC

<!-- evidence: none -->

Stretch one layer 2 subnet from VMware into IBM Cloud VPC with bash scripts so VMs keep their IP addresses. Part 1 of 2: build the VPC side.

By the end of the two parts you will have:

- A VMware workload segment (192.168.10.0/24) stretched into an IBM Cloud VPC through a WireGuard and VXLAN tunnel.
- An L2 VPN virtual server instance (VSI) in the VPC, with a route daemon that keeps VMware IP addresses reachable.
- Two test VSIs in the VPC and two VMs in VMware that reach each other across the tunnel.
- A passing test run for every layer of the stack.

Each step tells you what it does, what to run, what to check, and what to do if it fails. This page covers steps 1 to 6; [part 2](tutorial-part-2.md) covers steps 7 to 12, cleanup and recovery. For the technical deep dive (traffic flows, VPC fabric behavior, troubleshooting), see the design pages in the L2 stretched network guides, which are also in the repository at [design.md](https://github.com/neil1taylor/l2-unicast-stretched-network/blob/main/design.md).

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

### Get the scripts

Every step runs a script from the public repository [neil1taylor/l2-unicast-stretched-network](https://github.com/neil1taylor/l2-unicast-stretched-network). Clone it and run every command in this tutorial from the root of the clone:

```bash
git clone https://github.com/neil1taylor/l2-unicast-stretched-network.git
cd l2-unicast-stretched-network
```

The scripts keep the IDs of the resources they create in `state/resources.env` in the clone, so later steps find them. The `state/` folder is git-ignored.

### Quick check

Run the prerequisite script to validate everything at once:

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

Create a `.env` file in the root of the clone. The scripts read the credentials from it. The file is git-ignored and must never be committed.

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
- [ ] **VPN access** to the VPC, so your workstation can reach 192.168.20.0/24 over SSH. This tutorial does not create the VPN
- [ ] **Network segments available**: 192.168.10.0/24 (workload), 192.168.20.0/24 (VPC transit), and a classic VLAN with a portable subnet for the tunnel transport (the scripts were written with VLAN 832, 10.134.159.120/29)

### Configuration

Open `scripts/build/00-vpc.conf`. Every script reads its settings from this file. The file ships with the values in the table, which are those of the environment the scripts were written for. Change each setting in the table that differs in your environment:

| Setting | Default | What to put |
|---|---|---|
| `REGION`, `ZONE` | `eu-de`, `eu-de-1` | The region and zone of your VPC |
| `TGW_NAME` | `tgw-de` | The name of your existing Transit Gateway |
| `VMWARE_L2VPN_HOST_IP` | `10.134.159.122` | The address the L2 VPN Host gets on the classic transport VLAN |
| `CLASSIC_TRANSPORT_SUBNET`, `CLASSIC_TRANSPORT_GATEWAY` | `10.134.159.120/29`, `10.134.159.121` | The portable subnet of that VLAN and its gateway |
| `NSX_T0_GATEWAY`, `NSX_OVERLAY_TZ` | `T0-workload-vcsvsan`, `vcsvsan-tz-vm-overlay` | The names of your NSX T0 gateway and overlay transport zone |
| `VMWARE_DATASTORE`, `VMWARE_CLUSTER` | empty | Leave empty to use the ones the script finds in vCenter |

Jumbo frames are disabled by default (`JUMBO_FRAMES="false"`, MTU 1500 on the underlay). If your Transit Gateway and VMware underlay support MTU 9000, enable them in the same file:
```bash
# In scripts/build/00-vpc.conf
JUMBO_FRAMES="true"
```

In the rest of this tutorial, `<vmware-host-ip>` means the value of `VMWARE_L2VPN_HOST_IP`.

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
[INFO]  Adding SG rule: inbound icmp_tcp_udp from <vmware-host-ip>/32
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

The VSI gets its address from Subnet B. The script stores it as `L2VPN_PRIVATE_IP` in `state/resources.env`. This tutorial uses 192.168.20.4, the address the VSI received when the scripts were written. If yours differs, use yours in every `ssh` command that follows.

**If it fails:**
- **Instance creation fails:** Check that the image name (`ibm-ubuntu-22-04`) and profile (`cx2-2x4`) exist in your region: `ibmcloud is images --visibility public | grep ubuntu`
- **IP spoofing fails:** The script uses the VPC REST API directly. Check that the IAM token is valid (re-run `ibmcloud login`).

## Next steps

Continue with [Connect and test a stretched L2 network from VMware to VPC](tutorial-part-2.md), which starts at Step 7.
