#!/usr/bin/env bash
# Run all L2 behavior tests and report summary

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../../lib/common.sh"

# Don't exit on first failure — we want to run all stages
set +e

declare -A RESULTS
TOTAL=0
PASSED=0
FAILED=0

run_stage() {
  local stage_num="$1" stage_name="$2" stage_script="$3"

  TOTAL=$((TOTAL + 1))
  echo ""
  echo "════════════════════════════════════════════════════════"
  echo "  L2-$stage_num: $stage_name"
  echo "════════════════════════════════════════════════════════"

  if bash "$stage_script"; then
    RESULTS[$stage_num]="PASS"
    PASSED=$((PASSED + 1))
  else
    RESULTS[$stage_num]="FAIL"
    FAILED=$((FAILED + 1))
  fi
}

# Run all L2 behavior tests
run_stage 00 "Prerequisite Verification"      "${SCRIPT_DIR}/l2-00-setup.sh"
run_stage 01 "ARP Proxy Behavior"             "${SCRIPT_DIR}/l2-01-arp-proxy.sh"
run_stage 02 "Broadcast Suppression"          "${SCRIPT_DIR}/l2-02-broadcast.sh"
run_stage 03 "Multicast Suppression"          "${SCRIPT_DIR}/l2-03-multicast.sh"
run_stage 04 "Gratuitous ARP Propagation"     "${SCRIPT_DIR}/l2-04-garp.sh"
run_stage 05 "Raw L2 / Custom Ethertype"      "${SCRIPT_DIR}/l2-05-raw-frames.sh"

# Tests that modify VNI config (require API access)
if [[ "${1:-}" == "--skip-api" ]]; then
  echo ""
  log_info "Stages 06-10 skipped — use without --skip-api to include API-dependent tests"
else
  run_stage 06 "Secondary IPs (Guest-Only)"     "${SCRIPT_DIR}/l2-06-secondary-ip-guest.sh"
  run_stage 07 "Secondary IPs (API-Reserved)"   "${SCRIPT_DIR}/l2-07-secondary-ip-api.sh"
  run_stage 08 "MAC Address Validation"          "${SCRIPT_DIR}/l2-08-mac-validation.sh"
  run_stage 09 "802.1Q VLAN Tagging"             "${SCRIPT_DIR}/l2-09-vlan-tags.sh"
  run_stage 10 "IP Spoofing Flag Effects"        "${SCRIPT_DIR}/l2-10-ip-spoofing.sh"
fi

run_stage 11 "TTL / Hop Count Analysis"        "${SCRIPT_DIR}/l2-11-ttl-analysis.sh"

# Print summary
echo ""
echo "════════════════════════════════════════════════════════"
echo "  L2 BEHAVIOR TEST RESULTS"
echo "════════════════════════════════════════════════════════"

declare -A STAGE_NAMES
STAGE_NAMES[00]="Prerequisite Verification"
STAGE_NAMES[01]="ARP Proxy Behavior"
STAGE_NAMES[02]="Broadcast Suppression"
STAGE_NAMES[03]="Multicast Suppression"
STAGE_NAMES[04]="Gratuitous ARP Propagation"
STAGE_NAMES[05]="Raw L2 / Custom Ethertype"
STAGE_NAMES[06]="Secondary IPs (Guest-Only)"
STAGE_NAMES[07]="Secondary IPs (API-Reserved)"
STAGE_NAMES[08]="MAC Address Validation"
STAGE_NAMES[09]="802.1Q VLAN Tagging"
STAGE_NAMES[10]="IP Spoofing Flag Effects"
STAGE_NAMES[11]="TTL / Hop Count Analysis"

for i in 00 01 02 03 04 05 06 07 08 09 10 11; do
  result="${RESULTS[$i]:-SKIP}"
  name="${STAGE_NAMES[$i]}"
  pad=$((38 - ${#name}))
  dots=$(printf '.%.0s' $(seq 1 $pad))
  case "$result" in
    PASS) echo -e "  L2-$i: $name $dots  ${GREEN}PASS${NC}" ;;
    FAIL) echo -e "  L2-$i: $name $dots  ${RED}FAIL${NC}" ;;
    SKIP) echo -e "  L2-$i: $name $dots  ${YELLOW}SKIP${NC}" ;;
  esac
done

echo ""
echo "  Total: $TOTAL | Passed: $PASSED | Failed: $FAILED"
echo "════════════════════════════════════════════════════════"

exit "$FAILED"
