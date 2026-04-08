# ── Credentials (from environment: TF_VAR_*) ──

variable "ibmcloud_api_key" {
  type      = string
  sensitive = true
}

variable "vcenter_ip" {
  type = string
}

variable "vcenter_username" {
  type = string
}

variable "vcenter_password" {
  type      = string
  sensitive = true
}

variable "nsx_manager_ip" {
  type = string
}

variable "nsx_manager_username" {
  type = string
}

variable "nsx_manager_password" {
  type      = string
  sensitive = true
}

# ── IBM Cloud VPC ──

variable "region" {
  type    = string
  default = "eu-de"
}

variable "zone" {
  type    = string
  default = "eu-de-1"
}

variable "resource_group_name" {
  type    = string
  default = "l2ext-rg"
}

variable "vpc_name" {
  type    = string
  default = "l2ext-vpc"
}

variable "subnet_a_name" {
  type    = string
  default = "l2ext-subnet-a"
}

variable "subnet_a_cidr" {
  type    = string
  default = "192.168.10.0/24"
}

variable "subnet_b_name" {
  type    = string
  default = "l2ext-subnet-b"
}

variable "subnet_b_cidr" {
  type    = string
  default = "192.168.20.0/24"
}

variable "sg_name" {
  type    = string
  default = "l2ext-sg"
}

# ── L2 VPN VSI ──

variable "l2vpn_vsi_name" {
  type    = string
  default = "l2ext-l2vpn-vsi"
}

variable "l2vpn_profile" {
  type    = string
  default = "cx2-2x4"
}

variable "l2vpn_image_name" {
  type    = string
  default = "ibm-ubuntu-22-04"
}

# ── Test VSIs ──

variable "test_vsi_1_name" {
  type    = string
  default = "l2ext-test-vsi-1"
}

variable "test_vsi_2_name" {
  type    = string
  default = "l2ext-test-vsi-2"
}

# ── Transit Gateway ──

variable "tgw_name" {
  type    = string
  default = "tgw-de"
}

# ── WireGuard ──

variable "wg_port" {
  type    = number
  default = 51820
}

variable "wg_vpc_ip" {
  type    = string
  default = "172.16.255.1/30"
}

variable "wg_vmw_ip" {
  type    = string
  default = "172.16.255.2/30"
}

variable "wg_vpc_ip_plain" {
  type    = string
  default = "172.16.255.1"
}

variable "wg_vmw_ip_plain" {
  type    = string
  default = "172.16.255.2"
}

# ── VXLAN ──

variable "vxlan_vni" {
  type    = number
  default = 100
}

variable "vxlan_port" {
  type    = number
  default = 4789
}

# ── MTU (jumbo frames) ──

variable "jumbo_frames" {
  type    = bool
  default = true
}

variable "underlay_mtu" {
  type    = number
  default = 9000
}

variable "wg_mtu" {
  type    = number
  default = 8940
}

variable "vxlan_mtu" {
  type    = number
  default = 8800
}

# ── VMware L2 VPN Host ──

variable "vmware_l2vpn_host_ip" {
  type    = string
  default = "10.134.159.122"
}

variable "vmware_l2vpn_host_name" {
  type    = string
  default = "l2vpn-host"
}

variable "vmware_vm_a_ip" {
  type    = string
  default = "192.168.10.50"
}

variable "vmware_vm_b_ip" {
  type    = string
  default = "192.168.10.60"
}

variable "vmware_vm_a_name" {
  type    = string
  default = "vm-a"
}

variable "vmware_vm_b_name" {
  type    = string
  default = "vm-b"
}

variable "vmware_ova_url" {
  type    = string
  default = "https://cloud-images.ubuntu.com/jammy/current/jammy-server-cloudimg-amd64.ova"
}

variable "vmware_datastore" {
  type    = string
  default = "vsanDatastore"
}

variable "vmware_resource_pool" {
  type    = string
  default = "IBMCloud/host/vcsvsan/Resources"
}

# ── NSX-T ──

variable "nsx_t0_gateway" {
  type    = string
  default = "T0-workload-vcsvsan"
}

variable "nsx_t1_gateway" {
  type    = string
  default = "l2ext-t1"
}

variable "nsx_overlay_tz" {
  type    = string
  default = "vcsvsan-tz-vm-overlay"
}

variable "classic_transport_portgroup" {
  type    = string
  default = "l2ext-classic-transport"
}

variable "classic_transport_subnet" {
  type    = string
  default = "10.134.159.120/29"
}

variable "classic_transport_gateway" {
  type    = string
  default = "10.134.159.121"
}

variable "nsx_segment_workload" {
  type    = string
  default = "l2ext-192-168-10-0"
}

variable "nsx_segment_workload_gw" {
  type    = string
  default = "192.168.10.1/24"
}

variable "nsx_t0_locale_service" {
  type    = string
  default = "T0-workload-vcsvsan-SR"
}

variable "nsx_t0_private_uplink_ip" {
  type        = string
  description = "T0 private uplink IP for SNAT rules (discovered from T0 interfaces)"
}

variable "nsx_t0_public_snat_ip" {
  type        = string
  description = "Dedicated public SNAT IP on T0 (not the uplink interface IP)"
}

# ── Reserved IPs for infrastructure (static) ──
# VMware VM IPs (.50, .60, etc.) are auto-managed by the route daemon —
# it discovers them from the bridge neighbor table and creates VNI reservations dynamically.

variable "reserved_ips" {
  type = map(string)
  default = {
    "l2ext-vmware-253" = "192.168.10.253"
    "l2ext-bridge-254" = "192.168.10.254"
  }
}
