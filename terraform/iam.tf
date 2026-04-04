# Trusted profile for route daemon — authenticates via instance identity (no API key)

resource "ibm_iam_trusted_profile" "route_daemon" {
  name        = "l2ext-route-daemon"
  description = "Route daemon on L2 VPN VSI — polls VPC API for /32 route reconciliation"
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

# IAM policy: Viewer on VPC service (allows listing instances for /32 route reconciliation)
resource "ibm_iam_trusted_profile_policy" "vpc_viewer" {
  profile_id = ibm_iam_trusted_profile.route_daemon.id
  roles      = ["Viewer"]

  resources {
    service = "is"
  }
}
