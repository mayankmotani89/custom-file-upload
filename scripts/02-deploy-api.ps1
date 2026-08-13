# Phase 2: Package and deploy Lambda functions (presign + status) + API Gateway
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'

$ScriptDir  = $PSScriptRoot
$RootDir    = Split-Path $ScriptDir -Parent
$ConfigFile = Join-Path $ScriptDir 'config.ps1'

. $ConfigFile   # load shared config

$StackName = 'custom-file-upload-api'
$Timestamp = Get-Date -Format 'yyyyMMddHHmmss'

Write-Host "==============================================" -ForegroundColor Cyan
Write-Host "Phase 2: Deploying API Stack (Lambda + API Gateway)"
Write-Host "==============================================" -ForegroundColor Cyan

function Compress-Lambda {
    param([string]$Name)
    $SrcDir   = Join-Path $RootDir "lambdas\$Name"
    $ZipPath  = Join-Path $env:TEMP "custom-file-upload-$Name-$Timestamp.zip"
    $S3Key    = "lambda/$Name/$Timestamp.zip"

    Write-Host ""
    Write-Host "Packaging Lambda: $Name ..."

    # Remove existing ZIP if present (Compress-Archive won't overwrite by default)
    if (Test-Path $ZipPath) { Remove-Item $ZipPath -Force }

    Compress-Archive -Path "$SrcDir\index.mjs" -DestinationPath $ZipPath

    Write-Host "Uploading to s3://$($env:ARTIFACTS_BUCKET)/$S3Key ..."
    aws s3 cp $ZipPath "s3://$($env:ARTIFACTS_BUCKET)/$S3Key" --region $env:REGION 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "S3 upload failed for $Name" }
    Write-Host "  Upload complete." -ForegroundColor Gray

    Remove-Item $ZipPath -Force -ErrorAction SilentlyContinue
    return $S3Key
}

$PresignS3Key = Compress-Lambda 'presign'
$StatusS3Key  = Compress-Lambda 'status'

Write-Host ""
Write-Host "Deploying CloudFormation stack: $StackName ..."

# Check if stack already exists
$StackStatus = aws cloudformation describe-stacks `
    --stack-name $StackName --region $env:REGION `
    --query 'Stacks[0].StackStatus' --output text 2>&1
$ChangeSetType = if ($LASTEXITCODE -ne 0) { 'CREATE' } else { 'UPDATE' }

# Write template + params to temp files (avoid Windows path / quoting issues)
$TmpTemplate = [System.IO.Path]::GetTempFileName() + '.yaml'
Copy-Item "$RootDir\cloudformation\02-api.yaml" $TmpTemplate

$ParamsArr = @(
    [pscustomobject]@{ ParameterKey = 'FoundationStackName'; ParameterValue = $env:FOUNDATION_STACK_NAME }
    [pscustomobject]@{ ParameterKey = 'PresignLambdaS3Key';  ParameterValue = $PresignS3Key }
    [pscustomobject]@{ ParameterKey = 'StatusLambdaS3Key';   ParameterValue = $StatusS3Key }
)
$TmpParams = [System.IO.Path]::GetTempFileName() + '.json'
[System.IO.File]::WriteAllText($TmpParams,
    ($ParamsArr | ConvertTo-Json -Compress),
    [System.Text.UTF8Encoding]::new($false))

