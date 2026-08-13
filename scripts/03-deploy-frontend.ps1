# Phase 3: Deploy CloudFront distribution for frontend + sync static files.
#
# Steps:
#   1. Update foundation stack (private frontend bucket, new exports).
#   2. Deploy 03-frontend.yaml (CloudFront OAC + distribution + bucket policy).
#   3. S3 sync (inject API URL into app.js, upload static files).
#   4. CloudFront invalidation.
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'

$ScriptDir  = $PSScriptRoot
$RootDir    = Split-Path $ScriptDir -Parent
$ConfigFile = Join-Path $ScriptDir 'config.ps1'

. $ConfigFile   # load shared config

Write-Host "==============================================" -ForegroundColor Cyan
Write-Host "Phase 3: CloudFront + Frontend Deploy"
Write-Host "==============================================" -ForegroundColor Cyan

# ================================================================
# STEP 1: Update foundation stack
# Blocks public access on frontend bucket and adds exports needed
# by the CloudFront stack (FrontendBucketArn, RegionalDomainName).
# ================================================================
Write-Host ""
Write-Host "Step 1: Updating foundation stack..."

$FoundationTemplateBody = Get-Content "$RootDir\cloudformation\01-foundation.yaml" -Raw
$FoundationChangeSetName = "deploy-$(Get-Date -Format 'yyyyMMddHHmmss')"

aws cloudformation create-change-set `
    --stack-name      $env:FOUNDATION_STACK_NAME `
    --change-set-name $FoundationChangeSetName `
    --change-set-type UPDATE `
    --template-body   $FoundationTemplateBody `
    --capabilities    CAPABILITY_NAMED_IAM `
    --region          $env:REGION
if ($LASTEXITCODE -ne 0) { throw "Failed to create foundation changeset." }

Write-Host "Waiting for foundation changeset..."
aws cloudformation wait change-set-create-complete `
    --stack-name $env:FOUNDATION_STACK_NAME `
    --change-set-name $FoundationChangeSetName `
    --region $env:REGION

if ($LASTEXITCODE -ne 0) {
    $FoundationCsStatus = aws cloudformation describe-change-set `
        --stack-name $env:FOUNDATION_STACK_NAME `
        --change-set-name $FoundationChangeSetName `
        --region $env:REGION --query 'StatusReason' --output text 2>&1
    if ($FoundationCsStatus -like '*No updates are to be performed*' -or $FoundationCsStatus -like "*didn't contain changes*") {
        Write-Host "Foundation stack - no changes needed." -ForegroundColor Yellow
        aws cloudformation delete-change-set `
            --stack-name $env:FOUNDATION_STACK_NAME `
            --change-set-name $FoundationChangeSetName `
            --region $env:REGION | Out-Null
    } else {
        throw "Foundation changeset failed: $FoundationCsStatus"
    }
} else {
    Write-Host "Executing foundation changeset..."
    aws cloudformation execute-change-set `
        --stack-name $env:FOUNDATION_STACK_NAME `
        --change-set-name $FoundationChangeSetName `
        --region $env:REGION
    if ($LASTEXITCODE -ne 0) { throw "Failed to execute foundation changeset." }

    Write-Host "Waiting for foundation stack update..."
    aws cloudformation wait stack-update-complete `
        --stack-name $env:FOUNDATION_STACK_NAME `
        --region $env:REGION
    if ($LASTEXITCODE -ne 0) { throw "Foundation stack update failed." }
    Write-Host "Foundation stack updated." -ForegroundColor Green
}

# ================================================================
# STEP 2: Deploy CloudFront stack
# ================================================================
$CloudFrontStackName  = 'custom-file-upload-cloudfront'
$CloudFrontTemplateBody = Get-Content "$RootDir\cloudformation\03-frontend.yaml" -Raw
$CloudFrontChangeSetName = "deploy-$(Get-Date -Format 'yyyyMMddHHmmss')"

Write-Host ""
Write-Host "Step 2: Deploying CloudFront stack..."

$prevEAP = $ErrorActionPreference
$ErrorActionPreference = 'SilentlyContinue'
$null = aws cloudformation describe-stacks --stack-name $CloudFrontStackName --region $env:REGION 2>$null
$CfChangeSetType = if ($LASTEXITCODE -ne 0) { 'CREATE' } else { 'UPDATE' }
$ErrorActionPreference = $prevEAP

aws cloudformation create-change-set `
    --stack-name      $CloudFrontStackName `
    --change-set-name $CloudFrontChangeSetName `
    --change-set-type $CfChangeSetType `
    --template-body   $CloudFrontTemplateBody `
    --region          $env:REGION `
    --parameters      "ParameterKey=FoundationStackName,ParameterValue=$($env:FOUNDATION_STACK_NAME)"
if ($LASTEXITCODE -ne 0) { throw "Failed to create CloudFront changeset." }

Write-Host "Waiting for CloudFront changeset..."
aws cloudformation wait change-set-create-complete `
    --stack-name      $CloudFrontStackName `
    --change-set-name $CloudFrontChangeSetName `
    --region          $env:REGION
if ($LASTEXITCODE -ne 0) { throw "CloudFront changeset creation failed." }

Write-Host "Executing CloudFront changeset (distribution deploy takes 5-10 min)..."
aws cloudformation execute-change-set `
    --stack-name      $CloudFrontStackName `
    --change-set-name $CloudFrontChangeSetName `
    --region          $env:REGION
