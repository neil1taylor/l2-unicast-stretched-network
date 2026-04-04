#!/usr/bin/env bash
# IBM Cloud CLI idempotent wrappers

VPC_API_VERSION="2026-03-31"

# ── IAM token management (cached with auto-refresh) ──
_IC_TOKEN=""
_IC_TOKEN_EXPIRY=0

# Get a valid IAM token, refreshing if expired or within 60s of expiry.
# Uses ibmcloud CLI oauth-tokens (requires prior ic_login).
ic_token() {
  local now
  now=$(date +%s)
  if [[ -n "$_IC_TOKEN" && "$now" -lt "$_IC_TOKEN_EXPIRY" ]]; then
    echo "$_IC_TOKEN"
    return 0
  fi

  local token_json token expires_in
  token_json=$(ibmcloud iam oauth-tokens --output json 2>/dev/null) || {
    log_error "Failed to refresh IAM token — is ibmcloud logged in?"
    return 1
  }
  token=$(echo "$token_json" | jq -r '.iam_token // empty')
  if [[ -z "$token" ]]; then
    log_error "IAM token response missing iam_token field"
    return 1
  fi

  # IBM Cloud CLI tokens are valid for 60 min; refresh 60s before expiry
  expires_in=3600
  _IC_TOKEN="$token"
  _IC_TOKEN_EXPIRY=$(( now + expires_in - 60 ))

  echo "$token"
}

# ── VPC REST API helper ──
# Usage: vpc_api METHOD PATH [DATA]
# Checks HTTP status, logs errors, exits non-zero on failure.
vpc_api() {
  local method="$1" path="$2" data="${3:-}"
  local token url response body http_code

  token=$(ic_token) || exit 1
  url="https://${REGION}.iaas.cloud.ibm.com${path}"

  # Append version + generation if not already in the path
  if [[ "$url" != *"version="* ]]; then
    if [[ "$url" == *"?"* ]]; then
      url="${url}&version=${VPC_API_VERSION}&generation=2"
    else
      url="${url}?version=${VPC_API_VERSION}&generation=2"
    fi
  fi

  local curl_args=(
    -s
    --connect-timeout 15
    --max-time 60
    -w '\n%{http_code}'
    -H "Authorization: $token"
  )

  if [[ "$method" != "GET" ]]; then
    curl_args+=(-X "$method")
  fi

  if [[ -n "$data" ]]; then
    curl_args+=(-H "Content-Type: application/json" -d "$data")
  fi

  response=$(curl "${curl_args[@]}" "$url") || {
    log_error "curl failed for $method $path"
    return 1
  }

  # Split response: last line is HTTP status code
  http_code=$(echo "$response" | tail -1)
  body=$(echo "$response" | sed '$d')

  if [[ "$http_code" -ge 400 ]]; then
    local err_msg
    err_msg=$(echo "$body" | jq -r '.errors[0].message // .message // "unknown error"' 2>/dev/null)
    log_error "VPC API $method $path → HTTP $http_code: $err_msg"
    return 1
  fi

  echo "$body"
}

# Poll for a resource by name after creation (handles eventual consistency).
# Usage: _ic_poll_by_name <list_cmd> <jq_filter> <resource_label> [timeout_s]
_ic_poll_by_name() {
  local list_cmd="$1" jq_filter="$2" label="$3" timeout="${4:-30}"
  local interval=5 elapsed=0 result

  while (( elapsed < timeout )); do
    sleep "$interval"
    result=$(eval "$list_cmd" 2>/dev/null | jq -r "$jq_filter" | head -1)
    if [[ -n "$result" ]]; then
      echo "$result"
      return 0
    fi
    elapsed=$((elapsed + interval))
  done

  log_error "Failed to find $label after ${timeout}s"
  return 1
}

