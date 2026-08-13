#!/usr/bin/env bash
# Phase 3: Deploy frontend to S3 static website
# Injects the API_URL into app.js before syncing.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
CONFIG_FILE="$SCRIPT_DIR/config.env"

source "$CONFIG_FILE"

TEMP_DIR=$(mktemp -d)
trap "rm -rf $TEMP_DIR" EXIT

echo "=============================================="
echo "Phase 3: Deploying Frontend to S3"
echo "=============================================="
echo ""
echo "API URL: $API_URL"
echo "Frontend bucket: $FRONTEND_BUCKET"

# Copy frontend files to temp dir, inject API_URL
cp "$ROOT_DIR/frontend/index.html" "$TEMP_DIR/"
cp "$ROOT_DIR/frontend/style.css" "$TEMP_DIR/"
# Replace the placeholder with the real API URL
sed "s|__API_URL__|$API_URL|g" "$ROOT_DIR/frontend/app.js" > "$TEMP_DIR/app.js"

echo ""
echo "Syncing files to s3://$FRONTEND_BUCKET/ ..."
aws s3 sync "$TEMP_DIR/" "s3://$FRONTEND_BUCKET/" \
  --region "$REGION" \
  --cache-control "no-cache, no-store, must-revalidate" \
  --delete

echo ""
echo "Setting website configuration..."
aws s3 website "s3://$FRONTEND_BUCKET/" \
  --index-document index.html \
  --error-document index.html \
  --region "$REGION"

echo ""
echo "=============================================="
echo "Phase 3 Test Gate"
echo "=============================================="
echo ""
echo "Frontend URL: $FRONTEND_URL"
echo ""
echo "Verify app.js has the correct API URL injected:"
aws s3 cp "s3://$FRONTEND_BUCKET/app.js" - --region "$REGION" | grep "const API_URL"

echo ""
echo "Open in browser: $FRONTEND_URL"
echo ""
echo "Manual test: select a file, upload, verify it appears in:"
echo "  s3://$STAGING_BUCKET/"
echo "=============================================="
echo "Phase 3 COMPLETE"
echo "Frontend URL: $FRONTEND_URL"
echo "=============================================="
