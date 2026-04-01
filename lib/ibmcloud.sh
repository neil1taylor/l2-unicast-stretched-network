#!/usr/bin/env bash
# IBM Cloud CLI idempotent wrappers

# Login to IBM Cloud
ic_login() {
  log_info "Logging into IBM Cloud (region: $REGION)"
  ibmcloud login --apikey "$IC_API_KEY" -r "$REGION" -g "$RESOURCE_GROUP" -q
  log_info "Logged in successfully"
}

# Ensure VPC exists, return ID
ic_ensure_vpc() {
  local name="$1"
  local vpc_id

  vpc_id=$(ibmcloud is vpcs --output json 2>/dev/null | jq -r ".[] | select(.name==\"$name\") | .id" | head -1)
  if [[ -n "$vpc_id" ]]; then
    log_info "VPC '$name' already exists: $vpc_id"
  else
    log_info "Creating VPC '$name'"
    vpc_id=$(ibmcloud is vpc-create "$name" --output json | jq -r '.id')
    log_info "VPC created: $vpc_id"
  fi

  save_state "VPC_ID" "$vpc_id"
  echo "$vpc_id"
}

# Ensure subnet exists, return ID
ic_ensure_subnet() {
  local name="$1" vpc_id="$2" cidr="$3" zone="$4"
  local subnet_id

  subnet_id=$(ibmcloud is subnets --output json 2>/dev/null | jq -r ".[] | select(.name==\"$name\" and .vpc.id==\"$vpc_id\") | .id" | head -1)
  if [[ -n "$subnet_id" ]]; then
    log_info "Subnet '$name' already exists: $subnet_id"
  else
    log_info "Creating subnet '$name' ($cidr) in zone $zone"
    subnet_id=$(ibmcloud is subnet-create "$name" "$vpc_id" --zone "$zone" --ipv4-cidr-block "$cidr" --output json | jq -r '.id')
    log_info "Subnet created: $subnet_id"
  fi

  echo "$subnet_id"
}

# Ensure SSH key exists in IBM Cloud, return ID
ic_ensure_ssh_key() {
  local name="$1" pub_key_file="$2"
  local key_id

  key_id=$(ibmcloud is keys --output json 2>/dev/null | jq -r ".[] | select(.name==\"$name\") | .id" | head -1)
  if [[ -n "$key_id" ]]; then
    log_info "SSH key '$name' already exists: $key_id"
  else
    log_info "Uploading SSH key '$name'"
    key_id=$(ibmcloud is key-create "$name" @"$pub_key_file" --output json | jq -r '.id')
    log_info "SSH key uploaded: $key_id"
  fi

  save_state "SSH_KEY_ID" "$key_id"
  echo "$key_id"
}

# Get Ubuntu image ID matching a name pattern
ic_get_image_id() {
  local name_pattern="$1"
  local image_id

  image_id=$(ibmcloud is images --visibility public --output json 2>/dev/null | \
    jq -r "[.[] | select(.name | contains(\"$name_pattern\")) | select(.status==\"available\")] | sort_by(.created_at) | last | .id")

  if [[ -z "$image_id" || "$image_id" == "null" ]]; then
    log_error "No image found matching '$name_pattern'"
    exit 1
  fi

  log_info "Image found: $image_id (pattern: $name_pattern)"
  echo "$image_id"
}

# Ensure instance exists, return ID
ic_ensure_instance() {
  local name="$1" vpc_id="$2" zone="$3" profile="$4" subnet_id="$5" image_id="$6" key_id="$7"
  local instance_id

  instance_id=$(ibmcloud is instances --output json 2>/dev/null | jq -r ".[] | select(.name==\"$name\") | .id" | head -1)
  if [[ -n "$instance_id" ]]; then
    log_info "Instance '$name' already exists: $instance_id"
  else
    log_info "Creating instance '$name' (profile: $profile)"
    instance_id=$(ibmcloud is instance-create "$name" "$vpc_id" "$zone" "$profile" "$subnet_id" \
      --image "$image_id" --keys "$key_id" --output json | jq -r '.id')
    log_info "Instance created: $instance_id"
  fi

  echo "$instance_id"
}