$TmpTemplateUri = 'file://' + $TmpTemplate.Replace('\', '/')
$TmpParamsUri   = 'file://' + $TmpParams.Replace('\', '/')

$ChangeSetName = "deploy-$Timestamp"
try {
    aws cloudformation create-change-set `
        --stack-name      $StackName `
        --change-set-name $ChangeSetName `
        --change-set-type $ChangeSetType `
        --template-body   $TmpTemplateUri `
        --capabilities    CAPABILITY_IAM `
        --region          $env:REGION `
        --parameters      $TmpParamsUri
    if ($LASTEXITCODE -ne 0) { throw "Failed to create changeset." }

    Write-Host "Waiting for changeset to be created..."
    aws cloudformation wait change-set-create-complete `
        --stack-name $StackName --change-set-name $ChangeSetName --region $env:REGION
    if ($LASTEXITCODE -ne 0) { throw "Changeset creation failed." }

    Write-Host "Executing changeset..."
    aws cloudformation execute-change-set `
        --stack-name $StackName --change-set-name $ChangeSetName --region $env:REGION
    if ($LASTEXITCODE -ne 0) { throw "Failed to execute changeset." }

    $WaitCmd = if ($ChangeSetType -eq 'CREATE') { 'stack-create-complete' } else { 'stack-update-complete' }
    aws cloudformation wait $WaitCmd --stack-name $StackName --region $env:REGION
    if ($LASTEXITCODE -ne 0) { throw "CloudFormation stack operation failed." }
} finally {
    Remove-Item $TmpTemplate, $TmpParams -Force -ErrorAction SilentlyContinue
}

Write-Host ""
Write-Host "Fetching API URL and API key..."
$ApiUrl = aws cloudformation describe-stacks `
    --stack-name $StackName `
    --region $env:REGION `
    --query "Stacks[0].Outputs[?OutputKey=='ApiUrl'].OutputValue" `
    --output text

$ApiKeyId = aws cloudformation describe-stacks `
    --stack-name $StackName `
    --region $env:REGION `
    --query "Stacks[0].Outputs[?OutputKey=='ApiKeyId'].OutputValue" `
    --output text

$ApiKeyValue = aws apigateway get-api-key `
    --api-key $ApiKeyId `
    --include-value `
    --region $env:REGION `
    --query 'value' `
    --output text

# Append to config
Add-Content -Path $ConfigFile -Encoding UTF8 -Value ""
Add-Content -Path $ConfigFile -Encoding UTF8 -Value "# API (added by 02-deploy-api.ps1)"
Add-Content -Path $ConfigFile -Encoding UTF8 -Value "`$env:API_STACK_NAME = '$StackName'"
Add-Content -Path $ConfigFile -Encoding UTF8 -Value "`$env:API_URL        = '$ApiUrl'"
Add-Content -Path $ConfigFile -Encoding UTF8 -Value "`$env:API_KEY_ID     = '$ApiKeyId'"
Add-Content -Path $ConfigFile -Encoding UTF8 -Value "`$env:API_KEY        = '$ApiKeyValue'"

Write-Host "API Key ID:    $ApiKeyId"
Write-Host "API Key Value: $ApiKeyValue" -ForegroundColor Yellow

Write-Host ""
Write-Host "==============================================" -ForegroundColor Cyan
Write-Host "Phase 2 Test Gate"
Write-Host "==============================================" -ForegroundColor Cyan
Write-Host ""
Write-Host "API URL: $ApiUrl"
Write-Host ""
Write-Host "Testing POST /files ..."

$Body = '{"fileName":"test-invoice.pdf","contentType":"application/pdf","fileSize":1024}'
$ApiHeaders = @{ 'x-api-key' = $ApiKeyValue }
try {
    $Response = Invoke-RestMethod -Uri "$ApiUrl/files" -Method POST `
        -ContentType 'application/json' -Body $Body -Headers $ApiHeaders
    Write-Host "Response: fileId=$($Response.fileId)"
    Write-Host ""

    Write-Host "Testing GET /files/$($Response.fileId) ..."
    $Status = Invoke-RestMethod -Uri "$ApiUrl/files/$($Response.fileId)" -Method GET -Headers $ApiHeaders
    Write-Host "Status: $($Status | ConvertTo-Json -Depth 3)"

    Write-Host ""
    Write-Host "Verifying DynamoDB record..."
    aws dynamodb get-item `
        --table-name $env:FILES_TABLE `
        --key "{`"fileId`":{`"S`":`"$($Response.fileId)`"}}" `
        --region $env:REGION `
        --query 'Item.{fileId:fileId.S,status:status.S,fileName:fileName.S}' `
        --output table
} catch {
    Write-Warning "API test failed: $_"
}

Write-Host ""
Write-Host "==============================================" -ForegroundColor Green
Write-Host "Phase 2 COMPLETE"
Write-Host "API URL: $ApiUrl"
Write-Host "==============================================" -ForegroundColor Green
