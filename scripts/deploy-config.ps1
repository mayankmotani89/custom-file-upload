# Dev environment deployment configuration (PowerShell).
# Sourced by deploy-dev.ps1 and phase scripts for cx-dev-vpc Fargate placement.

if (-not $env:REGION)              { $env:REGION = 'ap-southeast-2' }
if (-not $env:DEPLOY_VPC_ID)       { $env:DEPLOY_VPC_ID = 'vpc-015eea101191eeeba' }
if (-not $env:DEPLOY_VPC_NAME)     { $env:DEPLOY_VPC_NAME = 'cx-dev-vpc' }
