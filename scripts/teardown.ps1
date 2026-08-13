# Teardown: delete all CloudFormation stacks and empty all S3 buckets.
# WARNING: This is destructive and irreversible.
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'

$ScriptDir  = $PSScriptRoot
$ConfigFile = Join-Path $ScriptDir 'config.ps1'

. $ConfigFile

Write-Host "==============================================" -ForegroundColor Red
Write-Host "WARNING: This will DELETE all resources!"
Write-Host "Region: $($env:REGION) | Account: $($env:ACCOUNT_ID)"
Write-Host "==============================================" -ForegroundColor Red

$Confirm = Read-Host "Type 'yes' to confirm"
if ($Confirm -ne 'yes') {
    Write-Host "Aborted." -ForegroundColor Yellow
    exit 0
}

function Remove-Stack ([string]$Name) {
    $Status = aws cloudformation describe-stacks `
        --stack-name $Name --region $env:REGION `
        --query 'Stacks[0].StackStatus' --output text 2>&1
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Stack not found (already deleted): $Name"
        return
    }
    Write-Host "Deleting stack: $Name ..."
    aws cloudformation delete-stack --stack-name $Name --region $env:REGION
    aws cloudformation wait stack-delete-complete --stack-name $Name --region $env:REGION
    Write-Host "Deleted: $Name" -ForegroundColor Green
}

function Clear-S3Bucket ([string]$Bucket) {
    $Exists = aws s3api head-bucket --bucket $Bucket --region $env:REGION 2>&1
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Bucket not found (already deleted): $Bucket"
        return
    }

    Write-Host "Emptying bucket: $Bucket ..."

    # Delete all current objects
    aws s3 rm "s3://$Bucket" --recursive --region $env:REGION

    # Delete all versioned objects (for versioning-enabled buckets)
    foreach ($VersionType in @('Versions', 'DeleteMarkers')) {
        $RawVersions = aws s3api list-object-versions `
            --bucket $Bucket --region $env:REGION `
            --query "$VersionType[*].{Key:Key,VersionId:VersionId}" `
            --output json 2>$null | ConvertFrom-Json

        if ($RawVersions -and $RawVersions.Count -gt 0) {
            $DeletePayload = @{
                Objects = $RawVersions | ForEach-Object { @{ Key = $_.Key; VersionId = $_.VersionId } }
                Quiet   = $true
            } | ConvertTo-Json -Depth 5

            $TmpFile = [System.IO.Path]::GetTempFileName()
            $DeletePayload | Set-Content $TmpFile -Encoding UTF8
            aws s3api delete-objects --bucket $Bucket --region $env:REGION --delete "file:///$($TmpFile.Replace('\','/'))"
            Remove-Item $TmpFile -Force -ErrorAction SilentlyContinue
        }
    }
}

# Delete stacks in reverse dependency order
Remove-Stack 'custom-file-upload-audit'
Remove-Stack 'custom-file-upload-fargate'
Remove-Stack 'custom-file-upload-file-router'
Remove-Stack 'custom-file-upload-api'

# Empty buckets before deleting foundation (CloudFormation cannot delete non-empty buckets)
Write-Host ""
Write-Host "Emptying S3 buckets..."
foreach ($Bucket in @(
    $env:STAGING_BUCKET,
    $env:QUARANTINE_BUCKET,
    $env:CLEAN_BUCKET,
    $env:SALESFORCE_BUCKET,
    $env:AUDIT_BUCKET,
    $env:FRONTEND_BUCKET,
    $env:ARTIFACTS_BUCKET
)) {
    if ($Bucket) { Clear-S3Bucket $Bucket }
}

Remove-Stack 'custom-file-upload-foundation'

Write-Host ""
Write-Host "Removing local config..."
Remove-Item $ConfigFile -Force -ErrorAction SilentlyContinue

Write-Host ""
Write-Host "==============================================" -ForegroundColor Green
Write-Host "Teardown complete. All resources deleted."
Write-Host ""
Write-Host "Note: DynamoDB table has DeletionPolicy:Retain."
Write-Host "Delete it manually if needed:"
Write-Host "  aws dynamodb delete-table --table-name custom-file-upload-files --region $($env:REGION)"
Write-Host "==============================================" -ForegroundColor Green
