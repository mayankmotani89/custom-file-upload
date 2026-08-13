# Pause: scale Fargate services to 0 to stop billing while not in use.
# Resume with: .\scripts\resume.ps1
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'config.ps1')

$Cluster = 'custom-file-upload-cluster'
$Region  = $env:REGION
$Services = @('custom-file-upload-task-runner', 'custom-file-upload-salesforce-uploader')

Write-Host 'Pausing Fargate services (scaling to 0)...' -ForegroundColor Cyan
foreach ($Svc in $Services) {
    aws ecs update-service --cluster $Cluster --service $Svc --desired-count 0 --region $Region | Out-Null
    Write-Host "  $Svc -> 0" -ForegroundColor Yellow
}

Write-Host ''
Write-Host 'Waiting for tasks to stop...'
aws ecs wait services-stable --cluster $Cluster --services $Services --region $Region
Write-Host 'All Fargate tasks stopped.' -ForegroundColor Green
Write-Host ''
Write-Host 'Running tasks now:' -ForegroundColor Gray
aws ecs describe-services --cluster $Cluster --services $Services --region $Region `
    --query 'services[].{service:serviceName,desired:desiredCount,running:runningCount}' --output table
Write-Host ''
Write-Host 'Cost saving: ~$0.65/day while paused.' -ForegroundColor Green
Write-Host 'To resume: .\scripts\resume.ps1'
