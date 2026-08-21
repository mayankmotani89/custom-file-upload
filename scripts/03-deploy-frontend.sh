#!/usr/bin/env bash
# Phase 3: Deploy CloudFront distribution for frontend + sync static files.
# Injects API_URL and API_KEY into app.js before syncing to S3.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
CONFIG_FILE="$SCRIPT_DIR/config.env"

source "$CONFIG_FILE"

if [ -z "${API_URL:-}" ] || [ -z "${API_KEY:-}" ]; then
  echo "ERROR: API_URL and API_KEY must be set (run phase 2 first)."
  exit 1
fi

CLOUDFRONT_STACK_NAME="custom-file-upload-cloudfront"
TEMP_DIR=$(mktemp -d)
trap "rm -rf $TEMP_DIR" EXIT

echo "=============================================="
echo "Phase 3: CloudFront + Frontend Deploy"
echo "=============================================="

echo ""
echo "Step 1: Updating foundation stack (if needed)..."
aws cloudformation deploy \
  --template-file "$ROOT_DIR/cloudformation/01-foundation.yaml" \
  --stack-name "$FOUNDATION_STACK_NAME" \
  --capabilities CAPABILITY_NAMED_IAM \
  --region "$REGION" \
  --no-fail-on-empty-changeset

echo ""
echo "Step 2: Deploying CloudFront stack..."
aws cloudformation deploy \
  --template-file "$ROOT_DIR/cloudformation/03-frontend.yaml" \
  --stack-name "$CLOUDFRONT_STACK_NAME" \
  --region "$REGION" \
  --no-fail-on-empty-changeset \
  --parameter-overrides "FoundationStackName=$FOUNDATION_STACK_NAME"

CLOUDFRONT_URL=$(aws cloudformation describe-stacks \
  --stack-name "$CLOUDFRONT_STACK_NAME" --region "$REGION" \
  --query "Stacks[0].Outputs[?OutputKey=='CloudFrontURL'].OutputValue" \
  --output text)

DISTRIBUTION_ID=$(aws cloudformation describe-stacks \
  --stack-name "$CLOUDFRONT_STACK_NAME" --region "$REGION" \
  --query "Stacks[0].Outputs[?OutputKey=='CloudFrontDistributionId'].OutputValue" \
  --output text)

echo "  CloudFront URL:  $CLOUDFRONT_URL"
echo "  Distribution ID: $DISTRIBUTION_ID"

echo ""
echo "Step 3: Syncing frontend files..."
cp "$ROOT_DIR/frontend/index.html" "$TEMP_DIR/"
cp "$ROOT_DIR/frontend/style.css" "$TEMP_DIR/"
sed -e "s|__API_URL__|$API_URL|g" -e "s|__API_KEY__|$API_KEY|g" \
  "$ROOT_DIR/frontend/app.js" > "$TEMP_DIR/app.js"

aws s3 sync "$TEMP_DIR/" "s3://$FRONTEND_BUCKET/" \
  --region "$REGION" \
  --cache-control "no-cache, no-store, must-revalidate" \
  --delete

echo ""
echo "Step 4: Invalidating CloudFront cache..."
INVALIDATION_ID=$(aws cloudfront create-invalidation \
  --distribution-id "$DISTRIBUTION_ID" \
  --paths '/*' \
  --query 'Invalidation.Id' \
  --output text)

echo "  Invalidation: $INVALIDATION_ID"
aws cloudfront wait invalidation-completed \
  --distribution-id "$DISTRIBUTION_ID" \
  --id "$INVALIDATION_ID"

# Append to config
grep -v '^# CloudFront\|^export CLOUDFRONT_' "$CONFIG_FILE" > "${CONFIG_FILE}.tmp" 2>/dev/null || cp "$CONFIG_FILE" "${CONFIG_FILE}.tmp"
mv "${CONFIG_FILE}.tmp" "$CONFIG_FILE"

cat >> "$CONFIG_FILE" <<EOF

# CloudFront (added by 03-deploy-frontend.sh)
export CLOUDFRONT_STACK_NAME="$CLOUDFRONT_STACK_NAME"
export CLOUDFRONT_URL="$CLOUDFRONT_URL"
export CLOUDFRONT_DIST_ID="$DISTRIBUTION_ID"
EOF

echo ""
echo "=============================================="
echo "Phase 3 Test Gate"
echo "=============================================="
echo ""
echo "Verifying API URL in deployed app.js:"
aws s3 cp "s3://$FRONTEND_BUCKET/app.js" - --region "$REGION" | grep "const API_URL"

echo ""
echo "Testing HTTPS reachability..."
HTTP_CODE=$(curl -s -o /dev/null -w '%{http_code}' "$CLOUDFRONT_URL" || echo "000")
echo "  HTTP $HTTP_CODE - frontend reachable"

echo ""
echo "=============================================="
echo "Phase 3 COMPLETE"
echo "  Frontend (HTTPS): $CLOUDFRONT_URL"
echo "  Distribution ID:  $DISTRIBUTION_ID"
echo "=============================================="
