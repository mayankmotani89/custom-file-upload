#!/usr/bin/env bash
# Phase 5: Build Docker images, push to ECR, deploy ECS services + auto-scaling
# Fargate tasks are placed in the VPC configured in deploy-config.env (cx-dev-vpc).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
CONFIG_FILE="$SCRIPT_DIR/config.env"
DEPLOY_CONFIG="$SCRIPT_DIR/deploy-config.env"

# Load dev VPC defaults (may be overridden by config.env written during phase 1)
if [ -f "$DEPLOY_CONFIG" ]; then
  # shellcheck disable=SC1090
  source "$DEPLOY_CONFIG"
fi

source "$CONFIG_FILE"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/vpc-lookup.sh"

STACK_NAME="custom-file-upload-fargate"
ECR_REGISTRY="$ACCOUNT_ID.dkr.ecr.$REGION.amazonaws.com"
TAG="${DEPLOY_TAG:-latest}"

echo "=============================================="
echo "Phase 5: Building and Deploying Fargate Services"
echo "=============================================="
echo ""
echo "ECR Registry: $ECR_REGISTRY"
echo "Image tag: $TAG"

# Resolve VPC / subnet / public IP settings
echo ""
echo "Step 1: Resolving Fargate VPC networking..."
resolve_fargate_networking
VPC_ID="$FARGATE_VPC_ID"
SUBNET_IDS="$FARGATE_SUBNET_IDS"
ASSIGN_PUBLIC_IP="$FARGATE_ASSIGN_PUBLIC_IP"

echo "  VPC:              $VPC_ID"
echo "  Subnets:          $SUBNET_IDS"
echo "  AssignPublicIp:   $ASSIGN_PUBLIC_IP"

# Deploy CloudFormation stack first (creates ECR repos and ECS cluster)
echo ""
echo "Step 2: Deploying CloudFormation stack (ECR + ECS skeleton): $STACK_NAME ..."

STACK_STATUS=$(aws cloudformation describe-stacks \
  --stack-name "$STACK_NAME" --region "$REGION" \
  --query 'Stacks[0].StackStatus' --output text 2>/dev/null || echo "DOES_NOT_EXIST")

if [ "$STACK_STATUS" = "DOES_NOT_EXIST" ]; then
  echo "Initial deploy — using placeholder image URIs..."
  PLACEHOLDER="public.ecr.aws/nginx/nginx:stable-alpine"
  aws cloudformation deploy \
    --template-file "$ROOT_DIR/cloudformation/05-fargate.yaml" \
    --stack-name "$STACK_NAME" \
    --capabilities CAPABILITY_NAMED_IAM \
    --region "$REGION" \
    --parameter-overrides \
      FoundationStackName="$FOUNDATION_STACK_NAME" \
      TaskRunnerImageUri="$PLACEHOLDER" \
      SalesforceUploaderImageUri="$PLACEHOLDER" \
      VpcId="$VPC_ID" \
      SubnetIds="$SUBNET_IDS" \
      AssignPublicIp="$ASSIGN_PUBLIC_IP"
fi

TASK_RUNNER_REPO=$(aws cloudformation describe-stacks \
  --stack-name "$STACK_NAME" --region "$REGION" \
  --query "Stacks[0].Outputs[?OutputKey=='TaskRunnerEcrRepoUri'].OutputValue" \
  --output text)

SALESFORCE_UPLOADER_REPO=$(aws cloudformation describe-stacks \
  --stack-name "$STACK_NAME" --region "$REGION" \
  --query "Stacks[0].Outputs[?OutputKey=='SalesforceUploaderEcrRepoUri'].OutputValue" \
  --output text)

echo "Task Runner ECR: $TASK_RUNNER_REPO"
echo "Salesforce Uploader ECR: $SALESFORCE_UPLOADER_REPO"

echo ""
echo "Step 3: Authenticating Docker to ECR..."
aws ecr get-login-password --region "$REGION" | \
  docker login --username AWS --password-stdin "$ECR_REGISTRY"

