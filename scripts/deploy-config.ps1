# Dev environment deployment configuration (PowerShell).
# Sourced by deploy scripts for cx-dev-vpc Fargate placement.

if (-not $env:REGION)                  { $env:REGION = 'ap-southeast-2' }
if (-not $env:DEPLOY_VPC_ID)           { $env:DEPLOY_VPC_ID = 'vpc-015eea101191eeeba' }
if (-not $env:DEPLOY_VPC_NAME)         { $env:DEPLOY_VPC_NAME = 'cx-dev-vpc' }
if (-not $env:DEPLOY_SUBNET_IDS)       { $env:DEPLOY_SUBNET_IDS = 'subnet-0afd80a8b60bc2ebd,subnet-0fd91ac76e28660a3' }
if (-not $env:DEPLOY_ASSIGN_PUBLIC_IP)  { $env:DEPLOY_ASSIGN_PUBLIC_IP = 'DISABLED' }
