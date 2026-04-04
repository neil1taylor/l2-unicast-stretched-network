# Non-secret tuneable parameters
# Credentials come from environment variables: TF_VAR_ibmcloud_api_key, TF_VAR_vcenter_*, TF_VAR_nsx_*

region              = "eu-de"
zone                = "eu-de-1"
resource_group_name = "l2ext-rg"
vpc_name            = "l2ext-vpc"

subnet_a_cidr = "192.168.10.0/24"
subnet_b_cidr = "192.168.20.0/24"

tgw_name = "tgw-de"

jumbo_frames = true
underlay_mtu = 9000
wg_mtu       = 8940
vxlan_mtu    = 8800

vmware_l2vpn_host_ip = "10.134.159.122"
vmware_vm_a_ip       = "192.168.10.50"
vmware_vm_b_ip       = "192.168.10.60"

nsx_t0_gateway       = "T0-workload-vcsvsan"
nsx_t1_gateway       = "l2ext-t1"
nsx_overlay_tz       = "vcsvsan-tz-vm-overlay"
nsx_t0_locale_service = "T0-workload-vcsvsan-SR"

# These must be provided — discovered from existing T0 configuration
# nsx_t0_private_uplink_ip = "10.85.32.68"
# nsx_t0_public_snat_ip    = "158.177.127.5"