# Wait for instance to reach 'running' status
ic_wait_running() {
  local instance_id="$1"
  local timeout="${2:-300}"
  local interval=10
  local elapsed=0
  local status

  log_info "Waiting for instance $instance_id to reach 'running' (timeout: ${timeout}s)"
  while (( elapsed < timeout )); do
    status=$(ibmcloud is instance "$instance_id" --output json 2>/dev/null | jq -r '.status')
    if [[ "$status" == "running" ]]; then
      log_info "Instance $instance_id is running"
      return 0
    fi
    sleep "$interval"
    elapsed=$((elapsed + interval))
  done

  log_error "Instance $instance_id did not reach 'running' within ${timeout}s (status: $status)"
  exit 1
}

# Get primary NIC ID for an instance
ic_get_nic_id() {
  local instance_id="$1"
  ibmcloud is instance-network-interfaces "$instance_id" --output json 2>/dev/null | jq -r '.[0].id'
}

# Get primary private IP for an instance
ic_get_private_ip() {
  local instance_id="$1"
  ibmcloud is instance "$instance_id" --output json 2>/dev/null | jq -r '.primary_network_interface.primary_ip.address'
}

# Enable IP spoofing on a VNI (virtual network interface)
ic_enable_ip_spoofing() {
  local instance_id="$1" nic_id="$2"
  # Get the VNI ID from the instance's primary network attachment
  local token vni_id
  token=$(ibmcloud iam oauth-tokens --output json 2>/dev/null | jq -r '.iam_token')
  vni_id=$(curl -s "https://${REGION}.iaas.cloud.ibm.com/v1/instances/${instance_id}?version=2026-03-31&generation=2" \
    -H "Authorization: $token" | jq -r '.primary_network_attachment.virtual_network_interface.id')

  if [[ -z "$vni_id" || "$vni_id" == "null" ]]; then
    log_error "Could not find VNI for instance $instance_id"
    return 1
  fi

  log_info "Enabling IP spoofing on VNI $vni_id"
  curl -s -X PATCH "https://${REGION}.iaas.cloud.ibm.com/v1/virtual_network_interfaces/${vni_id}?version=2026-03-31&generation=2" \
    -H "Authorization: $token" \
    -H "Content-Type: application/json" \
    -d '{"allow_ip_spoofing": true}' >/dev/null
  log_info "IP spoofing enabled"
}

# Get default security group for a VPC
ic_get_default_sg() {
  local vpc_id="$1"
  ibmcloud is vpc "$vpc_id" --output json 2>/dev/null | jq -r '.default_security_group.id'
}

# Add security group rule (idempotent — checks for existing matching rule)
ic_ensure_sg_rule() {
  local sg_id="$1" direction="$2" protocol="$3" remote="$4"
  local existing

  existing=$(ibmcloud is security-group-rules "$sg_id" --output json 2>/dev/null | \
    jq -r "[.[] | select(.direction==\"$direction\" and .protocol==\"$protocol\" and .remote.cidr_block==\"$remote\")] | length")

  if [[ "$existing" -gt 0 ]]; then
    log_info "SG rule already exists: $direction $protocol from $remote"
    return 0
  fi

  log_info "Adding SG rule: $direction $protocol from $remote"
  ibmcloud is security-group-rule-add "$sg_id" "$direction" "$protocol" --remote "$remote" --output json >/dev/null
}

# Add security group rule by protocol number (for GRE = 47)
ic_ensure_sg_rule_proto() {
  local sg_id="$1" direction="$2" protocol_num="$3" remote="$4"
  local existing

  existing=$(ibmcloud is security-group-rules "$sg_id" --output json 2>/dev/null | \
    jq -r "[.[] | select(.direction==\"$direction\" and .protocol==\"all\" and .remote.cidr_block==\"$remote\")] | length")

  if [[ "$existing" -gt 0 ]]; then
    log_info "SG rule already exists: $direction proto $protocol_num from $remote"
    return 0
  fi

  log_info "Adding SG rule: $direction protocol $protocol_num from $remote"
  ibmcloud is security-group-rule-add "$sg_id" "$direction" --protocol "$protocol_num" --remote "$remote" --output json >/dev/null
}
