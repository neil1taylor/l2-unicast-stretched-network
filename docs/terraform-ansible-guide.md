# Deploy a stretched L2 network with Terraform and Ansible

<!-- evidence: none -->

Deploy the stretched L2 network between VMware and IBM Cloud VPC with Terraform and Ansible, as an alternative to the numbered bash scripts.

By the end of this guide you will have:

- All VPC, Transit Gateway, NSX and vSphere resources created by one Terraform apply.
- WireGuard, the VXLAN bridge and the route daemon configured on both sides by Ansible.
- The same environment as the bash-script tutorial, removable with `make destroy`.

![Stretched network between VMware and IBM Cloud VPC](images/tutorial-stretched-network.drawio.svg)

[Download the diagram](images/tutorial-stretched-network.drawio.svg). Bold items are what this guide creates. Grey items already exist. Key: 1 the L2 VPN VSI bridges Subnet B; 2 WireGuard and VXLAN cross the Transit Gateway; 3 the L2 VPN Host joins the NSX segment; 4 test VSIs and VMs share 192.168.10.0/24.

Both approaches produce the same result. The Terraform and Ansible path adds declarative infrastructure management and automatic dependency ordering.

## Terms used in this guide

- **Terraform:** a tool that creates infrastructure from declared resources and keeps its state.
- **Ansible:** a tool that configures hosts over SSH from playbooks.
- **L2 VPN VSI:** the VPC virtual server instance that bridges VPC Subnet B to the tunnel.
- **Transit Gateway:** the IBM Cloud service that connects the VPC to the VMware network.
- **NSX T0 gateway:** the VMware NSX router that connects to the IBM Cloud private and public networks.
- **SNAT:** source network address translation, used here so workload VMs can reach the IBM Cloud private network.
- **Route daemon:** a service on the L2 VPN VSI that reserves VMware IP addresses in the VPC.

## Before you begin

### Get the repository

