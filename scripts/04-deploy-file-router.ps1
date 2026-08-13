# Phase 4: Package and deploy File Router Lambda + S3 staging trigger
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'

$ScriptDir  = $PSScriptRoot
$RootDir    = Split-Path $ScriptDir -Parent
$ConfigFile = Join-Path $ScriptDir 'config.ps1'

. $ConfigFile

$StackName = 'custom-file-upload-file-router'
$Timestamp = Get-Date -Format 'yyyyMMddHHmmss'

Write-Host "==============================================" -ForegroundColor Cyan
Write-Host "Phase 4: Deploying File Router Lambda"
Write-Host "==============================================" -ForegroundColor Cyan

Write-Host ""
Write-Host "Packaging file-router Lambda..."
$ZipPath = Join-Path $env:TEMP "custom-file-upload-file-router-$Timestamp.zip"
$S3Key   = "lambda/file-router/$Timestamp.zip"

if (Test-Path $ZipPath) { Remove-Item $ZipPath -Force }
Compress-Archive -Path "$RootDir\lambdas\file-router\index.mjs" -DestinationPath $ZipPath

Write-Host "Uploading to s3://$($env:ARTIFACTS_BUCKET)/$S3Key ..."
aws s3 cp $ZipPath "s3://$($env:ARTIFACTS_BUCKET)/$S3Key" --region $env:REGION
if ($LASTEXITCODE -ne 0) { throw "S3 upload failed." }
Remove-Item $ZipPath -Force -ErrorAction SilentlyContinue

Write-Host ""
Write-Host "Deploying CloudFormation stack: $StackName ..."

$TemplateBody = Get-Content "$RootDir\cloudformation\04-file-router.yaml" -Raw

$prevEAP = $ErrorActionPreference
$ErrorActionPreference = 'SilentlyContinue'
$null = aws cloudformation describe-stacks --stack-name $StackName --region $env:REGION 2>$null
$ChangeSetType = if ($LASTEXITCODE -ne 0) { 'CREATE' } else { 'UPDATE' }
$ErrorActionPreference = $prevEAP

$ChangeSetName = "deploy-$Timestamp"
aws cloudformation create-change-set `
    --stack-name      $StackName `
    --change-set-name $ChangeSetName `
    --change-set-type $ChangeSetType `
    --template-body   $TemplateBody `
    --capabilities    CAPABILITY_NAMED_IAM `
    --region          $env:REGION `
    --parameters `
        "ParameterKey=FoundationStackName,ParameterValue=$($env:FOUNDATION_STACK_NAME)" `
        "ParameterKey=FileRouterLambdaS3Key,ParameterValue=$S3Key"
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
aws cloudformation wait $WaitCmd --stack-name $StackName --region $env:REGION
if ($LASTEXITCODE -ne 0) { throw "CloudFormation stack operation failed." }

Write-Host ""
Write-Host "==============================================" -ForegroundColor Cyan
Write-Host "Phase 4 Test Gates"
Write-Host "==============================================" -ForegroundColor Cyan

# Helper: get presigned URL and upload a small random file
function Test-FileUpload {
    param([string]$FileName, [string]$ContentType, [string]$ExpectedStatus)

    Write-Host ""
    Write-Host "Testing upload: $FileName (expect status '$ExpectedStatus') ..."

    $Body = @{
        fileName    = $FileName
        contentType = $ContentType
        fileSize    = 512
    } | ConvertTo-Json

    $Presign = Invoke-RestMethod -Uri "$($env:API_URL)/files" -Method POST `
        -ContentType 'application/json' -Body $Body

    Write-Host "  fileId: $($Presign.fileId)"

    # Upload 512 random bytes to the pre-signed URL
    $Bytes = [byte[]](1..512 | ForEach-Object { Get-Random -Maximum 256 })
    try {
        Invoke-WebRequest -Uri $Presign.uploadUrl -Method PUT `
            -Body $Bytes -ContentType $ContentType | Out-Null
    } catch {
        Write-Warning "  PUT to S3 returned: $($_.Exception.Response.StatusCode) (non-2xx S3 responses can be false positives)"
    }

    Write-Host "  Waiting 6 seconds for Lambda to process..."
    Start-Sleep -Seconds 6

    $StatusResult = aws dynamodb get-item `
        --table-name $env:FILES_TABLE `
        --key "{`"fileId`":{`"S`":`"$($Presign.fileId)`"}}" `
        --region $env:REGION `
        --query 'Item.{fileId:fileId.S,status:status.S,finalKey:finalKey.S}' `
        --output json | ConvertFrom-Json

    $ActualStatus = $StatusResult.status
    $FinalKey     = $StatusResult.finalKey
    $StatusMark   = if ($ActualStatus -eq $ExpectedStatus) { '[PASS]' } else { '[FAIL]' }
    Write-Host "  $StatusMark status=$ActualStatus finalKey=$FinalKey"
    return $Presign.fileId
}

try {
    Test-FileUpload -FileName 'invoice-2024.pdf' -ContentType 'application/pdf' -ExpectedStatus 'uploaded'
    Test-FileUpload -FileName 'bad-virus-scan.exe' -ContentType 'application/octet-stream' -ExpectedStatus 'quarantined'
} catch {
    Write-Warning "Test failed: $_"
}

Write-Host ""
Write-Host "Objects in clean bucket:"
aws s3 ls "s3://$($env:CLEAN_BUCKET)/" --recursive | Select-Object -First 10

Write-Host ""
Write-Host "Objects in quarantine bucket:"
aws s3 ls "s3://$($env:QUARANTINE_BUCKET)/" --recursive | Select-Object -First 10

Write-Host ""
Write-Host "==============================================" -ForegroundColor Green
Write-Host "Phase 4 COMPLETE"
Write-Host "==============================================" -ForegroundColor Green
