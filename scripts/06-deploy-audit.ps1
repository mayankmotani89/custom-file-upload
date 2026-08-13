# Phase 6: Package and deploy Audit Logger Lambda + DynamoDB Streams event source mapping
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'

$ScriptDir  = $PSScriptRoot
$RootDir    = Split-Path $ScriptDir -Parent
$ConfigFile = Join-Path $ScriptDir 'config.ps1'

. $ConfigFile

$StackName = 'custom-file-upload-audit'
$Timestamp = Get-Date -Format 'yyyyMMddHHmmss'

Write-Host "==============================================" -ForegroundColor Cyan
Write-Host "Phase 6: Deploying Audit Logger"
Write-Host "==============================================" -ForegroundColor Cyan

Write-Host ""
Write-Host "Packaging audit-logger Lambda..."
$ZipPath = Join-Path $env:TEMP "custom-file-upload-audit-logger-$Timestamp.zip"
$S3Key   = "lambda/audit-logger/$Timestamp.zip"

if (Test-Path $ZipPath) { Remove-Item $ZipPath -Force }
Compress-Archive -Path "$RootDir\lambdas\audit-logger\index.mjs" -DestinationPath $ZipPath

Write-Host "Uploading to s3://$($env:ARTIFACTS_BUCKET)/$S3Key ..."
aws s3 cp $ZipPath "s3://$($env:ARTIFACTS_BUCKET)/$S3Key" --region $env:REGION
if ($LASTEXITCODE -ne 0) { throw "S3 upload failed." }
Remove-Item $ZipPath -Force -ErrorAction SilentlyContinue

Write-Host ""
Write-Host "Deploying CloudFormation stack: $StackName ..."

# Write template to temp file (avoid PowerShell argument splitting on multi-line YAML)
$TmpTemplate = [System.IO.Path]::GetTempFileName() + '.yaml'
Copy-Item "$RootDir\cloudformation\06-audit.yaml" $TmpTemplate

# Write params JSON to temp file (no BOM - AWS CLI rejects UTF-8 BOM)
$ParamsArr = @(
    [pscustomobject]@{ ParameterKey = 'FoundationStackName'; ParameterValue = $env:FOUNDATION_STACK_NAME }
    [pscustomobject]@{ ParameterKey = 'AuditLoggerLambdaS3Key'; ParameterValue = $S3Key }
)
$TmpParams = [System.IO.Path]::GetTempFileName() + '.json'
[System.IO.File]::WriteAllText($TmpParams,
    ($ParamsArr | ConvertTo-Json -Compress),
    [System.Text.UTF8Encoding]::new($false))

$TmpTemplateUri = 'file://' + $TmpTemplate.Replace('\', '/')
$TmpParamsUri   = 'file://' + $TmpParams.Replace('\', '/')

# Detect CREATE vs UPDATE
$prevEAP = $ErrorActionPreference
$ErrorActionPreference = 'SilentlyContinue'
$null = aws cloudformation describe-stacks --stack-name $StackName --region $env:REGION 2>$null
$ChangeSetType = if ($LASTEXITCODE -ne 0) { 'CREATE' } else { 'UPDATE' }
$ErrorActionPreference = $prevEAP

$ChangeSetName = "deploy-$Timestamp"
try {
    aws cloudformation create-change-set `
        --stack-name      $StackName `
        --change-set-name $ChangeSetName `
        --change-set-type $ChangeSetType `
        --template-body   $TmpTemplateUri `
        --capabilities    CAPABILITY_NAMED_IAM `
        --region          $env:REGION `
        --parameters      $TmpParamsUri
    if ($LASTEXITCODE -ne 0) { throw "Failed to create changeset." }

    Write-Host "Waiting for changeset..."
    aws cloudformation wait change-set-create-complete `
        --stack-name $StackName --change-set-name $ChangeSetName --region $env:REGION
    if ($LASTEXITCODE -ne 0) { throw "Changeset creation failed." }

    Write-Host "Executing changeset..."
    aws cloudformation execute-change-set `
        --stack-name $StackName --change-set-name $ChangeSetName --region $env:REGION
    if ($LASTEXITCODE -ne 0) { throw "Failed to execute changeset." }

    $WaitCmd = if ($ChangeSetType -eq 'CREATE') { 'stack-create-complete' } else { 'stack-update-complete' }
    Write-Host "Waiting for $WaitCmd..."
    aws cloudformation wait $WaitCmd --stack-name $StackName --region $env:REGION
    if ($LASTEXITCODE -ne 0) { throw "CloudFormation stack operation failed." }
    Write-Host "Stack deployed successfully." -ForegroundColor Green
} finally {
    Remove-Item $TmpTemplate, $TmpParams -Force -ErrorAction SilentlyContinue
}

Write-Host ""
Write-Host "==============================================" -ForegroundColor Cyan
Write-Host "Phase 6 Test Gates"
Write-Host "==============================================" -ForegroundColor Cyan

Write-Host ""
Write-Host "1. Verifying DynamoDB stream event source mapping..."
aws lambda list-event-source-mappings `
    --function-name custom-file-upload-audit-logger `
    --region $env:REGION `
    --query 'EventSourceMappings[*].{Source:EventSourceArn,State:State,BatchSize:BatchSize}' `
    --output table

Write-Host ""
Write-Host "2. Upload a file through the frontend and check audit logs:"
Write-Host "   aws s3 ls s3://$($env:AUDIT_BUCKET)/audit/ --recursive --region $($env:REGION)"
Write-Host ""
Write-Host "3. Download and inspect a log file:"
Write-Host "   aws s3 cp s3://$($env:AUDIT_BUCKET)/audit/YYYY/MM/DD/FILE.json `$env:TEMP\audit.json --region $($env:REGION)"
Write-Host "   Get-Content `$env:TEMP\audit.json | ConvertFrom-Json | ConvertTo-Json -Depth 10"

Write-Host ""
Write-Host "==============================================" -ForegroundColor Green
Write-Host "Phase 6 COMPLETE - Full pipeline deployed!"
Write-Host "==============================================" -ForegroundColor Green
Write-Host ""
Write-Host "End-to-end verification:"
Write-Host "  Clean file:   upload any file   -> status reaches 'completed'"
Write-Host "  Bad file:     upload file with 'bad' in name -> status reaches 'infected'"
Write-Host "  Frontend:     $($env:FRONTEND_URL)"
Write-Host "  API:          $($env:API_URL)"
Write-Host "  Audit logs:   aws s3 ls s3://$($env:AUDIT_BUCKET)/audit/ --recursive --region $($env:REGION)"
