#!/usr/bin/env bash
# Shared functions: logging, .env loading, state management, prereq checks

set -euo pipefail

# Resolve project root (parent of lib/)
PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

log_info()  { echo -e "${BLUE}[INFO]${NC}  $(date +%H:%M:%S) $*" >&2; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC}  $(date +%H:%M:%S) $*" >&2; }
log_error() { echo -e "${RED}[ERROR]${NC} $(date +%H:%M:%S) $*" >&2; }
log_pass()  { echo -e "${GREEN}[PASS]${NC}  $(date +%H:%M:%S) $*" >&2; }
log_fail()  { echo -e "${RED}[FAIL]${NC}  $(date +%H:%M:%S) $*"; }

# Load .env from project root
load_env() {
  local env_file="${PROJECT_ROOT}/.env"
  if [[ ! -f "$env_file" ]]; then
    log_error ".env not found at $env_file"
    exit 1
  fi
  set -a
  # shellcheck disable=SC1090
  source "$env_file"
  set +a
}

# Load scripts/build/00-vpc.conf
load_config() {
  local conf_file="${PROJECT_ROOT}/scripts/build/00-vpc.conf"
  if [[ ! -f "$conf_file" ]]; then
    log_error "scripts/build/00-vpc.conf not found at $conf_file"
    exit 1
  fi
  # shellcheck disable=SC1090
  source "$conf_file"
}

# State management
STATE_DIR="${PROJECT_ROOT}/state"
STATE_FILE="${STATE_DIR}/resources.env"

ensure_state_dir() {
  mkdir -p "$STATE_DIR"
}

save_state() {
  local key="$1" value="$2"
  ensure_state_dir
  if grep -q "^${key}=" "$STATE_FILE" 2>/dev/null; then
    sed -i.bak "s|^${key}=.*|${key}=${value}|" "$STATE_FILE" && rm -f "${STATE_FILE}.bak"
  else
    echo "${key}=${value}" >> "$STATE_FILE"
  fi
}

load_state() {
  if [[ -f "$STATE_FILE" ]]; then
    # shellcheck disable=SC1090
    source "$STATE_FILE"
  fi
}

# Prerequisite checks
require_cmd() {
  local cmd="$1"
  if ! command -v "$cmd" &>/dev/null; then
    log_error "Required command '$cmd' not found. Please install it."
    exit 1
  fi
}

check_prereqs() {
  require_cmd ibmcloud
  require_cmd jq
  require_cmd ssh
  require_cmd scp
  require_cmd curl
}

# Init: load everything
init() {
  load_env
  load_config
  load_state
  check_prereqs
}
