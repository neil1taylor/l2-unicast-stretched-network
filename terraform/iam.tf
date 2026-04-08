# Trusted profile for route daemon — authenticates via instance identity (no API key)

resource "ibm_iam_trusted_profile" "route_daemon" {
  name        = "l2ext-route-daemon"
  description = "Route and VMware IP daemon on L2 VPN VSI — manages /32 routes, VNI reservations, and TEE+DROP rules"
}

# Compute resource rule: links profile to the L2 VPN VSI instance
resource "ibm_iam_trusted_profile_claim_rule" "vsi" {
  profile_id = ibm_iam_trusted_profile.route_daemon.id
  type       = "Profile-CR"
  cr_type    = "VSI"

  conditions {
    claim    = "instance_id"
    operator = "EQUALS"
    value    = ibm_is_instance.l2vpn.id
  }
}

# IAM policy: Editor on VPC service (allows listing instances, creating/attaching VNIs,
# managing reserved IPs for auto-scaling VMware VM IP management)
resource "ibm_iam_trusted_profile_policy" "vpc_editor" {
  profile_id = ibm_iam_trusted_profile.route_daemon.id
  roles      = ["Editor"]

  resources {
    service = "is"
  }
}

# IAM policy: Viewer on Resource Controller (allows referencing resource groups when creating VNIs)
resource "ibm_iam_trusted_profile_policy" "resource_controller_viewer" {
  profile_id = ibm_iam_trusted_profile.route_daemon.id
  roles      = ["Viewer"]

  resources {
    service = "resource-controller"
  }
}
