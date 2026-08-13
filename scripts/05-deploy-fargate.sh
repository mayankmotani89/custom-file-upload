#!/usr/bin/env bash
# Phase 5: Build Docker images, push to ECR, deploy ECS services + auto-scaling
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
CONFIG_FILE="$SCRIPT_DIR/config.env"

source "$CONFIG_FILE"

STACK_NAME="custom-file-upload-fargate"
ECR_REGISTRY="$ACCOUNT_ID.dkr.ecr.$REGION.amazonaws.com"
TAG="${DEPLOY_TAG:-latest}"

echo "=============================================="
echo "Phase 5: Building and Deploying Fargate Services"
echo "=============================================="
echo ""
echo "ECR Registry: $ECR_REGISTRY"
echo "Image tag: $TAG"

# ---- Ensure ECR repos exist (created by this CloudFormation stack) -----
# We do a pre-check deploy of just the ECR repos before building images
echo ""
echo "Step 1: Creating ECR repositories..."

# Get default VPC and subnets for Fargate networking
echo "Looking up default VPC..."
DEFAULT_VPC=$(aws ec2 describe-vpcs \
  --filters Name=isDefault,Values=true \
  --region "$REGION" \
  --query 'Vpcs[0].VpcId' \
  --output text)

if [ -z "$DEFAULT_VPC" ] || [ "$DEFAULT_VPC" = "None" ]; then
  echo "ERROR: No default VPC found in $REGION"
  echo "Create a default VPC with: aws ec2 create-default-vpc --region $REGION"
  exit 1
fi

echo "Default VPC: $DEFAULT_VPC"

SUBNET_IDS=$(aws ec2 describe-subnets \
  --filters "Name=vpc-id,Values=$DEFAULT_VPC" \
  --region "$REGION" \
  --query 'Subnets[*].SubnetId' \
  --output text | tr '\t' ',')

echo "Subnets: $SUBNET_IDS"

# Deploy CloudFormation stack first (creates ECR repos and ECS cluster)
# Use placeholder image URIs for first deploy; update after image push
echo ""
echo "Step 2: Deploying CloudFormation stack (ECR + ECS skeleton): $STACK_NAME ..."

# Check if stack exists — if not, do initial deploy without image params
STACK_STATUS=$(aws cloudformation describe-stacks \
  --stack-name "$STACK_NAME" --region "$REGION" \
  --query 'Stacks[0].StackStatus' --output text 2>/dev/null || echo "DOES_NOT_EXIST")

if [ "$STACK_STATUS" = "DOES_NOT_EXIST" ]; then
  echo "Initial deploy — using placeholder image URIs..."
  # Use a public nginx image as placeholder so the stack can be created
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
      VpcId="$DEFAULT_VPC" \
      SubnetIds="$SUBNET_IDS"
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

# ---- Authenticate Docker to ECR ----
echo ""
echo "Step 3: Authenticating Docker to ECR..."
aws ecr get-login-password --region "$REGION" | \
  docker login --username AWS --password-stdin "$ECR_REGISTRY"

# ---- Build and push task-runner ----
echo ""
echo "Step 4: Building task-runner image..."
docker build -t "custom-file-upload-task-runner:$TAG" \
  "$ROOT_DIR/fargate/task-runner"

docker tag "custom-file-upload-task-runner:$TAG" "$TASK_RUNNER_REPO:$TAG"
echo "Pushing task-runner to ECR..."
docker push "$TASK_RUNNER_REPO:$TAG"

# ---- Build and push salesforce-uploader ----
echo ""
echo "Step 5: Building salesforce-uploader image..."
docker build -t "custom-file-upload-salesforce-uploader:$TAG" \
  "$ROOT_DIR/fargate/salesforce-uploader"

docker tag "custom-file-upload-salesforce-uploader:$TAG" "$SALESFORCE_UPLOADER_REPO:$TAG"
echo "Pushing salesforce-uploader to ECR..."
docker push "$SALESFORCE_UPLOADER_REPO:$TAG"

# ---- Update CloudFormation with real image URIs ----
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
    VpcId="$DEFAULT_VPC" \
    SubnetIds="$SUBNET_IDS"

# Append to config
cat >> "$CONFIG_FILE" <<EOF

# Fargate (added by 05-deploy-fargate.sh)
export FARGATE_STACK_NAME="$STACK_NAME"
export DEFAULT_VPC="$DEFAULT_VPC"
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
echo "=============================================="