# Login to IBM Cloud
ic_login() {
  log_info "Logging into IBM Cloud (region: $REGION)"
  # Isolate CLI config per project — prevents concurrent sessions (e.g. two
  # Claude Code windows targeting different resource groups) from stomping
  # on each other's ~/.bluemix/config.json.
  export IBMCLOUD_HOME="${PROJECT_ROOT}/.ibmcloud"
  mkdir -p "$IBMCLOUD_HOME/.bluemix"
  # Symlink plugins from global installation so IS/TG etc. are available
  ln -sfn "$HOME/.bluemix/plugins" "$IBMCLOUD_HOME/.bluemix/plugins"

  # Disable interactive update/version prompts — they break non-interactive commands
  export IBMCLOUD_VERSION_CHECK=false
  export IBMCLOUD_COLOR=false
  ibmcloud config --check-version=false 2>/dev/null || true
  ibmcloud login --apikey "$IC_API_KEY" -r "$REGION" -g "$RESOURCE_GROUP" -q 2>/dev/null || \
    ibmcloud login --apikey "$IC_API_KEY" -r "$REGION" -q

  # Export API key so CLI can auto-reauthenticate if session expires mid-script
  export IBMCLOUD_API_KEY="$IC_API_KEY"

  # Create resource group if it doesn't exist yet
  if ! ibmcloud resource groups --output json 2>/dev/null | jq -e ".[] | select(.name==\"$RESOURCE_GROUP\")" >/dev/null 2>&1; then
    log_info "Creating resource group '$RESOURCE_GROUP'"
    ibmcloud resource group-create "$RESOURCE_GROUP"
  fi
  # Ensure region + resource group are targeted (IS plugin needs explicit target)
  ibmcloud target -r "$REGION" -g "$RESOURCE_GROUP" -q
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
    vpc_id=$(ibmcloud is vpc-create "$name" --output json 2>/dev/null | jq -r '.id // empty')
    if [[ -z "$vpc_id" ]]; then
      vpc_id=$(_ic_poll_by_name \
        "ibmcloud is vpcs --output json" \
        ".[] | select(.name==\"$name\") | .id" \
        "VPC '$name'")
    fi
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
    subnet_id=$(ibmcloud is subnet-create "$name" "$vpc_id" --zone "$zone" --ipv4-cidr-block "$cidr" --output json 2>/dev/null | jq -r '.id // empty')
    if [[ -z "$subnet_id" ]]; then
      subnet_id=$(_ic_poll_by_name \
        "ibmcloud is subnets --output json" \
        ".[] | select(.name==\"$name\" and .vpc.id==\"$vpc_id\") | .id" \
        "Subnet '$name'")
    fi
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
    key_id=$(ibmcloud is key-create "$name" @"$pub_key_file" --output json 2>/dev/null | jq -r '.id // empty')
    if [[ -z "$key_id" ]]; then
      key_id=$(_ic_poll_by_name \
        "ibmcloud is keys --output json" \
        ".[] | select(.name==\"$name\") | .id" \
        "SSH key '$name'")
    fi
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
  local name="$1" vpc_id="$2" zone="$3" profile="$4" subnet_id="$5" image_id="$6" key_id="$7" sg_id="${8:-}"
  local instance_id

  instance_id=$(ibmcloud is instances --output json 2>/dev/null | jq -r ".[] | select(.name==\"$name\") | .id" | head -1)
  if [[ -n "$instance_id" ]]; then
    log_info "Instance '$name' already exists: $instance_id"
  else
    log_info "Creating instance '$name' (profile: $profile)"
    local sg_args=""
    if [[ -n "$sg_id" ]]; then
      sg_args="--sgs $sg_id"
    fi
    # shellcheck disable=SC2086
    instance_id=$(ibmcloud is instance-create "$name" "$vpc_id" "$zone" "$profile" "$subnet_id" \
      --image "$image_id" --keys "$key_id" $sg_args --output json 2>/dev/null | jq -r '.id // empty')
    if [[ -z "$instance_id" ]]; then
      # Fallback: JSON parse failed, poll by name
      instance_id=$(_ic_poll_by_name \
        "ibmcloud is instances --output json" \
        ".[] | select(.name==\"$name\") | .id" \
        "Instance '$name'" 60)
    fi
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
    status=$(ibmcloud is instance "$instance_id" --output json 2>/dev/null | jq -r '.status' 2>/dev/null) || status=""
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
  local result
  result=$(ibmcloud is instance-network-interfaces "$instance_id" --output json 2>/dev/null | jq -r '.[0].id' 2>/dev/null) || true
  if [[ -z "$result" || "$result" == "null" ]]; then
    log_error "Failed to get NIC ID for instance $instance_id"
    return 1
  fi
  echo "$result"
}

# Get primary private IP for an instance
ic_get_private_ip() {
  local instance_id="$1"
  local result
  result=$(ibmcloud is instance "$instance_id" --output json 2>/dev/null | jq -r '.primary_network_interface.primary_ip.address' 2>/dev/null) || true
  if [[ -z "$result" || "$result" == "null" ]]; then
    log_error "Failed to get private IP for instance $instance_id"
    return 1
  fi
  echo "$result"
}

# Enable IP spoofing on a VNI (virtual network interface)
ic_enable_ip_spoofing() {
  local instance_id="$1" nic_id="$2"
  local vni_id
  vni_id=$(ic_get_vni_id "$instance_id")

  log_info "Enabling IP spoofing on VNI $vni_id"
  vpc_api PATCH "/v1/virtual_network_interfaces/${vni_id}" '{"allow_ip_spoofing": true}' >/dev/null
  log_info "IP spoofing enabled"
}

# Get VNI ID for an instance
ic_get_vni_id() {
  local instance_id="$1"
  local vni_id
  vni_id=$(vpc_api GET "/v1/instances/${instance_id}" | jq -r '.primary_network_attachment.virtual_network_interface.id')

  if [[ -z "$vni_id" || "$vni_id" == "null" ]]; then
    log_error "Could not find VNI for instance $instance_id"
    return 1
  fi

  echo "$vni_id"
}

