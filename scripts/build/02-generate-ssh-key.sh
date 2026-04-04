#!/usr/bin/env bash
# Generate project-specific SSH keypair and upload to IBM Cloud

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../../lib/common.sh"
source "${SCRIPT_DIR}/../../lib/ibmcloud.sh"
init

KEY_NAME="l2ext-key"
KEY_PATH="${STATE_DIR}/l2ext_key"

# Generate keypair if it doesn't exist
if [[ -f "$KEY_PATH" ]]; then
  log_info "SSH keypair already exists at $KEY_PATH"
else
  log_info "Generating SSH keypair"
  ssh-keygen -t rsa -b 4096 -f "$KEY_PATH" -N "" -C "l2ext-project"
  chmod 600 "$KEY_PATH"
  log_info "Keypair generated at $KEY_PATH"
fi

# Upload public key to IBM Cloud
ic_login
ic_ensure_ssh_key "$KEY_NAME" "${KEY_PATH}.pub"

log_info "SSH key setup complete"
