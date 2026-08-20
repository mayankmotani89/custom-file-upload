#!/usr/bin/env bash
# Phase 2: Package and deploy Lambda functions (presign + status) + API Gateway
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
CONFIG_FILE="$SCRIPT_DIR/config.env"

source "$CONFIG_FILE"

STACK_NAME="custom-file-upload-api"
API_STACK_NAME="$STACK_NAME"
TIMESTAMP=$(date +%Y%m%d%H%M%S)

echo "=============================================="
echo "Phase 2: Deploying API Stack (Lambda + API Gateway)"
echo "=============================================="

package_lambda() {
  local name=$1
  local src_dir="$ROOT_DIR/lambdas/$name"
  local zip_file="/tmp/custom-file-upload-${name}-${TIMESTAMP}.zip"
  local s3_key="lambda/${name}/${TIMESTAMP}.zip"

  echo ""
  echo "Packaging Lambda: $name ..."
  cd "$src_dir"
  zip -j "$zip_file" index.mjs
  cd "$ROOT_DIR"

  echo "Uploading $name to s3://$ARTIFACTS_BUCKET/$s3_key ..."
  aws s3 cp "$zip_file" "s3://$ARTIFACTS_BUCKET/$s3_key" --region "$REGION"
  rm -f "$zip_file"
  echo "$s3_key"
}

PRESIGN_S3_KEY=$(package_lambda "presign")
STATUS_S3_KEY=$(package_lambda "status")

echo ""
echo "Deploying CloudFormation stack: $STACK_NAME ..."
aws cloudformation deploy \
  --template-file "$ROOT_DIR/cloudformation/02-api.yaml" \
  --stack-name "$STACK_NAME" \
  --capabilities CAPABILITY_IAM \
  --region "$REGION" \
  --no-fail-on-empty-changeset \
  --parameter-overrides \
    FoundationStackName="$FOUNDATION_STACK_NAME" \
    PresignLambdaS3Key="$PRESIGN_S3_KEY" \
    StatusLambdaS3Key="$STATUS_S3_KEY"

echo "Fetching API URL and API key..."
API_URL=$(aws cloudformation describe-stacks \
  --stack-name "$STACK_NAME" \
  --region "$REGION" \
  --query "Stacks[0].Outputs[?OutputKey=='ApiUrl'].OutputValue" \
  --output text)

API_KEY_ID=$(aws cloudformation describe-stacks \
  --stack-name "$STACK_NAME" \
  --region "$REGION" \
  --query "Stacks[0].Outputs[?OutputKey=='ApiKeyId'].OutputValue" \
  --output text)

API_KEY=$(aws apigateway get-api-key \
  --api-key "$API_KEY_ID" \
  --include-value \
  --region "$REGION" \
  --query 'value' \
  --output text)

# Append to config
echo "" >> "$CONFIG_FILE"
echo "# API (added by 02-deploy-api.sh)" >> "$CONFIG_FILE"
echo "export API_STACK_NAME=\"$API_STACK_NAME\"" >> "$CONFIG_FILE"
echo "export API_URL=\"$API_URL\"" >> "$CONFIG_FILE"
echo "export API_KEY_ID=\"$API_KEY_ID\"" >> "$CONFIG_FILE"
echo "export API_KEY=\"$API_KEY\"" >> "$CONFIG_FILE"

echo "API Key ID: $API_KEY_ID"

echo ""
echo "=============================================="
echo "Phase 2 Test Gate"
echo "=============================================="
echo ""
echo "API URL: $API_URL"
echo ""
echo "Testing POST /files ..."
RESPONSE=$(curl -s -X POST "$API_URL/files" \
  -H 'Content-Type: application/json' \
  -H "x-api-key: $API_KEY" \
  -d '{"fileName":"test-invoice.pdf","contentType":"application/pdf","fileSize":1024}')

echo "Response: $RESPONSE"

FILE_ID=$(echo "$RESPONSE" | grep -o '"fileId":"[^"]*"' | cut -d'"' -f4 || true)
if [ -n "$FILE_ID" ]; then
  echo ""
  echo "Testing GET /files/$FILE_ID ..."
  curl -s -H "x-api-key: $API_KEY" "$API_URL/files/$FILE_ID" | cat
  echo ""
  echo ""
  echo "Verifying DynamoDB record..."
  aws dynamodb get-item \
    --table-name "$FILES_TABLE" \
    --key "{\"fileId\":{\"S\":\"$FILE_ID\"}}" \
    --region "$REGION" \
    --query 'Item.{fileId:fileId.S,status:status.S,fileName:fileName.S}' \
    --output table
else
  echo "WARNING: Could not extract fileId from response"
fi

echo ""
echo "=============================================="
echo "Phase 2 COMPLETE"
echo "API URL: $API_URL"
echo "=============================================="