if ($LASTEXITCODE -ne 0) { throw "Failed to execute CloudFront changeset." }

$CfWaitCmd = if ($CfChangeSetType -eq 'CREATE') { 'stack-create-complete' } else { 'stack-update-complete' }
aws cloudformation wait $CfWaitCmd `
    --stack-name $CloudFrontStackName `
    --region     $env:REGION
if ($LASTEXITCODE -ne 0) { throw "CloudFront stack operation failed." }
Write-Host "CloudFront stack deployed." -ForegroundColor Green

# Fetch outputs
$CloudFrontURL = aws cloudformation describe-stacks `
    --stack-name $CloudFrontStackName --region $env:REGION `
    --query "Stacks[0].Outputs[?OutputKey=='CloudFrontURL'].OutputValue" `
    --output text
$DistributionId = aws cloudformation describe-stacks `
    --stack-name $CloudFrontStackName --region $env:REGION `
    --query "Stacks[0].Outputs[?OutputKey=='CloudFrontDistributionId'].OutputValue" `
    --output text

Write-Host "  CloudFront URL:  $CloudFrontURL"
Write-Host "  Distribution ID: $DistributionId"

# Persist to config
Add-Content -Path $ConfigFile -Encoding UTF8 -Value ""
Add-Content -Path $ConfigFile -Encoding UTF8 -Value "# CloudFront (added by 03-deploy-frontend.ps1)"
Add-Content -Path $ConfigFile -Encoding UTF8 -Value "`$env:CLOUDFRONT_STACK_NAME = '$CloudFrontStackName'"
Add-Content -Path $ConfigFile -Encoding UTF8 -Value "`$env:CLOUDFRONT_URL        = '$CloudFrontURL'"
Add-Content -Path $ConfigFile -Encoding UTF8 -Value "`$env:CLOUDFRONT_DIST_ID    = '$DistributionId'"

# ================================================================
# STEP 3: S3 sync
# ================================================================
Write-Host ""
Write-Host "Step 3: Syncing frontend files..."

$TempDir = Join-Path $env:TEMP "cfu-frontend-$([System.Guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $TempDir | Out-Null

Copy-Item "$RootDir\frontend\index.html" $TempDir
Copy-Item "$RootDir\frontend\style.css"  $TempDir

$AppJs = Get-Content "$RootDir\frontend\app.js" -Raw
$AppJs = $AppJs -replace '__API_URL__', $env:API_URL
$AppJs = $AppJs -replace '__API_KEY__', $env:API_KEY
Set-Content -Path "$TempDir\app.js" -Value $AppJs -Encoding UTF8

aws s3 sync $TempDir "s3://$($env:FRONTEND_BUCKET)/" `
    --region $env:REGION `
    --cache-control 'no-cache, no-store, must-revalidate' `
    --delete
$SyncExit = $LASTEXITCODE

Remove-Item $TempDir -Recurse -Force -ErrorAction SilentlyContinue
if ($SyncExit -ne 0) { throw "S3 sync failed." }

# ================================================================
# STEP 4: CloudFront invalidation
# ================================================================
Write-Host ""
Write-Host "Step 4: Invalidating CloudFront cache..."
$InvalidationId = aws cloudfront create-invalidation `
    --distribution-id $DistributionId `
    --paths '/*' `
    --query 'Invalidation.Id' `
    --output text
if ($LASTEXITCODE -ne 0) { throw "CloudFront invalidation failed." }
Write-Host "  Invalidation: $InvalidationId"
aws cloudfront wait invalidation-completed `
    --distribution-id $DistributionId `
    --id $InvalidationId
Write-Host "  Cache cleared." -ForegroundColor Green

# ================================================================
# TEST GATE
# ================================================================
Write-Host ""
Write-Host "==============================================" -ForegroundColor Cyan
Write-Host "Phase 3 Test Gate"
Write-Host "==============================================" -ForegroundColor Cyan
Write-Host ""

Write-Host "Verifying API URL in deployed app.js:"
$DeployedAppJs = aws s3 cp "s3://$($env:FRONTEND_BUCKET)/app.js" - --region $env:REGION 2>&1
($DeployedAppJs | Select-String 'const API_URL').ToString()

Write-Host ""
Write-Host "Testing HTTPS reachability..."
try {
    $Resp = Invoke-WebRequest -Uri $CloudFrontURL -UseBasicParsing -TimeoutSec 20
    Write-Host "  HTTP $($Resp.StatusCode) - frontend reachable" -ForegroundColor Green
} catch {
    Write-Warning "  Could not reach CloudFront URL yet - distribution may still be propagating (allow 2-5 min)"
}

Write-Host ""
Write-Host "==============================================" -ForegroundColor Green
Write-Host "Phase 3 COMPLETE"
Write-Host "  Frontend (HTTPS): $CloudFrontURL"
Write-Host "  Distribution ID:  $DistributionId"
Write-Host "  S3 website (now private): $($env:FRONTEND_URL)"
Write-Host "==============================================" -ForegroundColor Green
