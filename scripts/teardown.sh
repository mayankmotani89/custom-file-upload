#!/usr/bin/env bash
# Teardown: delete all CloudFormation stacks and S3 bucket contents.
# WARNING: This is destructive and irreversible.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="$SCRIPT_DIR/config.env"

source "$CONFIG_FILE"

echo "=============================================="
echo "WARNING: This will DELETE all resources!"
echo "Region: $REGION | Account: $ACCOUNT_ID"
echo "=============================================="
read -r -p "Type 'yes' to confirm: " CONFIRM
if [ "$CONFIRM" != "yes" ]; then
  echo "Aborted."
  exit 0
fi

delete_stack() {
  local name=$1
  if aws cloudformation describe-stacks --stack-name "$name" --region "$REGION" &>/dev/null; then
    echo "Deleting stack: $name ..."
    aws cloudformation delete-stack --stack-name "$name" --region "$REGION"
    aws cloudformation wait stack-delete-complete --stack-name "$name" --region "$REGION"
    echo "Deleted: $name"
  else
    echo "Stack not found (already deleted): $name"
  fi
}

empty_bucket() {
  local bucket=$1
  if aws s3api head-bucket --bucket "$bucket" --region "$REGION" 2>/dev/null; then
    echo "Emptying bucket: $bucket ..."
    aws s3 rm "s3://$bucket" --recursive --region "$REGION" || true
    # Delete all versions (for versioned buckets)
    aws s3api list-object-versions --bucket "$bucket" --region "$REGION" \
      --query '{Objects: Versions[].{Key:Key,VersionId:VersionId}}' \
      --output json 2>/dev/null | \
      aws s3api delete-objects --bucket "$bucket" --region "$REGION" \
        --delete file:///dev/stdin 2>/dev/null || true
    aws s3api list-object-versions --bucket "$bucket" --region "$REGION" \
      --query '{Objects: DeleteMarkers[].{Key:Key,VersionId:VersionId}}' \
      --output json 2>/dev/null | \
      aws s3api delete-objects --bucket "$bucket" --region "$REGION" \
        --delete file:///dev/stdin 2>/dev/null || true
  fi
}

# Delete stacks in reverse order (respects dependency order)
delete_stack "custom-file-upload-audit"
delete_stack "custom-file-upload-fargate"
delete_stack "custom-file-upload-file-router"
delete_stack "custom-file-upload-api"

# Empty S3 buckets before deleting foundation (CloudFormation cannot delete non-empty buckets)
echo ""
echo "Emptying S3 buckets..."
for bucket in "$STAGING_BUCKET" "$QUARANTINE_BUCKET" "$CLEAN_BUCKET" \
              "$SALESFORCE_BUCKET" "$AUDIT_BUCKET" "$FRONTEND_BUCKET" "$ARTIFACTS_BUCKET"; do
  empty_bucket "$bucket"
done

delete_stack "custom-file-upload-foundation"

echo ""
echo "Removing local config..."
rm -f "$CONFIG_FILE"

echo ""
echo "=============================================="
echo "Teardown complete. All resources deleted."
echo "=============================================="
