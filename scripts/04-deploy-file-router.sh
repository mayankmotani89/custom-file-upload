#!/usr/bin/env bash
# Phase 4: Package and deploy File Router Lambda + S3 staging trigger
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
CONFIG_FILE="$SCRIPT_DIR/config.env"

source "$CONFIG_FILE"

STACK_NAME="custom-file-upload-file-router"
TIMESTAMP=$(date +%Y%m%d%H%M%S)

echo "=============================================="
echo "Phase 4: Deploying File Router Lambda"
echo "=============================================="

echo ""
echo "Packaging file-router Lambda..."
ZIP_FILE="/tmp/custom-file-upload-file-router-${TIMESTAMP}.zip"
S3_KEY="lambda/file-router/${TIMESTAMP}.zip"

cd "$ROOT_DIR/lambdas/file-router"
zip -j "$ZIP_FILE" index.mjs
cd "$ROOT_DIR"

echo "Uploading to s3://$ARTIFACTS_BUCKET/$S3_KEY ..."
aws s3 cp "$ZIP_FILE" "s3://$ARTIFACTS_BUCKET/$S3_KEY" --region "$REGION"
rm -f "$ZIP_FILE"

echo ""
echo "Deploying CloudFormation stack: $STACK_NAME ..."
aws cloudformation deploy \
  --template-file "$ROOT_DIR/cloudformation/04-file-router.yaml" \
  --stack-name "$STACK_NAME" \
  --capabilities CAPABILITY_NAMED_IAM \
  --region "$REGION" \
  --no-fail-on-empty-changeset \
  --parameter-overrides \
    FoundationStackName="$FOUNDATION_STACK_NAME" \
    FileRouterLambdaS3Key="$S3_KEY"

echo ""
echo "=============================================="
echo "Phase 4 Test Gates"
echo "=============================================="
echo ""

# Test 1: Upload a clean file via the API
echo "Test 1: Upload clean file (should route to clean bucket)..."
RESPONSE=$(curl -s -X POST "$API_URL/files" \
  -H 'Content-Type: application/json' \
  -H "x-api-key: ${API_KEY:-}" \
  -d '{"fileName":"invoice-2024.pdf","contentType":"application/pdf","fileSize":2048}')

CLEAN_FILE_ID=$(echo "$RESPONSE" | grep -o '"fileId":"[^"]*"' | cut -d'"' -f4 || true)
UPLOAD_URL=$(echo "$RESPONSE" | grep -o '"uploadUrl":"[^"]*"' | cut -d'"' -f4 | sed 's/\\u0026/\&/g' || true)

if [ -n "$UPLOAD_URL" ]; then
  echo "Uploading test file to S3..."
  dd if=/dev/urandom bs=1024 count=2 2>/dev/null | \
    curl -s -X PUT "$UPLOAD_URL" \
      -H 'Content-Type: application/pdf' \
      --data-binary @- > /dev/null

  echo "Waiting 5s for Lambda to process..."
  sleep 5

  echo "Checking DynamoDB status for clean file ($CLEAN_FILE_ID)..."
  aws dynamodb get-item \
    --table-name "$FILES_TABLE" \
    --key "{\"fileId\":{\"S\":\"$CLEAN_FILE_ID\"}}" \
    --region "$REGION" \
    --query 'Item.{fileId:fileId.S,status:status.S,finalKey:finalKey.S}' \
    --output table
else
  echo "WARNING: Could not get upload URL — skipping file upload test"
fi

echo ""
echo "Test 2: Upload 'bad' file (should route to quarantine)..."
BAD_RESPONSE=$(curl -s -X POST "$API_URL/files" \
  -H 'Content-Type: application/json' \
  -H "x-api-key: ${API_KEY:-}" \
  -d '{"fileName":"bad-virus-scan.exe","contentType":"application/octet-stream","fileSize":512}')

BAD_FILE_ID=$(echo "$BAD_RESPONSE" | grep -o '"fileId":"[^"]*"' | cut -d'"' -f4 || true)
BAD_UPLOAD_URL=$(echo "$BAD_RESPONSE" | grep -o '"uploadUrl":"[^"]*"' | cut -d'"' -f4 | sed 's/\\u0026/\&/g' || true)

if [ -n "$BAD_UPLOAD_URL" ]; then
  dd if=/dev/urandom bs=512 count=1 2>/dev/null | \
    curl -s -X PUT "$BAD_UPLOAD_URL" \
      -H 'Content-Type: application/octet-stream' \
      --data-binary @- > /dev/null

  echo "Waiting 5s for Lambda to process..."
  sleep 5

  echo "Checking DynamoDB status for quarantined file ($BAD_FILE_ID)..."
  aws dynamodb get-item \
    --table-name "$FILES_TABLE" \
    --key "{\"fileId\":{\"S\":\"$BAD_FILE_ID\"}}" \
    --region "$REGION" \
    --query 'Item.{fileId:fileId.S,status:status.S,finalKey:finalKey.S}' \
    --output table
fi

echo ""
echo "Listing objects in clean bucket:"
aws s3 ls "s3://$CLEAN_BUCKET/" --recursive | head -10

echo ""
echo "Listing objects in quarantine bucket:"
aws s3 ls "s3://$QUARANTINE_BUCKET/" --recursive | head -10

echo ""
echo "=============================================="
echo "Phase 4 COMPLETE"
echo "=============================================="
