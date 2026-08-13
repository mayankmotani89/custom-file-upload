# Master deploy script — runs all phases in sequence.
#
# Usage (from repo root):
#   .\scripts\deploy.ps1                # deploy all 6 phases
#   .\scripts\deploy.ps1 -StartPhase 1 -EndPhase 3   # deploy phases 1–3 only
#
# First time on a new machine, allow local scripts to run:
#   Set-ExecutionPolicy -ExecutionPolicy RemoteSigned -Scope CurrentUser
#
[CmdletBinding()]
param(
    [int]$StartPhase = 1,
    [int]$EndPhase   = 6
)
$ErrorActionPreference = 'Stop'

$ScriptDir = $PSScriptRoot

Write-Host "==============================================" -ForegroundColor Cyan
Write-Host "Custom File Upload — Full Deploy"
Write-Host "Phases $StartPhase → $EndPhase"
Write-Host "==============================================" -ForegroundColor Cyan

# Verify prerequisites
function Assert-Command ([string]$Name, [string]$Hint = '') {
    if (-not (Get-Command $Name -ErrorAction SilentlyContinue)) {
        throw "$Name not found. $Hint"
    }
}

Assert-Command 'aws'    'Install AWS CLI v2: https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html'
Assert-Command 'docker' 'Install Docker Desktop for Windows: https://docs.docker.com/desktop/install/windows-install/'

# Verify AWS credentials
$null = aws sts get-caller-identity --query Account --output text
if ($LASTEXITCODE -ne 0) { throw "AWS credentials not configured. Run 'aws configure'." }

function Get-PhaseName ([int]$Phase) {
    switch ($Phase) {
        1 { 'foundation' }
        2 { 'api' }
        3 { 'frontend' }
        4 { 'file-router' }
        5 { 'fargate' }
        6 { 'audit' }
        default { 'unknown' }
    }
}

for ($Phase = $StartPhase; $Phase -le $EndPhase; $Phase++) {
    $PhaseName = Get-PhaseName $Phase
    $Script    = Join-Path $ScriptDir "0$Phase-deploy-$PhaseName.ps1"

    Write-Host ""
    Write-Host ">>> Starting Phase $Phase: $PhaseName" -ForegroundColor Yellow

    if (-not (Test-Path $Script)) {
        Write-Warning "Script not found: $Script — skipping"
        continue
    }

    & $Script
    if ($LASTEXITCODE -ne 0) {
        throw "Phase $Phase ($PhaseName) failed with exit code $LASTEXITCODE"
    }

    Write-Host ">>> Phase $Phase complete" -ForegroundColor Green
}

Write-Host ""
Write-Host "==============================================" -ForegroundColor Green
Write-Host "All phases deployed successfully!"

$ConfigFile = Join-Path $ScriptDir 'config.ps1'
if (Test-Path $ConfigFile) {
    . $ConfigFile
    Write-Host ""
    Write-Host "Summary:"
    Write-Host "  Frontend:  $($env:FRONTEND_URL)"
    Write-Host "  API:       $($env:API_URL)"
    Write-Host "  Table:     $($env:FILES_TABLE)"
    Write-Host "  Region:    $($env:REGION)"
}
Write-Host "==============================================" -ForegroundColor Green
