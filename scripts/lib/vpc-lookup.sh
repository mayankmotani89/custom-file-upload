#!/usr/bin/env bash
# Resolve Fargate networking for a target VPC.
# Sets: FARGATE_VPC_ID, FARGATE_SUBNET_IDS, FARGATE_ASSIGN_PUBLIC_IP
#
# Requires: aws CLI, REGION, DEPLOY_VPC_ID (or FARGATE_VPC_ID)

resolve_fargate_networking() {
  local vpc_id="${FARGATE_VPC_ID:-${DEPLOY_VPC_ID:-}}"
  local vpc_name="${DEPLOY_VPC_NAME:-}"
  local region="${REGION:?REGION is required}"

  if [ -z "$vpc_id" ]; then
    echo "ERROR: DEPLOY_VPC_ID (or FARGATE_VPC_ID) must be set" >&2
    return 1
  fi

  echo "Resolving Fargate networking for VPC $vpc_id (${vpc_name:-unnamed}) in $region ..."

  local vpc_json
  vpc_json=$(aws ec2 describe-vpcs \
    --vpc-ids "$vpc_id" \
    --region "$region" \
    --output json 2>&1) || {
    echo "ERROR: Failed to describe VPC $vpc_id: $vpc_json" >&2
    return 1
  }

  local actual_name
  actual_name=$(echo "$vpc_json" | python3 -c "
import json, sys
vpcs = json.load(sys.stdin).get('Vpcs', [])
if not vpcs:
    sys.exit(1)
tags = {t['Key']: t['Value'] for t in vpcs[0].get('Tags', [])}
print(tags.get('Name', ''))
" 2>/dev/null || echo "")

  if [ -n "$vpc_name" ] && [ -n "$actual_name" ] && [ "$actual_name" != "$vpc_name" ]; then
    echo "WARNING: VPC Name tag is '$actual_name' (expected '$vpc_name')" >&2
  elif [ -n "$vpc_name" ]; then
    echo "VPC Name tag: ${actual_name:-<not set>}"
  fi

  FARGATE_VPC_ID="$vpc_id"

  if [ -n "${DEPLOY_SUBNET_IDS:-}" ]; then
    FARGATE_SUBNET_IDS="$DEPLOY_SUBNET_IDS"
    echo "Using configured subnets: $FARGATE_SUBNET_IDS"
  else
    # Prefer private subnets (MapPublicIpOnLaunch=false), one per AZ
    FARGATE_SUBNET_IDS=$(aws ec2 describe-subnets \
      --filters "Name=vpc-id,Values=$vpc_id" \
      --region "$region" \
      --query 'Subnets[?MapPublicIpOnLaunch==`false`].[SubnetId,AvailabilityZone]' \
      --output text | awk '!seen[$2]++ {printf "%s%s", (n++?",":""), $1}')

    if [ -z "$FARGATE_SUBNET_IDS" ]; then
      echo "WARNING: No private subnets found — using all VPC subnets" >&2
      FARGATE_SUBNET_IDS=$(aws ec2 describe-subnets \
        --filters "Name=vpc-id,Values=$vpc_id" \
        --region "$region" \
        --query 'Subnets[*].SubnetId' \
        --output text | tr '\t' ',')
    fi

    if [ -z "$FARGATE_SUBNET_IDS" ]; then
      echo "ERROR: No subnets found in VPC $vpc_id" >&2
      return 1
    fi

    echo "Auto-selected subnets: $FARGATE_SUBNET_IDS"
  fi

  if [ -n "${DEPLOY_ASSIGN_PUBLIC_IP:-}" ]; then
    FARGATE_ASSIGN_PUBLIC_IP="$DEPLOY_ASSIGN_PUBLIC_IP"
  else
    # If all selected subnets are private, disable public IP
    local public_count
    public_count=$(aws ec2 describe-subnets \
      --subnet-ids $(echo "$FARGATE_SUBNET_IDS" | tr ',' ' ') \
      --region "$region" \
      --query 'length(Subnets[?MapPublicIpOnLaunch==`true`])' \
      --output text 2>/dev/null || echo "0")

    if [ "$public_count" = "0" ]; then
      FARGATE_ASSIGN_PUBLIC_IP="DISABLED"
    else
      FARGATE_ASSIGN_PUBLIC_IP="ENABLED"
    fi
  fi

  echo "AssignPublicIp: $FARGATE_ASSIGN_PUBLIC_IP"

  if [ "$FARGATE_ASSIGN_PUBLIC_IP" = "DISABLED" ]; then
    check_private_connectivity "$vpc_id" "$region"
  fi

  export FARGATE_VPC_ID FARGATE_SUBNET_IDS FARGATE_ASSIGN_PUBLIC_IP
}

check_private_connectivity() {
  local vpc_id=$1
  local region=$2

  local endpoint_count
  endpoint_count=$(aws ec2 describe-vpc-endpoints \
    --filters "Name=vpc-id,Values=$vpc_id" "Name=service-name,Values=com.amazonaws.${region}.s3,com.amazonaws.${region}.sqs,com.amazonaws.${region}.dynamodb" \
    --region "$region" \
    --query 'length(VpcEndpoints[?State==`available`])' \
    --output text 2>/dev/null || echo "0")

  if [ "${endpoint_count:-0}" -ge 1 ]; then
    echo "VPC endpoints detected ($endpoint_count core services) — private egress looks configured."
    return 0
  fi

  # Check if private subnets route via NAT
  local first_subnet
  first_subnet=$(echo "$FARGATE_SUBNET_IDS" | cut -d',' -f1)
  local rt_id nat_routes
  rt_id=$(aws ec2 describe-route-tables \
    --filters "Name=association.subnet-id,Values=$first_subnet" \
    --region "$region" \
    --query 'RouteTables[0].RouteTableId' \
    --output text 2>/dev/null || echo "")

  if [ -n "$rt_id" ] && [ "$rt_id" != "None" ]; then
    nat_routes=$(aws ec2 describe-route-tables \
      --route-table-ids "$rt_id" \
      --region "$region" \
      --query 'RouteTables[0].Routes[?NatGatewayId!=null] | length(@)' \
      --output text 2>/dev/null || echo "0")
    if [ "${nat_routes:-0}" -ge 1 ]; then
      echo "NAT gateway route detected on subnet $first_subnet — private egress via NAT."
      return 0
    fi
  fi

  echo "WARNING: Private subnets with AssignPublicIp=DISABLED but no VPC endpoints or NAT detected." >&2
  echo "         Fargate tasks may fail to reach SQS/DynamoDB/S3/ECR. Add endpoints or set DEPLOY_ASSIGN_PUBLIC_IP=ENABLED with public subnets." >&2
}
