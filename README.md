# Custom File Upload

Secure, event-driven file upload pipeline on AWS. Uploads flow through S3, a Lambda-based safety router, Fargate task workers, and a mock Salesforce destination, with full audit logging via DynamoDB Streams.

See [docs/architecture.md](docs/architecture.md) for the detailed architecture, status transitions, and security notes.

## Prerequisites

| Tool | Version | Purpose |
|---|---|---|
| AWS CLI | v2 | Deploy and test |
| Docker Desktop | 24+ (Windows) | Build Fargate container images |
| PowerShell | 5.1+ (built-in on Win 10/11) | Run deploy scripts |
| Node.js | 22 (optional) | Local Lambda testing only |

AWS credentials must be configured (`aws configure`) with permissions to create IAM roles, Lambda, S3, DynamoDB, SQS, ECS, ECR, API Gateway, and CloudFormation.

## Deploy (Windows PowerShell)

One-time setup — allow local scripts to run:
```powershell
Set-ExecutionPolicy -ExecutionPolicy RemoteSigned -Scope CurrentUser
```

Deploy all phases in order:
```powershell
.\scripts\deploy.ps1
```

Or deploy individual phases (each phase must pass before the next):
```powershell
.\scripts\01-deploy-foundation.ps1   # S3 buckets, DynamoDB, SQS, IAM roles
.\scripts\02-deploy-api.ps1          # Lambda presign + status, API Gateway
.\scripts\03-deploy-frontend.ps1     # Frontend → S3 + CloudFront (HTTPS, TLS 1.2+)
.\scripts\04-deploy-file-router.ps1  # File router Lambda + S3 trigger
.\scripts\05-deploy-fargate.ps1      # Docker build + ECS services + auto-scaling
.\scripts\06-deploy-audit.ps1        # Audit logger + DynamoDB Streams + lifecycle
```

All scripts write shared outputs to `scripts\config.ps1`. Load it into your session:
```powershell
. .\scripts\config.ps1
Write-Host $env:CLOUDFRONT_URL   # frontend (HTTPS via CloudFront)
Write-Host $env:API_URL          # API Gateway invoke URL
```

> **Docker on Windows:** If `docker` is not found in PATH after installing Docker Desktop, prefix commands with the full path or add it to your session:
> ```powershell
> $env:PATH = 'C:\Users\<you>\AppData\Local\Programs\DockerDesktop\resources\bin;' + $env:PATH
> ```

> **Linux/macOS/WSL:** Equivalent `*.sh` bash scripts are in the same `scripts/` folder.

## Test

### End-to-end test (clean file)

1. Open `$env:CLOUDFRONT_URL` in a browser (load `scripts\config.ps1` first)
2. Select any file (e.g. `invoice.pdf`)
3. Click Upload
4. Watch status badge progress: `pending_upload` → `uploaded` → `processing` → **`completed`**
5. Confirm file appears in the mock Salesforce bucket:
   ```bash
   aws s3 ls s3://$SALESFORCE_BUCKET/ --recursive
   ```

### End-to-end test (quarantined file)

1. Select a file with "bad" in the filename (e.g. `bad-payload.exe`)
2. Click Upload
3. Status progresses: `pending_upload` → `quarantined` → **`infected`**
4. Confirm file is in the quarantine bucket:
   ```bash
   aws s3 ls s3://$QUARANTINE_BUCKET/ --recursive
   ```

### API test (PowerShell)

```powershell
. .\scripts\config.ps1

$r = Invoke-RestMethod -Uri "$env:API_URL/files" -Method POST `
    -ContentType 'application/json' `
    -Body '{"fileName":"test.pdf","contentType":"application/pdf","fileSize":1024}'

Write-Host "fileId: $($r.fileId)"

# Poll status
Invoke-RestMethod -Uri "$env:API_URL/files/$($r.fileId)" | ConvertTo-Json
```

### Audit logs

```powershell
. .\scripts\config.ps1
aws s3 ls "s3://$($env:AUDIT_BUCKET)/audit/" --recursive
aws s3 cp "s3://$($env:AUDIT_BUCKET)/audit/YYYY/MM/DD/FILE.json" "$env:TEMP\audit.json"
Get-Content "$env:TEMP\audit.json" | ConvertFrom-Json | ConvertTo-Json -Depth 10
```

### CloudWatch logs

```powershell
aws logs tail /ecs/custom-file-upload-task-runner --follow --region ap-southeast-2
aws logs tail /ecs/custom-file-upload-salesforce-uploader --follow --region ap-southeast-2
aws logs tail /aws/lambda/custom-file-upload-file-router --follow --region ap-southeast-2
```

## Update a Lambda function

```powershell
. .\scripts\config.ps1
$Ts  = Get-Date -Format 'yyyyMMddHHmmss'
$Zip = "$env:TEMP\presign-$Ts.zip"
Compress-Archive -Path .\lambdas\presign\index.mjs -DestinationPath $Zip -Force
aws s3 cp $Zip "s3://$($env:ARTIFACTS_BUCKET)/lambda/presign/$Ts.zip"
aws lambda update-function-code `
    --function-name custom-file-upload-presign `
    --s3-bucket $env:ARTIFACTS_BUCKET `
    --s3-key "lambda/presign/$Ts.zip" `
    --region ap-southeast-2
```

## Update a Fargate image

```powershell
. .\scripts\config.ps1
$Registry = "$($env:ACCOUNT_ID).dkr.ecr.$($env:REGION).amazonaws.com"
aws ecr get-login-password --region $env:REGION |
    docker login --username AWS --password-stdin $Registry

# Build, tag, push
docker build -t custom-file-upload-task-runner:latest .\fargate\task-runner
docker tag custom-file-upload-task-runner:latest "$($env:TASK_RUNNER_REPO):latest"
docker push "$($env:TASK_RUNNER_REPO):latest"

# Force ECS to pull the new image
aws ecs update-service `
    --cluster custom-file-upload-cluster `
    --service custom-file-upload-task-runner `
    --force-new-deployment `
    --region ap-southeast-2
```

## Teardown

```powershell
.\scripts\teardown.ps1
```

This empties all S3 buckets and deletes all CloudFormation stacks.
The DynamoDB table has `DeletionPolicy: Retain` — delete it manually if needed:

```powershell
aws dynamodb delete-table --table-name custom-file-upload-files --region ap-southeast-2
```

## Cost notes (ap-southeast-2)

- **S3**: ~$0.025/GB. The staging bucket has a 1-day expiry on objects.
- **DynamoDB**: Pay-per-request; effectively zero at POC scale.
- **Lambda**: Free tier covers ~1M invocations/month.
- **Fargate**: ~$0.01/hour per task at 0.25 vCPU / 0.5 GB. Minimum 1 task per service = ~$0.20/day.
- **SQS**: First 1M requests/month free.

To minimise Fargate cost during idle periods, scale services to 0 manually:
```bash
aws ecs update-service --cluster custom-file-upload-cluster \
  --service custom-file-upload-task-runner --desired-count 0 --region ap-southeast-2
```