echo ""
echo "Step 4: Building task-runner image..."
docker build -t "custom-file-upload-task-runner:$TAG" \
  "$ROOT_DIR/fargate/task-runner"

docker tag "custom-file-upload-task-runner:$TAG" "$TASK_RUNNER_REPO:$TAG"
echo "Pushing task-runner to ECR..."
docker push "$TASK_RUNNER_REPO:$TAG"

echo ""
echo "Step 5: Building salesforce-uploader image..."
docker build -t "custom-file-upload-salesforce-uploader:$TAG" \
  "$ROOT_DIR/fargate/salesforce-uploader"

docker tag "custom-file-upload-salesforce-uploader:$TAG" "$SALESFORCE_UPLOADER_REPO:$TAG"
echo "Pushing salesforce-uploader to ECR..."
docker push "$SALESFORCE_UPLOADER_REPO:$TAG"

echo ""
echo "Step 6: Updating CloudFormation stack with production images..."
aws cloudformation deploy \
  --template-file "$ROOT_DIR/cloudformation/05-fargate.yaml" \
  --stack-name "$STACK_NAME" \
  --capabilities CAPABILITY_NAMED_IAM \
  --region "$REGION" \
  --no-fail-on-empty-changeset \
  --parameter-overrides \
    FoundationStackName="$FOUNDATION_STACK_NAME" \
    TaskRunnerImageUri="$TASK_RUNNER_REPO:$TAG" \
    SalesforceUploaderImageUri="$SALESFORCE_UPLOADER_REPO:$TAG" \
    VpcId="$VPC_ID" \
    SubnetIds="$SUBNET_IDS" \
    AssignPublicIp="$ASSIGN_PUBLIC_IP"

# Append to config (remove prior fargate block if re-deploying)
grep -v '^# Fargate\|^export FARGATE_\|^export DEPLOY_VPC\|^export TASK_RUNNER\|^export SALESFORCE_UPLOADER' "$CONFIG_FILE" > "${CONFIG_FILE}.tmp" 2>/dev/null || cp "$CONFIG_FILE" "${CONFIG_FILE}.tmp"
mv "${CONFIG_FILE}.tmp" "$CONFIG_FILE"

cat >> "$CONFIG_FILE" <<EOF

# Fargate (added by 05-deploy-fargate.sh)
export FARGATE_STACK_NAME="$STACK_NAME"
export DEPLOY_VPC_ID="$VPC_ID"
export DEPLOY_VPC_NAME="${DEPLOY_VPC_NAME:-cx-dev-vpc}"
export FARGATE_SUBNET_IDS="$SUBNET_IDS"
export FARGATE_ASSIGN_PUBLIC_IP="$ASSIGN_PUBLIC_IP"
export TASK_RUNNER_REPO="$TASK_RUNNER_REPO"
export SALESFORCE_UPLOADER_REPO="$SALESFORCE_UPLOADER_REPO"
EOF

ECS_CLUSTER="custom-file-upload-cluster"

echo ""
echo "=============================================="
echo "Phase 5 Test Gates"
echo "=============================================="
echo ""
echo "1. Checking ECS services are RUNNING..."
aws ecs describe-services \
  --cluster "$ECS_CLUSTER" \
  --services custom-file-upload-task-runner custom-file-upload-salesforce-uploader \
  --region "$REGION" \
  --query 'services[*].{Name:serviceName,Status:status,Running:runningCount,Desired:desiredCount}' \
  --output table

echo ""
echo "2. End-to-end test: upload clean file and track through to completion..."
echo "   Run a fresh presign + upload using the API URL: $API_URL"
echo "   Then poll GET $API_URL/files/{fileId} and watch status transition to 'completed'"
echo ""
echo "3. Check CloudWatch logs for task-runner:"
echo "   aws logs tail /ecs/custom-file-upload-task-runner --follow --region $REGION"
echo ""
echo "=============================================="
echo "Phase 5 COMPLETE"
echo "ECS Cluster: $ECS_CLUSTER"
echo "VPC: $VPC_ID | Subnets: $SUBNET_IDS"
echo "=============================================="
