# Resume: scale Fargate services back to 1 after a pause.
# Pause with: .\scripts\pause.ps1
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'config.ps1')

$Cluster = 'custom-file-upload-cluster'
$Region  = $env:REGION
$Services = @('custom-file-upload-task-runner', 'custom-file-upload-salesforce-uploader')

Write-Host 'Resuming Fargate services (scaling to 1)...' -ForegroundColor Cyan
foreach ($Svc in $Services) {
    aws ecs update-service --cluster $Cluster --service $Svc --desired-count 1 --region $Region | Out-Null
    Write-Host "  $Svc -> 1" -ForegroundColor Yellow
}

Write-Host ''
Write-Host 'Waiting for tasks to become healthy...'
aws ecs wait services-stable --cluster $Cluster --services $Services --region $Region
Write-Host 'Fargate tasks running.' -ForegroundColor Green
Write-Host ''
aws ecs describe-services --cluster $Cluster --services $Services --region $Region `
    --query 'services[].{service:serviceName,desired:desiredCount,running:runningCount}' --output table
