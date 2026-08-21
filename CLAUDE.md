# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Build & Deploy Commands

**Single-script dev deploy (Linux/macOS/WSL — cx-dev-vpc):**
```bash
bash scripts/deploy-dev.sh              # all 6 phases
bash scripts/deploy-dev.sh 1 3          # phases 1–3 only
```

VPC settings live in `scripts/deploy-config.env` (default: `cx-dev-vpc` / `vpc-015eea101191eeeba`).

**Version tags:** `v1.0.0` = pre-VPC backup; see `VERSION` for current release.

**Windows (PowerShell) — primary:**
```powershell
# One-time: allow local scripts to run
Set-ExecutionPolicy -ExecutionPolicy RemoteSigned -Scope CurrentUser

# Full deploy (all 6 phases in sequence)
.\scripts\deploy.ps1

# Individual phases (run in order; each writes to scripts\config.ps1)
.\scripts\01-deploy-foundation.ps1
.\scripts\02-deploy-api.ps1
.\scripts\03-deploy-frontend.ps1
.\scripts\04-deploy-file-router.ps1
.\scripts\05-deploy-fargate.ps1     # requires Docker Desktop running
.\scripts\06-deploy-audit.ps1

# Teardown
.\scripts\teardown.ps1
```

**After deploying, load config into your PowerShell session:**
```powershell
. .\scripts\config.ps1
Write-Host $env:FRONTEND_URL   # S3 static website URL
Write-Host $env:API_URL        # API Gateway invoke URL
```

**Bash equivalents** (Linux/macOS/WSL): `scripts/*.sh` files exist alongside the `.ps1` files.

### Update a Lambda without redeploying CloudFormation:
```powershell
. .\scripts\config.ps1
$Ts = Get-Date -Format 'yyyyMMddHHmmss'
$Zip = "$env:TEMP\fn-$Ts.zip"
Compress-Archive -Path .\lambdas\presign\index.mjs -DestinationPath $Zip
aws s3 cp $Zip "s3://$($env:ARTIFACTS_BUCKET)/lambda/presign/$Ts.zip"
aws lambda update-function-code --function-name custom-file-upload-presign `
  --s3-bucket $env:ARTIFACTS_BUCKET --s3-key "lambda/presign/$Ts.zip" --region ap-southeast-2
```

### Tail logs:
```powershell
aws logs tail /aws/lambda/custom-file-upload-file-router --follow --region ap-southeast-2
aws logs tail /ecs/custom-file-upload-task-runner --follow --region ap-southeast-2
```

## Architecture

**Region:** ap-southeast-2 | **Runtime:** Node.js 22 ESM (.mjs) | **IaC:** CloudFormation

### Data flow
1. `Browser → POST /files → Lambda presign` → creates DynamoDB record (`pending_upload`), returns pre-signed S3 PUT URL
2. `Browser → PUT pre-signed URL → S3 staging bucket` (direct upload, no Lambda in the path)
3. `S3 staging ObjectCreated → Lambda file-router` → copies to quarantine or clean bucket, deletes from staging, updates DynamoDB
4. `S3 quarantine/clean ObjectCreated → SQS → Fargate task-runner` → updates DynamoDB, sends clean files to salesforce-queue
5. `SQS salesforce-queue → Fargate salesforce-uploader` → copies to mock Salesforce S3 bucket, marks `completed`
6. `DynamoDB Streams → Lambda audit-logger` → writes JSON log to audit S3 bucket
7. `Browser → GET /files/{fileId} → Lambda status` → polls DynamoDB for current status

### CloudFormation stacks (deploy order matters)
- `custom-file-upload-foundation` — all S3 buckets, DynamoDB table, SQS queues + DLQs, IAM roles, SQS queue policies for S3 notifications
- `custom-file-upload-api` — Lambda `presign` + `status`, API Gateway REST API, Lambda permissions
- (Phase 3 is script-only — `aws s3 sync` + API_URL injection into app.js)
- `custom-file-upload-file-router` — Lambda `file-router`, S3 staging notification via custom resource
- `custom-file-upload-fargate` — ECR repos, ECS cluster, task definitions, ECS services, auto-scaling (1–50 tasks per service)
- `custom-file-upload-audit` — Lambda `audit-logger`, DynamoDB Stream ESM, audit bucket lifecycle

### File locations
- Lambda source: `lambdas/{name}/index.mjs` (no bundled deps; uses runtime-bundled AWS SDK v3)
- Fargate source: `fargate/{name}/index.mjs` + `package.json` + `Dockerfile`
- Frontend: `frontend/index.html`, `frontend/style.css`, `frontend/app.js` (`__API_URL__` placeholder replaced at deploy time)
- CloudFormation: `cloudformation/0{n}-{name}.yaml`
- Deploy scripts: `scripts/0{n}-deploy-{name}.sh`

### DynamoDB table: `custom-file-upload-files`
PK: `fileId` (UUID). Status values: `pending_upload → uploaded → processing → completed` / `quarantined → infected` / `failed`.

### Key design decisions
- **Pre-signed URLs** scoped to `{fileId}/{fileName}` key, 15-minute expiry. The staging S3 key embeds the fileId so file-router can look up the DynamoDB record without a GSI.
- **S3 → SQS notifications** (quarantine + clean buckets → their queues) are set in the foundation template, using `DependsOn` on `QueuePolicy` to avoid the race condition where S3 tries to validate the notification before the queue policy is applied.
- **File router S3 notification** (staging bucket → Lambda) is set via a CloudFormation custom resource in `04-file-router.yaml` because the staging bucket is created in a separate stack, so its `NotificationConfiguration` cannot be updated by CloudFormation directly.
- **Fargate networking**: cx-dev-vpc private subnets (`subnet-0afd80a8b60bc2ebd`, `subnet-0fd91ac76e28660a3`), `AssignPublicIp: DISABLED`. Security group: HTTPS egress only, no inbound. AWS API access via VPC endpoints or NAT within the shared VPC.
- **No VPC endpoints** configured — all AWS service calls go over the public internet via HTTPS.
- **Audit lifecycle**: POC uses 1-day expiration. Production: change to `Transitions: Days: 30, StorageClass: GLACIER` in `06-audit.yaml`.

### IAM roles (one per component)
`lambda-presign-role`, `lambda-status-role`, `lambda-file-router-role`, `lambda-audit-role`, `ecs-task-runner-role`, `ecs-salesforce-uploader-role`, `ecs-execution-role` — all in `01-foundation.yaml`, all with specific resource ARNs.
