# Connect and test a stretched L2 network from VMware to VPC

<!-- evidence: none -->

Create the trusted profile, routes and test VSIs, configure both tunnel ends and run the tests. Part 2 of 2; it starts at Step 7.

![Diagram: steps 7 to 12 build a trusted profile, an egress custom route, test VSIs, the L2 VPN VSI configuration and the VMware tunnel, which connect through the Transit Gateway.](images/tutorial-part-2.drawio.svg)

[Download the diagram](images/tutorial-part-2.drawio.svg) to edit it in draw.io. Bold names are built in steps 7 to 12; grey exists already. The numbers match the key in the diagram, which names the step for each item.

By the end of the two parts you will have:

- A VMware workload segment (192.168.10.0/24) stretched into an IBM Cloud VPC through a WireGuard and VXLAN tunnel.
- An L2 VPN virtual server instance (VSI) in the VPC, with a route daemon that keeps VMware IP addresses reachable.
- Two test VSIs in the VPC and two VMs in VMware that reach each other across the tunnel.
- A passing test run for every layer of the stack.

For the technical deep dive (traffic flows, VPC fabric behavior, troubleshooting), see the design pages in the L2 stretched network guides, which are also in the repository at [design.md](https://github.com/neil1taylor/l2-unicast-stretched-network/blob/main/design.md).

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

- Run every command from the root of the clone of [neil1taylor/l2-unicast-stretched-network](https://github.com/neil1taylor/l2-unicast-stretched-network), as in part 1. `<vmware-host-ip>` means `VMWARE_L2VPN_HOST_IP` in `scripts/build/00-vpc.conf`. The commands use 192.168.20.4 for the L2 VPN VSI; use `L2VPN_PRIVATE_IP` from `state/resources.env` if yours differs.
- [Deploy a stretched L2 network from VMware to IBM Cloud VPC](tutorial.md) (part 1), steps 1 to 6, completed: the SSH key, VMware setup, VPC and subnets, Transit Gateway connection, security groups and L2 VPN VSI exist.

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
  l2ext-egress-via-l2vpn: 0.0.0.0/0 → 192.168.20.4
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

Both show 0% packet loss. If the WireGuard ping fails but the tunnel was UP, check that the Transit Gateway is routing the classic transport subnet (`CLASSIC_TRANSPORT_SUBNET` in `00-vpc.conf`) correctly via the BCR, the backbone router of the classic network.

**If it fails:**
- **SSH to VMware fails:** The script connects via jump host (`-J ubuntu@192.168.20.4`). Make sure the WireGuard tunnel from step 10 is up and `<vmware-host-ip>` is reachable from the L2 VPN VSI.
- **WireGuard tunnel not UP:** Check that security group allows UDP 51820 inbound (script 05). Verify the VMware host firewall isn't blocking it.
- **Bridge ping fails:** WireGuard may be up but VXLAN is misconfigured. Check `bridge fdb show dev vxlan0` on both sides.

## Step 12: Run all tests

The test suite verifies every layer of the stack.

```bash
bash scripts/test/run-all.sh
```

The table lists what each stage tests.

| Stage | What it checks |
|---|---|
| 1 - WireGuard + VXLAN Bridge | The tunnel and bridge connect the two sides |
| 2 - Bridge FDB Verification | The bridge learns MAC addresses across the tunnel |
| 3 - Routing Health | The route daemon runs, /32 routes and policy routing exist, proxy ARP is on and the default route is correct |
| 4 - ARP Suppression | The bridge answers ARP locally from its cache |
| 5 - End-to-End Ping (VMware VMs) | The L2 VPN VSI and the test VSIs reach the VMware VMs |
| 6 - End-to-End TCP (VMware VMs) | TCP connections between VPC and the VMware VMs work |
| 7 - Internet via VMware T1/T0 | Internet traffic leaves through the VMware T1 and T0 gateways, and the external address is the T0 source NAT address |
| 8 - WireGuard/VXLAN/Bridge Health | The WireGuard handshake, the VXLAN counters and the bridge ports are healthy |

The summary at the end lists each stage with `PASS`, `FAIL` or `SKIP`. If a stage shows `FAIL`, the output before the summary names the check that failed; fix that before continuing. Stage 9 shows `SKIP` unless you run the migration test.

### Migration test (optional)

This test simulates migrating VM-A from VMware to VPC — powers off the VM, provisions a new VSI with the same IP, and runs iperf3 to compare tunnel vs local bandwidth.

```bash
bash scripts/test/run-all.sh --with-migration
```

This adds stage 9, which takes several minutes (VSI provisioning and bandwidth tests). The script prints the iperf3 bandwidth through the tunnel before the move, the bandwidth inside the VPC after it, and the ratio between them. The test passes when VM-A and VM-B are reachable after the move. The bandwidth figures depend on the instance profile and are not checked.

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
ssh -i state/l2ext_key -J ubuntu@192.168.20.4 ubuntu@<vmware-host-ip> "sudo ip link del br0; sudo ip link del wg0"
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
ssh -i state/l2ext_key ubuntu@192.168.20.4 "ping -c 3 <vmware-host-ip>"
```
If this fails, the issue is at the TGW/BCR/classic VLAN layer, not the tunnel. Check that the classic portable subnet (`CLASSIC_TRANSPORT_SUBNET` in `00-vpc.conf`) is routable via the BCR and TGW.

