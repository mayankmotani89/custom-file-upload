#!/usr/bin/env bash
# Phase 6: Package and deploy Audit Logger Lambda + DynamoDB Streams ESM + lifecycle policy
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
CONFIG_FILE="$SCRIPT_DIR/config.env"

source "$CONFIG_FILE"

STACK_NAME="custom-file-upload-audit"
TIMESTAMP=$(date +%Y%m%d%H%M%S)

echo "=============================================="
echo "Phase 6: Deploying Audit Logger"
echo "=============================================="

echo ""
echo "Packaging audit-logger Lambda..."
ZIP_FILE="/tmp/custom-file-upload-audit-logger-${TIMESTAMP}.zip"
S3_KEY="lambda/audit-logger/${TIMESTAMP}.zip"

cd "$ROOT_DIR/lambdas/audit-logger"
zip -j "$ZIP_FILE" index.mjs
cd "$ROOT_DIR"

echo "Uploading to s3://$ARTIFACTS_BUCKET/$S3_KEY ..."
aws s3 cp "$ZIP_FILE" "s3://$ARTIFACTS_BUCKET/$S3_KEY" --region "$REGION"
rm -f "$ZIP_FILE"

echo ""
echo "Deploying CloudFormation stack: $STACK_NAME ..."
aws cloudformation deploy \
  --template-file "$ROOT_DIR/cloudformation/06-audit.yaml" \
  --stack-name "$STACK_NAME" \
  --capabilities CAPABILITY_NAMED_IAM \
  --region "$REGION" \
  --no-fail-on-empty-changeset \
  --parameter-overrides \
    FoundationStackName="$FOUNDATION_STACK_NAME" \
    AuditLoggerLambdaS3Key="$S3_KEY"

echo ""
echo "=============================================="
echo "Phase 6 Test Gates"
echo "=============================================="
echo ""
echo "1. Trigger a file upload (re-use any prior fileId works too)..."
echo "   Then check the audit bucket:"
echo ""
echo "   aws s3 ls s3://$AUDIT_BUCKET/audit/ --recursive --region $REGION"
echo ""
echo "2. Download and inspect a log file:"
echo "   aws s3 cp s3://$AUDIT_BUCKET/audit/... /tmp/audit.json --region $REGION && cat /tmp/audit.json | jq ."
echo ""
echo "3. Verify DynamoDB stream is connected:"
aws lambda list-event-source-mappings \
  --function-name custom-file-upload-audit-logger \
  --region "$REGION" \
  --query 'EventSourceMappings[*].{Source:EventSourceArn,State:State,BatchSize:BatchSize}' \
  --output table

echo ""
echo "4. Check audit bucket lifecycle policy:"
aws s3api get-bucket-lifecycle-configuration \
  --bucket "$AUDIT_BUCKET" \
  --region "$REGION" \
  --query 'Rules[*].{ID:ID,Status:Status,Expiration:Expiration}' \
  --output table 2>/dev/null || echo "Lifecycle config via CloudFormation custom resource — check console"

echo ""
echo "=============================================="
echo "Phase 6 COMPLETE — Full pipeline is deployed!"
echo "=============================================="
echo ""
echo "End-to-end verification:"
echo "  Clean file:  upload any file → status: completed"
echo "  Bad file:    upload file with 'bad' in name → status: infected"
echo "  Audit logs:  aws s3 ls s3://$AUDIT_BUCKET/audit/ --recursive --region $REGION"
echo "  Frontend:    $FRONTEND_URL"
echo "  API:         $API_URL"
echo ""
