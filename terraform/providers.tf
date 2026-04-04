provider "ibm" {
  ibmcloud_api_key = var.ibmcloud_api_key
  region           = var.region
}

provider "nsxt" {
  host                 = var.nsx_manager_ip
  username             = var.nsx_manager_username
  password             = var.nsx_manager_password
  allow_unverified_ssl = true
}

provider "vsphere" {
  vsphere_server       = var.vcenter_ip
  user                 = var.vcenter_username
  password             = var.vcenter_password
  allow_unverified_ssl = true
}
