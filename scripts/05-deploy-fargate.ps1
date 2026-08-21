# Phase 5: Build Docker images, push to ECR, deploy ECS services + auto-scaling
# Requires: Docker Desktop running on Windows
[CmdletBinding()]
param(
    [string]$Tag = 'latest'
)
$ErrorActionPreference = 'Stop'

$ScriptDir  = $PSScriptRoot
$RootDir    = Split-Path $ScriptDir -Parent
$ConfigFile = Join-Path $ScriptDir 'config.ps1'

. $ConfigFile

$StackName   = 'custom-file-upload-fargate'
$EcrRegistry = "$($env:ACCOUNT_ID).dkr.ecr.$($env:REGION).amazonaws.com"

Write-Host "==============================================" -ForegroundColor Cyan
Write-Host "Phase 5: Building and Deploying Fargate Services"
Write-Host "==============================================" -ForegroundColor Cyan
Write-Host ""
Write-Host "ECR Registry: $EcrRegistry"
Write-Host "Image tag:    $Tag"

# Verify Docker is running
try {
    docker info *>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw }
} catch {
    throw "Docker is not running. Start Docker Desktop and try again."
}

# ---------------------------------------------------------------
# Helper: build JSON parameters array for CloudFormation.
# Uses ConvertTo-Json so comma-separated list values (SubnetIds)
# are properly quoted and don't confuse the CLI shorthand parser.
# ---------------------------------------------------------------
# ---------------------------------------------------------------
# Helper: create-change-set -> wait -> execute -> wait.
# Writes both the template and params to temp files (no-BOM UTF-8)
# so multi-line YAML and comma-containing values pass correctly.
# ---------------------------------------------------------------
function Deploy-CfnStack {
    param(
        [string]  $StackName,
        [string]  $TemplatePath,   # local file path to the YAML
        [string]  $ChangeSetType,
        [hashtable]$Params
    )
    $ChangeSetName = "deploy-$(Get-Date -Format 'yyyyMMddHHmmss')"
    Write-Host "  Creating changeset ($ChangeSetType) ..."

    # Write template to temp file (avoid PowerShell inline string splitting on YAML)
    $TmpTemplate = [System.IO.Path]::GetTempFileName() + '.yaml'
    Copy-Item $TemplatePath $TmpTemplate

    # Write params JSON to temp file (no BOM — AWS CLI rejects UTF-8 BOM)
    $ParamsArr = foreach ($key in $Params.Keys) {
        [pscustomobject]@{ ParameterKey = $key; ParameterValue = $Params[$key] }
    }
    $TmpParams = [System.IO.Path]::GetTempFileName() + '.json'
    [System.IO.File]::WriteAllText($TmpParams,
        ($ParamsArr | ConvertTo-Json -Compress),
        [System.Text.UTF8Encoding]::new($false))

    $TmpTemplateUri = 'file://' + $TmpTemplate.Replace('\', '/')
    $TmpParamsUri   = 'file://' + $TmpParams.Replace('\', '/')

    try {
        aws cloudformation create-change-set `
            --stack-name      $StackName `
            --change-set-name $ChangeSetName `
            --change-set-type $ChangeSetType `
            --template-body   $TmpTemplateUri `
            --capabilities    CAPABILITY_NAMED_IAM `
            --region          $env:REGION `
            --parameters      $TmpParamsUri
        if ($LASTEXITCODE -ne 0) { throw "Failed to create changeset for $StackName." }

        Write-Host "  Waiting for changeset ..."
        aws cloudformation wait change-set-create-complete `
            --stack-name $StackName --change-set-name $ChangeSetName --region $env:REGION
        if ($LASTEXITCODE -ne 0) { throw "Changeset creation failed for $StackName." }

        Write-Host "  Executing changeset ..."
        aws cloudformation execute-change-set `
            --stack-name $StackName --change-set-name $ChangeSetName --region $env:REGION
        if ($LASTEXITCODE -ne 0) { throw "Failed to execute changeset for $StackName." }

        $WaitCmd = if ($ChangeSetType -eq 'CREATE') { 'stack-create-complete' } else { 'stack-update-complete' }
        Write-Host "  Waiting for $WaitCmd ..."
        aws cloudformation wait $WaitCmd --stack-name $StackName --region $env:REGION
        if ($LASTEXITCODE -ne 0) { throw "Stack $StackName operation failed." }
        Write-Host "  Done." -ForegroundColor Green
    } finally {
        Remove-Item $TmpTemplate, $TmpParams -Force -ErrorAction SilentlyContinue
    }
}

# Load dev VPC configuration
$DeployConfig = Join-Path $ScriptDir 'deploy-config.ps1'
if (Test-Path $DeployConfig) { . $DeployConfig }

# Resolve Fargate VPC networking (cx-dev-vpc)
Write-Host ""
Write-Host "Step 1: Resolving Fargate VPC networking..."
$VpcId = if ($env:DEPLOY_VPC_ID) { $env:DEPLOY_VPC_ID } else { 'vpc-015eea101191eeeba' }
$VpcName = if ($env:DEPLOY_VPC_NAME) { $env:DEPLOY_VPC_NAME } else { 'cx-dev-vpc' }

$VpcInfo = aws ec2 describe-vpcs --vpc-ids $VpcId --region $env:REGION --output json | ConvertFrom-Json
if (-not $VpcInfo.Vpcs) { throw "VPC not found: $VpcId" }
$ActualName = ($VpcInfo.Vpcs[0].Tags | Where-Object { $_.Key -eq 'Name' }).Value
Write-Host "VPC: $VpcId (Name: $ActualName, expected: $VpcName)"

if ($env:DEPLOY_SUBNET_IDS) {
    $SubnetIds = $env:DEPLOY_SUBNET_IDS
} else {
    $PrivateSubnets = aws ec2 describe-subnets `
        --filters "Name=vpc-id,Values=$VpcId" `
        --region $env:REGION `
        --query 'Subnets[?MapPublicIpOnLaunch==`false`].SubnetId' `
        --output text
    if ($PrivateSubnets -and $PrivateSubnets -ne 'None') {
        $SubnetIds = ($PrivateSubnets -split '\s+' | Where-Object { $_ }) -join ','
    } else {
        Write-Warning "No private subnets found — using all VPC subnets"
        $SubnetIds = (aws ec2 describe-subnets `
            --filters "Name=vpc-id,Values=$VpcId" `
            --region $env:REGION `
            --query 'Subnets[*].SubnetId' `
            --output text) -replace '\s+', ','
    }
}

if ($env:DEPLOY_ASSIGN_PUBLIC_IP) {
    $AssignPublicIp = $env:DEPLOY_ASSIGN_PUBLIC_IP
} else {
    $PublicCount = aws ec2 describe-subnets `
        --subnet-ids ($SubnetIds -split ',') `
        --region $env:REGION `
        --query 'length(Subnets[?MapPublicIpOnLaunch==`true`])' `
        --output text
    $AssignPublicIp = if ([int]$PublicCount -eq 0) { 'DISABLED' } else { 'ENABLED' }
}

Write-Host "Subnets: $SubnetIds"
Write-Host "AssignPublicIp: $AssignPublicIp"

$TemplateBody = Get-Content "$RootDir\cloudformation\05-fargate.yaml" -Raw

# Check if stack already exists
$prevEAP = $ErrorActionPreference
$ErrorActionPreference = 'SilentlyContinue'
$null = aws cloudformation describe-stacks --stack-name $StackName --region $env:REGION 2>$null
$IsNewStack = ($LASTEXITCODE -ne 0)
$ErrorActionPreference = $prevEAP

# Initial CloudFormation deploy to create ECR repos (use placeholder image for new stacks)
Write-Host ""
Write-Host "Step 2: Creating ECR repos and ECS cluster skeleton..."
if ($IsNewStack) {
    Write-Host "New stack - using placeholder image for initial deploy..."
    $Placeholder = 'public.ecr.aws/nginx/nginx:stable-alpine'
    $InitParams = Build-CfnParams @{
        FoundationStackName        = $env:FOUNDATION_STACK_NAME
        TaskRunnerImageUri         = $Placeholder
        SalesforceUploaderImageUri = $Placeholder
        VpcId                      = $VpcId
        SubnetIds                  = $SubnetIds
        AssignPublicIp             = $AssignPublicIp
    }
    Deploy-CfnStack -StackName $StackName -TemplateBody $TemplateBody -ChangeSetType CREATE -ParamsJson $InitParams
} else {
    Write-Host "Stack already exists - skipping initial placeholder deploy."
}

$TaskRunnerRepo = aws cloudformation describe-stacks `
    --stack-name $StackName --region $env:REGION `
    --query "Stacks[0].Outputs[?OutputKey=='TaskRunnerEcrRepoUri'].OutputValue" `
    --output text

$SalesforceUploaderRepo = aws cloudformation describe-stacks `
    --stack-name $StackName --region $env:REGION `
    --query "Stacks[0].Outputs[?OutputKey=='SalesforceUploaderEcrRepoUri'].OutputValue" `
    --output text

Write-Host "Task Runner ECR:          $TaskRunnerRepo"
Write-Host "Salesforce Uploader ECR:  $SalesforceUploaderRepo"

# Authenticate Docker to ECR
Write-Host ""
Write-Host "Step 3: Authenticating Docker to ECR..."
aws ecr get-login-password --region $env:REGION |
    docker login --username AWS --password-stdin $EcrRegistry
if ($LASTEXITCODE -ne 0) { throw "ECR login failed." }

# Build and push task-runner
Write-Host ""
Write-Host "Step 4: Building task-runner image..."
docker build -t "custom-file-upload-task-runner:$Tag" "$RootDir\fargate\task-runner"
if ($LASTEXITCODE -ne 0) { throw "Docker build failed for task-runner." }

docker tag "custom-file-upload-task-runner:$Tag" "${TaskRunnerRepo}:$Tag"
Write-Host "Pushing task-runner to ECR..."
docker push "${TaskRunnerRepo}:$Tag"
if ($LASTEXITCODE -ne 0) { throw "Docker push failed for task-runner." }

# Build and push salesforce-uploader
Write-Host ""
Write-Host "Step 5: Building salesforce-uploader image..."
docker build -t "custom-file-upload-salesforce-uploader:$Tag" "$RootDir\fargate\salesforce-uploader"
if ($LASTEXITCODE -ne 0) { throw "Docker build failed for salesforce-uploader." }

docker tag "custom-file-upload-salesforce-uploader:$Tag" "${SalesforceUploaderRepo}:$Tag"
Write-Host "Pushing salesforce-uploader to ECR..."
docker push "${SalesforceUploaderRepo}:$Tag"
if ($LASTEXITCODE -ne 0) { throw "Docker push failed for salesforce-uploader." }

# Update CloudFormation with real image URIs
Write-Host ""
Write-Host "Step 6: Updating CloudFormation stack with production images..."
$UpdateParams = Build-CfnParams @{
    FoundationStackName        = $env:FOUNDATION_STACK_NAME
    TaskRunnerImageUri         = "${TaskRunnerRepo}:$Tag"
    SalesforceUploaderImageUri = "${SalesforceUploaderRepo}:$Tag"
    VpcId                      = $VpcId
    SubnetIds                  = $SubnetIds
    AssignPublicIp             = $AssignPublicIp
}
Deploy-CfnStack -StackName $StackName -TemplateBody $TemplateBody -ChangeSetType UPDATE -ParamsJson $UpdateParams

# Persist to config
Add-Content -Path $ConfigFile -Encoding UTF8 -Value ""
Add-Content -Path $ConfigFile -Encoding UTF8 -Value "# Fargate (added by 05-deploy-fargate.ps1)"
Add-Content -Path $ConfigFile -Encoding UTF8 -Value "`$env:FARGATE_STACK_NAME         = '$StackName'"
Add-Content -Path $ConfigFile -Encoding UTF8 -Value "`$env:DEPLOY_VPC_ID              = '$VpcId'"
Add-Content -Path $ConfigFile -Encoding UTF8 -Value "`$env:DEPLOY_VPC_NAME            = '$VpcName'"
Add-Content -Path $ConfigFile -Encoding UTF8 -Value "`$env:FARGATE_SUBNET_IDS         = '$SubnetIds'"
Add-Content -Path $ConfigFile -Encoding UTF8 -Value "`$env:FARGATE_ASSIGN_PUBLIC_IP   = '$AssignPublicIp'"
Add-Content -Path $ConfigFile -Encoding UTF8 -Value "`$env:TASK_RUNNER_REPO           = '$TaskRunnerRepo'"
Add-Content -Path $ConfigFile -Encoding UTF8 -Value "`$env:SALESFORCE_UPLOADER_REPO   = '$SalesforceUploaderRepo'"

Write-Host ""
Write-Host "==============================================" -ForegroundColor Cyan
Write-Host "Phase 5 Test Gates"
Write-Host "==============================================" -ForegroundColor Cyan

Write-Host ""
Write-Host "1. Checking ECS service status..."
aws ecs describe-services `
    --cluster custom-file-upload-cluster `
    --services custom-file-upload-task-runner custom-file-upload-salesforce-uploader `
    --region $env:REGION `
    --query 'services[*].{Name:serviceName,Status:status,Running:runningCount,Desired:desiredCount}' `
    --output table

Write-Host ""
Write-Host "2. End-to-end: upload a clean file through the frontend at:"
Write-Host "   $($env:CLOUDFRONT_URL)"
Write-Host ""
Write-Host "3. Stream CloudWatch logs:"
Write-Host "   aws logs tail /ecs/custom-file-upload-task-runner --follow --region $($env:REGION)"

Write-Host ""
Write-Host "==============================================" -ForegroundColor Green
Write-Host "Phase 5 COMPLETE"
Write-Host "ECS Cluster: custom-file-upload-cluster"
Write-Host "==============================================" -ForegroundColor Green
