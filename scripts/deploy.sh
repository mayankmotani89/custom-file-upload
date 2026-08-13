#!/usr/bin/env bash
# Master deploy script — runs all phases in sequence.
# Each phase must pass its test gate before the next is deployed.
#
# Usage:
#   bash scripts/deploy.sh           # deploy all phases
#   bash scripts/deploy.sh 1 3       # deploy phases 1 through 3
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

START_PHASE="${1:-1}"
END_PHASE="${2:-6}"

echo "=============================================="
echo "Custom File Upload — Full Deploy"
echo "Phases $START_PHASE → $END_PHASE"
echo "=============================================="
echo ""

# Verify prerequisites
command -v aws    >/dev/null 2>&1 || { echo "ERROR: aws CLI not found"; exit 1; }
command -v docker >/dev/null 2>&1 || { echo "ERROR: docker not found (required for Phase 5)"; exit 1; }
command -v zip    >/dev/null 2>&1 || { echo "ERROR: zip not found"; exit 1; }
command -v curl   >/dev/null 2>&1 || { echo "ERROR: curl not found"; exit 1; }

aws sts get-caller-identity --query 'Account' --output text > /dev/null || {
  echo "ERROR: AWS credentials not configured (run 'aws configure' or set env vars)"
  exit 1
}

run_phase() {
  local phase=$1
  local script="$SCRIPT_DIR/0${phase}-deploy-$(phase_name $phase).sh"
  if [ -f "$script" ]; then
    echo ""
    echo ">>> Starting Phase $phase: $(phase_name $phase)"
    bash "$script"
    echo ">>> Phase $phase complete"
  else
    echo "WARNING: Script not found: $script"
  fi
}

phase_name() {
  case $1 in
    1) echo "foundation" ;;
    2) echo "api" ;;
    3) echo "frontend" ;;
    4) echo "file-router" ;;
    5) echo "fargate" ;;
    6) echo "audit" ;;
    *) echo "unknown" ;;
  esac
}

for phase in $(seq "$START_PHASE" "$END_PHASE"); do
  run_phase "$phase"
done

echo ""
echo "=============================================="
echo "All phases deployed successfully!"

# Source config to print summary
CONFIG_FILE="$SCRIPT_DIR/config.env"
if [ -f "$CONFIG_FILE" ]; then
  source "$CONFIG_FILE"
  echo ""
  echo "Summary:"
  echo "  Frontend:  ${FRONTEND_URL:-not deployed yet}"
  echo "  API:       ${API_URL:-not deployed yet}"
  echo "  Table:     ${FILES_TABLE:-not deployed yet}"
  echo "  Region:    ${REGION:-ap-southeast-2}"
fi
echo "=============================================="
