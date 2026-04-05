#!/usr/bin/env bash
# Run all test stages and report summary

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
  shift 3
  local extra_args=("$@")

  TOTAL=$((TOTAL + 1))
  echo ""
  echo "════════════════════════════════════════════════════════"
  echo "  Stage $stage_num: $stage_name"
  echo "════════════════════════════════════════════════════════"

  if bash "$stage_script" "${extra_args[@]}"; then
    RESULTS[$stage_num]="PASS"
    PASSED=$((PASSED + 1))
  else
    RESULTS[$stage_num]="FAIL"
    FAILED=$((FAILED + 1))
  fi
}

# Run stages 1-8 automatically
run_stage 1 "WireGuard + VXLAN Bridge"      "${SCRIPT_DIR}/01-tunnel.sh"
run_stage 2 "Bridge FDB Verification"       "${SCRIPT_DIR}/02-bridge-fdb.sh"
run_stage 3 "Routing Health"                "${SCRIPT_DIR}/03-routing-health.sh"
run_stage 4 "ARP Suppression"               "${SCRIPT_DIR}/04-arp-verify.sh"
run_stage 5 "End-to-End Ping (VMware VMs)"  "${SCRIPT_DIR}/05-e2e-ping.sh"
run_stage 6 "End-to-End TCP (VMware VMs)"   "${SCRIPT_DIR}/06-e2e-tcp.sh"
run_stage 7 "Internet via VMware T1/T0"     "${SCRIPT_DIR}/07-internet-via-vmware.sh"
run_stage 8 "WireGuard/VXLAN/Bridge Health" "${SCRIPT_DIR}/08-vxlan-health.sh"

# Stage 9 is optional — run if --with-migration flag is passed
if [[ "${1:-}" == "--with-migration" ]]; then
  MIGRATION_ARGS=""
  if [[ "${2:-}" == "--no-cleanup" ]]; then
    MIGRATION_ARGS="--no-cleanup"
  fi
  run_stage 9 "VM Migration Simulation" "${SCRIPT_DIR}/09-migration.sh" $MIGRATION_ARGS
else
  echo ""
  log_info "Stage 9 (Migration) skipped — use --with-migration to include"
fi

# Print summary
echo ""
echo "════════════════════════════════════════════════════════"
echo "  TEST RESULTS SUMMARY"
echo "════════════════════════════════════════════════════════"

STAGE_NAMES=(
  [1]="WireGuard + VXLAN Bridge"
  [2]="Bridge FDB Verification"
  [3]="Routing Health"
  [4]="ARP Suppression"
  [5]="End-to-End Ping (VMware VMs)"
  [6]="End-to-End TCP (VMware VMs)"
  [7]="Internet via VMware T1/T0"
  [8]="WireGuard/VXLAN/Bridge Health"
  [9]="VM Migration Simulation"
)

for i in $(seq 1 9); do
  result="${RESULTS[$i]:-SKIP}"
  name="${STAGE_NAMES[$i]}"
  case "$result" in
    PASS) echo -e "  Stage $i: $name $(printf '.%.0s' $(seq 1 $((35 - ${#name}))))  ${GREEN}PASS${NC}" ;;
    FAIL) echo -e "  Stage $i: $name $(printf '.%.0s' $(seq 1 $((35 - ${#name}))))  ${RED}FAIL${NC}" ;;
    SKIP) echo -e "  Stage $i: $name $(printf '.%.0s' $(seq 1 $((35 - ${#name}))))  ${YELLOW}SKIP${NC}" ;;
  esac
done

echo ""
echo "  Total: $TOTAL | Passed: $PASSED | Failed: $FAILED"
echo "════════════════════════════════════════════════════════"

exit "$FAILED"
