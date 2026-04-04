# Generate WireGuard key pairs for both sides — no on-host key exchange needed

resource "wireguard_asymmetric_key" "vpc" {}

resource "wireguard_asymmetric_key" "vmware" {}
