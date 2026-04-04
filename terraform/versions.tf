terraform {
  required_version = ">= 1.5"

  required_providers {
    ibm = {
      source  = "IBM-Cloud/ibm"
      version = "~> 1.71"
    }
    nsxt = {
      source  = "vmware/nsxt"
      version = "~> 3.6"
    }
    vsphere = {
      source  = "hashicorp/vsphere"
      version = "~> 2.9"
    }
    wireguard = {
      source  = "OJFord/wireguard"
      version = "~> 0.3"
    }
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }
  }
}