The Terraform code, the Ansible playbooks, the `Makefile` and the helper scripts are in the public repository [neil1taylor/l2-unicast-stretched-network](https://github.com/neil1taylor/l2-unicast-stretched-network). Clone it and run every command in this guide from the root of the clone:

```bash
git clone https://github.com/neil1taylor/l2-unicast-stretched-network.git
cd l2-unicast-stretched-network
```

The guide reads your credentials from a `.env` file in the root of the clone. Its contents are listed in step 1 of the [stretched network tutorial](https://github.com/neil1taylor/l2-unicast-stretched-network/blob/main/docs/tutorial.md).

### Tools

Install these before starting:

```bash
# Terraform (>= 1.5)
brew install terraform

# Ansible
brew install ansible

# IBM Cloud CLI (for test scripts only — Terraform uses the API directly)
brew install ibmcloud-cli
```

### Existing Infrastructure

The following must already exist before running Terraform:

- **Transit Gateway** (named `tgw-de` in the defaults; set `tgw_name` if yours differs) with connectivity to the VMware environment
- **VMware vCenter** and **NSX Manager** accessible from your workstation (via VPN)
- **T0 gateway** (named `T0-workload-vcsvsan` in the defaults; set `nsx_t0_gateway` if yours differs) with private and public uplinks configured
- **VPN access** to reach VPC private IPs and the VMware management network

### NSX T0 Discovery

You need two values from the existing T0 gateway that Terraform cannot auto-discover:

1. **T0 private uplink IP** — the IP on the BCR-facing private uplink interface
2. **T0 public SNAT IP** — the dedicated public IP used for SNAT (not the uplink interface IP)

To find these, check the NSX Manager UI or run:

```bash
# Source credentials
source .env

# The name of your T0 gateway, as set in nsx_t0_gateway
T0_NAME="T0-workload-vcsvsan"

NSX_AUTH=$(echo -n "${NSX_Manager_username}:${NSX_Manager_password}" | base64)
NSX_URL="https://${NSX_Manager_IP_address}"

# Private uplink IP
curl -sk "${NSX_URL}/policy/api/v1/infra/tier-0s/${T0_NAME}/locale-services/${T0_NAME}-SR/interfaces" \
  -H "Authorization: Basic $NSX_AUTH" | jq '.results[] | select(.display_name | test("private-uplink")) | .subnets[0].ip_addresses[0]'

# Public SNAT IP (from existing non-l2ext NAT rules)
curl -sk "${NSX_URL}/policy/api/v1/infra/tier-0s/${T0_NAME}/nat/USER/nat-rules" \
  -H "Authorization: Basic $NSX_AUTH" | jq '[.results[] | select(.action=="SNAT") | .translated_network] | unique'
```

## Step 1: Set credentials

Terraform reads credentials from environment variables prefixed with `TF_VAR_`. Create a wrapper script that maps your existing `.env` values to those variables:

```bash
# Create terraform/env.sh (this file is gitignored)
cat > terraform/env.sh <<'EOF'
#!/usr/bin/env bash
# Maps .env credentials to Terraform variables
source "$(dirname "$0")/../.env"

export TF_VAR_ibmcloud_api_key="$IC_API_KEY"
export TF_VAR_vcenter_ip="$vCenter_IP_address"
export TF_VAR_vcenter_username="$vCenter_username"
export TF_VAR_vcenter_password="$vCenter_password"
export TF_VAR_nsx_manager_ip="$NSX_Manager_IP_address"
export TF_VAR_nsx_manager_username="$NSX_Manager_username"
export TF_VAR_nsx_manager_password="$NSX_Manager_password"
EOF

chmod +x terraform/env.sh
```

Source it before running any Terraform or Make commands:

```bash
source terraform/env.sh
```

## Step 2: Set T0 SNAT variables

Edit `terraform/terraform.tfvars` and uncomment the last two lines with your discovered values:

```hcl
nsx_t0_private_uplink_ip = "<t0-private-uplink-ip>"   # the private uplink IP you found
nsx_t0_public_snat_ip    = "<t0-public-snat-ip>"       # the dedicated public SNAT IP you found
```

## Step 3: Review defaults

All tuneable parameters are in `terraform/terraform.tfvars`. The defaults match the current bash script configuration (`scripts/build/00-vpc.conf`). Review and adjust if needed:

| Parameter | Default | Purpose |
|-----------|---------|---------|
| `region` | `eu-de` | IBM Cloud region |
| `zone` | `eu-de-1` | Availability zone |
| `tgw_name` | `tgw-de` | Existing Transit Gateway name |
| `subnet_a_cidr` | `192.168.10.0/24` | Workload subnet (overlapping) |
| `subnet_b_cidr` | `192.168.20.0/24` | Transit subnet |
| `jumbo_frames` | `true` | Enable 9000 MTU on underlay |
| `vmware_l2vpn_host_ip` | `10.134.159.122` | L2 VPN Host classic VLAN transport IP |
| `vmware_vm_a_ip` | `192.168.10.50` | Workload VM A IP |
| `vmware_vm_b_ip` | `192.168.10.60` | Workload VM B IP |
| `nsx_t0_gateway` | `T0-workload-vcsvsan` | Existing T0 gateway name |

## Quick start: one command

```bash
source terraform/env.sh
make apply
```

This runs three phases:
1. `terraform apply` — provisions all infrastructure (~15 min)
2. `gen-inventory.sh` — generates Ansible inventory from Terraform outputs
3. `ansible-playbook site.yml` — configures WireGuard, VXLAN, bridge on all hosts (~10 min)

## Run it step by step

For a first run, work through Steps 4 to 9 so you can check each stage.

## Step 4: Initialise Terraform

```bash
source terraform/env.sh
make init
```

Downloads the IBM Cloud, NSX-T, vSphere, WireGuard, and TLS providers.

## Step 5: Review the plan

```bash
make plan
```

Shows what Terraform will create (~40 resources). Check for errors — common issues:
- Missing `TF_VAR_*` variables → source `terraform/env.sh`
- T0 gateway not found → check `nsx_t0_gateway` in `terraform.tfvars`
- TGW not found → check `tgw_name` in `terraform.tfvars`

## Step 6: Provision infrastructure

```bash
make apply-infra
```

Creates all IBM Cloud VPC and VMware/NSX resources, then generates the Ansible inventory. Takes ~15 minutes. At the end you'll see:

```
Ansible inventory generated:
  ansible/inventory/hosts.yml
  ansible/group_vars/all.yml
  SSH key: state/tf_l2ext_key
  Test VSI 1: 192.168.10.5
  Test VSI 2: 192.168.10.6
```

## Step 7: Verify SSH access

Before running Ansible, confirm you can reach the L2 VPN VSI:

```bash
ssh -i state/tf_l2ext_key -o StrictHostKeyChecking=no ubuntu@<L2VPN_IP> hostname
```

`<L2VPN_IP>` is the address of the L2 VPN VSI. The inventory output from step 6 shows it, or run:

```bash
terraform -chdir=terraform output l2vpn_private_ip
```

## Step 8: Configure hosts

```bash
make apply-config
```

Runs the Ansible playbooks:
- **Play 1**: VPC L2 VPN VSI — packages, WireGuard, VXLAN bridge, systemd persistence, route daemon, TEE+DROP
- **Play 2**: VMware L2 VPN Host — packages, WireGuard, VXLAN bridge (via SSH jump through VPC VSI)
- **Play 3**: Update VPC persistence config with VMware peer info
- **Play 4-5**: Static ARP entries on VMware hosts

Note: Play 1 will briefly lose SSH connectivity when the bridge is formed (ens3 joins br0). Ansible handles this automatically with `async` + `wait_for_connection`.

## Step 9: Run the tests

Run the test suite from the bash-script tutorial:

```bash
bash scripts/test/run-all.sh
```

Or with migration tests:

```bash
bash scripts/test/run-all.sh --with-migration
```

## Clean up

### Full teardown

```bash
make destroy
```

This runs:
1. `ansible-playbook teardown.yml` — stops services, tears down bridge/VXLAN/WireGuard on both sides
2. `terraform destroy` — deletes all infrastructure in reverse dependency order

### Infrastructure only (skip Ansible teardown)

If the VMs are already unreachable:

```bash
make destroy-infra
```

## Re-running

### Re-run configuration only

If infrastructure is already provisioned and you need to re-apply configuration (e.g., after a reboot):

```bash
make apply-config
```

### Re-run infrastructure only

If you changed Terraform variables:

```bash
make apply-infra
```

Terraform applies only the delta — unchanged resources are left alone.

## Troubleshooting

### Terraform plan shows unexpected changes

Run `terraform -chdir=terraform plan` and inspect the diff. Common causes:
- API version drift (VPC API version is pinned in `data.tf`)
- NSX segment visibility delay (vSphere data sources may fail on first run if segments take >30s to appear in vCenter)

### Ansible SSH failures

```bash
# Test VPC VSI access directly
ssh -i state/tf_l2ext_key -o StrictHostKeyChecking=no ubuntu@<L2VPN_IP> hostname

# Test VMware access via jump host (`<vmware-host-ip>` is `vmware_l2vpn_host_ip` in `terraform.tfvars`)
ssh -i state/tf_l2ext_key -o StrictHostKeyChecking=no \
  -o ProxyJump=ubuntu@<L2VPN_IP> ubuntu@<vmware-host-ip> hostname
```

If VPC VSI is unreachable, check:
- VPN is connected
- Security group allows SSH (port 22 from 0.0.0.0/0 is included)
- VSI is running: `terraform -chdir=terraform state show ibm_is_instance.l2vpn`

### Bridge setup fails

Check the bridge setup log on the VSI:

```bash
ssh -i state/tf_l2ext_key ubuntu@<L2VPN_IP> sudo cat /tmp/vxlan-bridge.log
```

### Route daemon not running

```bash
ssh -i state/tf_l2ext_key ubuntu@<L2VPN_IP> sudo journalctl -u l2vpn-route-daemon -n 50
```

Common issues:
- Metadata service not enabled → check `terraform state show ibm_is_instance.l2vpn`
- Trusted profile not linked → check `terraform state show ibm_iam_trusted_profile_claim_rule.vsi`

### WireGuard tunnel not passing traffic

```bash
# Check WireGuard status on VPC side
ssh -i state/tf_l2ext_key ubuntu@<L2VPN_IP> sudo wg show

# Ping VMware over tunnel
ssh -i state/tf_l2ext_key ubuntu@<L2VPN_IP> ping -c 3 172.16.255.2
```

If handshake shows but no traffic: check security group allows UDP 51820, and that the TGW prefix filter permits Subnet B (192.168.20.0/24).

## Architecture Reference

```
make apply
  │
  ├── terraform apply              ← All infrastructure
  │     ├── IBM Cloud: VPC, subnets, VSIs, VNIs, TGW, routing, IAM
  │     ├── NSX-T: T1 gateway, segments, MAC discovery, SNAT rules
  │     ├── vSphere: OVA template, l2vpn-host, vm-a, vm-b
  │     └── WireGuard: key pairs (both sides)
  │
  ├── gen-inventory.sh             ← Terraform outputs → Ansible inventory
  │
  └── ansible-playbook site.yml    ← All on-host configuration
        ├── VPC L2 VPN VSI: WireGuard → VXLAN → bridge → systemd → route daemon → TEE+DROP
        ├── VMware L2VPN Host: WireGuard → VXLAN → bridge
        └── VMware VMs: static ARP entries
```

## Comparison with Bash Scripts

| Aspect | Bash scripts (`scripts/build/`) | Terraform + Ansible |
|--------|--------------------------------|-------------------|
| Run command | 11 scripts in sequence | `make apply` |
| Teardown | `bash scripts/build/99-teardown.sh` | `make destroy` |
| State | `state/resources.env` (key-value) | `terraform.tfstate` (full resource graph) |
| Idempotency | Hand-rolled check-before-create | Built into Terraform + Ansible |
| Dependency order | Numbered scripts (manual) | Automatic (resource references) |
| Retry/backoff | Hand-rolled polling loops | Built into providers |
| VNI operations | Raw VPC REST API | Native Terraform resources |
| WireGuard keys | Generated on-host, exchanged between scripts 10-11 | Generated in Terraform, deployed by Ansible |

Both approaches are maintained in the repository.
