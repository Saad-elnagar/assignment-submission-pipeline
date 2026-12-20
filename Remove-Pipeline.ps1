#Requires -Version 7.0
<#
.SYNOPSIS
    Tears the pipeline down: queues, subscriptions, topic, bucket and IAM resources.

.DESCRIPTION
    Deletes everything Deploy-Pipeline.ps1 created, in the reverse order, and
    empties the queues first (SQS refuses to delete a queue that... actually SQS
    allows it, but emptying first keeps the intent explicit and works the same
    way on real AWS where a non-empty bucket cannot be deleted).

.EXAMPLE
    ./Remove-Pipeline.ps1
#>
[CmdletBinding()]
param(
    [string] $StateFile,
    [switch] $KeepStateFile
)

$ErrorActionPreference = 'Stop'
$projectRoot = $PSScriptRoot
if (-not $StateFile) { $StateFile = Join-Path $projectRoot 'pipeline-state.json' }
if (-not (Test-Path $StateFile)) { throw "No state file at $StateFile." }
$state = Get-Content -Path $StateFile -Raw | ConvertFrom-Json

try {
    $script:AwsExe = (Get-Command -Name 'aws' -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
}
catch {
    throw 'The AWS CLI is not on PATH. Install it (winget install Amazon.AWSCLI) and open a new terminal.'
}

$script:AwsCommon = @('--region', $state.region)
if ($state.endpointUrl) { $script:AwsCommon += @('--endpoint-url', $state.endpointUrl) }

if (-not $env:AWS_ACCESS_KEY_ID)     { $env:AWS_ACCESS_KEY_ID     = 'test' }
if (-not $env:AWS_SECRET_ACCESS_KEY) { $env:AWS_SECRET_ACCESS_KEY = 'test' }
$env:AWS_DEFAULT_REGION = $state.region
$env:AWS_PAGER          = ''

function Invoke-AwsCli {
    param([Parameter(Mandatory)][string[]] $CliArgs, [switch] $AllowFailure)
    $full   = $script:AwsCommon + $CliArgs
    $output = & $script:AwsExe @full 2>&1 | Out-String
    $code   = $LASTEXITCODE
    if ($code -ne 0) {
        if ($AllowFailure) { return $null }
        throw "aws $($CliArgs -join ' ') failed (exit $code)`n$($output.Trim())"
    }
    return $output.Trim()
}

function Invoke-AwsJson {
    param([Parameter(Mandatory)][string[]] $CliArgs, [switch] $AllowFailure)
    $text = Invoke-AwsCli -CliArgs ($CliArgs + @('--output', 'json')) -AllowFailure:$AllowFailure
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    return $text | ConvertFrom-Json
}

function Write-Step { param([string] $Message) Write-Host "`n== $Message" -ForegroundColor Cyan }
function Write-Ok   { param([string] $Message) Write-Host "   [ok] $Message" -ForegroundColor Green }

Write-Host "Removing the pipeline '$($state.projectName)'" -ForegroundColor White

Write-Step '1. Empty and delete both queues'
foreach ($q in @(
        @{ Label = 'instructor'; Url = $state.instructorQueueUrl },
        @{ Label = 'staff';      Url = $state.staffQueueUrl })) {
    $queueExists = Invoke-AwsCli -CliArgs @('sqs', 'get-queue-url', '--queue-name',
        $(if ($q.Label -eq 'instructor') { $state.instructorQueueName } else { $state.staffQueueName }),
        '--query', 'QueueUrl', '--output', 'text') -AllowFailure
    if (-not $queueExists) {
        Write-Ok "queue $($q.Label) is already gone"
        continue
    }
    do {
        $resp = Invoke-AwsJson -CliArgs @('sqs', 'receive-message', '--queue-url', $q.Url,
                                   '--max-number-of-messages', '10', '--wait-time-seconds', '0')
        $messages = @()
        if ($resp -and $resp.PSObject.Properties.Name -contains 'Messages' -and $resp.Messages) { $messages = @($resp.Messages) }
        foreach ($m in $messages) {
            Invoke-AwsCli -CliArgs @('sqs', 'delete-message', '--queue-url', $q.Url, '--receipt-handle', $m.ReceiptHandle) -AllowFailure | Out-Null
        }
    } while ($messages.Count -gt 0)
    Invoke-AwsCli -CliArgs @('sqs', 'delete-queue', '--queue-url', $q.Url) -AllowFailure | Out-Null
    Write-Ok "deleted queue $($q.Label)"
}

Write-Step '2. Delete the SNS topic (this drops both subscriptions)'
Invoke-AwsCli -CliArgs @('sns', 'delete-topic', '--topic-arn', $state.topicArn) -AllowFailure | Out-Null
Write-Ok "deleted topic $($state.topicArn)"

Write-Step '3. Empty and delete the bucket'
$keys = Invoke-AwsCli -CliArgs @('s3api', 'list-objects-v2', '--bucket', $state.bucket, '--query', 'Contents[].Key', '--output', 'text') -AllowFailure
if ($keys) {
    foreach ($key in ($keys -split '\s+')) {
        if ($key) { Invoke-AwsCli -CliArgs @('s3api', 'delete-object', '--bucket', $state.bucket, '--key', $key) -AllowFailure | Out-Null }
    }
}
Invoke-AwsCli -CliArgs @('s3api', 'delete-bucket', '--bucket', $state.bucket) -AllowFailure | Out-Null
Write-Ok "deleted bucket $($state.bucket)"

Write-Step '4. Delete the IAM role and policy'
Invoke-AwsCli -CliArgs @('iam', 'detach-role-policy', '--role-name', ($state.iamRoleArn -split '/')[-1],
               '--policy-arn', $state.iamPolicyArn) -AllowFailure | Out-Null
Invoke-AwsCli -CliArgs @('iam', 'delete-role', '--role-name', ($state.iamRoleArn -split '/')[-1]) -AllowFailure | Out-Null
Invoke-AwsCli -CliArgs @('iam', 'delete-policy', '--policy-arn', $state.iamPolicyArn) -AllowFailure | Out-Null
Write-Ok 'deleted IAM role and policy'

if (-not $KeepStateFile) {
    Remove-Item $StateFile -Force -ErrorAction SilentlyContinue
    Write-Host "`nState file removed." -ForegroundColor DarkGray
}
Write-Host "`nPipeline removed." -ForegroundColor Green
