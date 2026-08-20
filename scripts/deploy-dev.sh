#!/usr/bin/env bash
# Single-script deploy for the AWS dev environment (cx-dev-vpc).
#
# Deploys all 6 phases in sequence using scripts/deploy-config.env for VPC settings.
#
# Usage (from repo root):
#   bash scripts/deploy-dev.sh              # deploy all phases 1–6
#   bash scripts/deploy-dev.sh 1 3          # deploy phases 1 through 3
#
# Prerequisites:
#   - AWS CLI configured (aws sts get-caller-identity)
#   - Docker running (required for phase 5)
#   - zip, curl installed
#
# Environment overrides (optional):
#   DEPLOY_VPC_ID, DEPLOY_VPC_NAME, DEPLOY_SUBNET_IDS, DEPLOY_ASSIGN_PUBLIC_IP, REGION
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
DEPLOY_CONFIG="$SCRIPT_DIR/deploy-config.env"

if [ -f "$DEPLOY_CONFIG" ]; then
  # shellcheck disable=SC1090
  source "$DEPLOY_CONFIG"
fi

START_PHASE="${1:-1}"
END_PHASE="${2:-6}"

echo "=============================================="
echo "Custom File Upload — Dev Environment Deploy"
echo "Version: $(cat "$ROOT_DIR/VERSION" 2>/dev/null || echo unknown)"
echo "VPC:     ${DEPLOY_VPC_NAME:-} (${DEPLOY_VPC_ID:-})"
echo "Region:  ${REGION:-ap-southeast-2}"
echo "Phases:  $START_PHASE → $END_PHASE"
echo "=============================================="
echo ""

command -v aws    >/dev/null 2>&1 || { echo "ERROR: aws CLI not found"; exit 1; }
command -v docker >/dev/null 2>&1 || { echo "ERROR: docker not found (required for Phase 5)"; exit 1; }
command -v zip    >/dev/null 2>&1 || { echo "ERROR: zip not found"; exit 1; }
command -v curl   >/dev/null 2>&1 || { echo "ERROR: curl not found"; exit 1; }

if ! aws sts get-caller-identity --query Account --output text >/dev/null 2>&1; then
  echo "ERROR: AWS credentials not configured."
  echo "  Run: aws configure"
  echo "  Or set AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY / AWS_SESSION_TOKEN"
  exit 1
fi

ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
echo "AWS Account: $ACCOUNT"
echo ""

# Verify target VPC exists before starting
if [ -n "${DEPLOY_VPC_ID:-}" ]; then
  if ! aws ec2 describe-vpcs --vpc-ids "$DEPLOY_VPC_ID" --region "${REGION:-ap-southeast-2}" >/dev/null 2>&1; then
    echo "ERROR: VPC $DEPLOY_VPC_ID not found in ${REGION:-ap-southeast-2}"
    exit 1
  fi
  echo "Target VPC verified: $DEPLOY_VPC_ID"
  echo ""
fi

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

run_phase() {
  local phase=$1
  local script="$SCRIPT_DIR/0${phase}-deploy-$(phase_name "$phase").sh"
  if [ -f "$script" ]; then
    echo ""
    echo ">>> Starting Phase $phase: $(phase_name "$phase")"
    bash "$script"
    echo ">>> Phase $phase complete"
  else
    echo "WARNING: Script not found: $script"
  fi
}

for phase in $(seq "$START_PHASE" "$END_PHASE"); do
  run_phase "$phase"
done

echo ""
echo "=============================================="
echo "Dev deploy completed successfully!"
CONFIG_FILE="$SCRIPT_DIR/config.env"
if [ -f "$CONFIG_FILE" ]; then
  # shellcheck disable=SC1090
  source "$CONFIG_FILE"
  echo ""
  echo "Summary:"
  echo "  Version:   $(cat "$ROOT_DIR/VERSION" 2>/dev/null || echo unknown)"
  echo "  Frontend:  ${CLOUDFRONT_URL:-${FRONTEND_URL:-not deployed}}"
  echo "  API:       ${API_URL:-not deployed}"
  echo "  Table:     ${FILES_TABLE:-not deployed}"
  echo "  Region:    ${REGION:-ap-southeast-2}"
  echo "  VPC:       ${DEPLOY_VPC_NAME:-} (${DEPLOY_VPC_ID:-${FARGATE_VPC_ID:-}})"
  echo "  Subnets:   ${FARGATE_SUBNET_IDS:-auto}"
fi
echo "=============================================="