# Disable IP spoofing on a VNI
ic_disable_ip_spoofing() {
  local instance_id="$1"
  local vni_id
  vni_id=$(ic_get_vni_id "$instance_id")

  log_info "Disabling IP spoofing on VNI $vni_id"
  vpc_api PATCH "/v1/virtual_network_interfaces/${vni_id}" '{"allow_ip_spoofing": false}' >/dev/null
  log_info "IP spoofing disabled"
}

# Get IP spoofing state for an instance's VNI (returns "true" or "false")
ic_get_ip_spoofing() {
  local instance_id="$1"
  local vni_id
  vni_id=$(ic_get_vni_id "$instance_id")

  vpc_api GET "/v1/virtual_network_interfaces/${vni_id}" | jq -r '.allow_ip_spoofing'
}

# Reserve a secondary IP on a subnet, bound to a VNI
ic_reserve_secondary_ip() {
  local subnet_id="$1" address="$2" vni_id="$3"
  local result reserved_ip_id

  log_info "Reserving secondary IP $address on subnet $subnet_id for VNI $vni_id"
  result=$(vpc_api POST "/v1/subnets/${subnet_id}/reserved_ips" \
    "{\"address\": \"$address\", \"target\": {\"id\": \"$vni_id\"}}") || return 1

  reserved_ip_id=$(echo "$result" | jq -r '.id')
  if [[ -z "$reserved_ip_id" || "$reserved_ip_id" == "null" ]]; then
    log_error "Failed to reserve IP $address — unexpected response"
    return 1
  fi

  log_info "Reserved IP $address: $reserved_ip_id"
  echo "$reserved_ip_id"
}

# Delete a reserved IP from a subnet
ic_delete_reserved_ip() {
  local subnet_id="$1" reserved_ip_id="$2"

  log_info "Deleting reserved IP $reserved_ip_id from subnet $subnet_id"
  vpc_api DELETE "/v1/subnets/${subnet_id}/reserved_ips/${reserved_ip_id}" >/dev/null
  log_info "Reserved IP deleted"
}

# Get default security group for a VPC
ic_get_default_sg() {
  local vpc_id="$1"
  ibmcloud is vpc "$vpc_id" --output json 2>/dev/null | jq -r '.default_security_group.id'
}

# Ensure named security group exists, return ID
ic_ensure_sg() {
  local name="$1" vpc_id="$2"
  local sg_id
  sg_id=$(ibmcloud is security-groups --output json 2>/dev/null | jq -r ".[] | select(.name==\"$name\" and .vpc.id==\"$vpc_id\") | .id" | head -1)
  if [[ -n "$sg_id" ]]; then
    log_info "Security group '$name' already exists: $sg_id"
  else
    log_info "Creating security group '$name'"
    sg_id=$(ibmcloud is security-group-create "$name" "$vpc_id" --output json 2>/dev/null | jq -r '.id // empty')
    if [[ -z "$sg_id" ]]; then
      sg_id=$(_ic_poll_by_name \
        "ibmcloud is security-groups --output json" \
        ".[] | select(.name==\"$name\" and .vpc.id==\"$vpc_id\") | .id" \
        "Security group '$name'")
    fi
    log_info "Security group created: $sg_id"
  fi
  save_state "SG_ID" "$sg_id"
  echo "$sg_id"
}

# Add security group rule (idempotent — checks for existing matching rule)
ic_ensure_sg_rule() {
  local sg_id="$1" direction="$2" protocol="$3" remote="$4"
  local existing cli_protocol="$protocol"

  # Map convenience alias to valid CLI protocol
  if [[ "$cli_protocol" == "icmp_tcp_udp" ]]; then
    cli_protocol="all"
  fi

  # IBM Cloud API returns "icmp_tcp_udp" for rules created with "all" protocol,
  # so check for both values to avoid creating duplicates
  local proto_filter
  if [[ "$cli_protocol" == "all" ]]; then
    proto_filter='(.protocol=="all" or .protocol=="icmp_tcp_udp")'
  else
    proto_filter=".protocol==\"$cli_protocol\""
  fi

  existing=$(ibmcloud is security-group-rules "$sg_id" --output json 2>/dev/null | \
    jq -r "[.[] | select(.direction==\"$direction\" and $proto_filter and .remote.cidr_block==\"$remote\")] | length") || existing="0"

  if [[ "${existing:-0}" -gt 0 ]]; then
    log_info "SG rule already exists: $direction $cli_protocol from $remote"
    return 0
  fi

  log_info "Adding SG rule: $direction $cli_protocol from $remote"
  ibmcloud is security-group-rule-add "$sg_id" "$direction" "$cli_protocol" --remote "$remote" --output json >/dev/null
}

# Add security group rule by protocol number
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
