#Requires -Version 7.0
<#
.SYNOPSIS
    Creates the complete S3 -> SNS -> SQS event-driven pipeline for the student assignment
    submission project.

.DESCRIPTION
    Creates, in this order:
      1. An S3 bucket that stores the uploaded assignment file.
      2. An SNS topic that the bucket publishes s3:ObjectCreated events to.
      3. Two SQS queues (instructor + staff) subscribed to that topic.
      4. A queue policy on each queue allowing the topic to write to it,
         and a topic policy allowing the S3 service to publish to it.
      5. An IAM policy (rendered from iam/pipeline-policy.json) attached to a consumer role.
      6. The bucket notification configuration that wires S3 -> SNS.

    Every call goes through the AWS CLI, so the same script works against the local
    Floci emulator (default: http://localhost:4566) and against real AWS
    (pass -EndpointUrl '' to drop --endpoint-url).

.EXAMPLE
    ./Deploy-Pipeline.ps1

.EXAMPLE
    ./Deploy-Pipeline.ps1 -Recreate        # delete the old resources first, then build again

.EXAMPLE
    ./Deploy-Pipeline.ps1 -EndpointUrl '' -Region eu-west-1 -ProjectName assignment-saad-2026
#>
[CmdletBinding()]
param(
    [string] $EndpointUrl = 'http://localhost:4566',
    [string] $Region      = 'us-east-1',
    [string] $ProjectName = 'assignment',
    [string] $StateFile,
    [switch] $Recreate
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'

$projectRoot = $PSScriptRoot
if (-not $StateFile) { $StateFile = Join-Path $projectRoot 'pipeline-state.json' }

# ---------------------------------------------------------------------------
# Resource names - all derived from -ProjectName, so nothing is hard-coded twice
# ---------------------------------------------------------------------------
$BucketName          = "$ProjectName-submissions-bucket"
$TopicName           = "$ProjectName-submission-uploaded"
$InstructorQueueName = "$ProjectName-instructor-queue"
$StaffQueueName      = "$ProjectName-staff-queue"
$PolicyName          = "$ProjectName-pipeline-policy"
$RoleName            = "$ProjectName-consumer-role"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
# The aws CLI is a native executable; PowerShell names are case-insensitive, so the
# helper functions below are called Invoke-Aws* and the executable is resolved once here.
try {
    $script:AwsExe = (Get-Command -Name 'aws' -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
}
catch {
    throw 'The AWS CLI is not on PATH. Install it (winget install Amazon.AWSCLI) and open a new terminal.'
}

$script:AwsCommon = @('--region', $Region)
if ($EndpointUrl) { $script:AwsCommon += @('--endpoint-url', $EndpointUrl) }

function Invoke-AwsCli {
    param(
        [Parameter(Mandatory)][string[]] $CliArgs,
        [switch] $AllowFailure
    )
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
function Write-Note { param([string] $Message) Write-Host "   [..] $Message" -ForegroundColor DarkGray }
function Write-Warn { param([string] $Message) Write-Host "   [!!] $Message" -ForegroundColor Yellow }

function Get-FileUri { param([string] $Path) 'file://' + ($Path -replace '\\', '/') }

# Writes an object as UTF-8 (no BOM) JSON in the temp folder and returns its file:// URI.
# Passing policies and notification configs as files keeps the AWS CLI out of quoting trouble.
function New-TempJsonUri {
    param([Parameter(Mandatory)] $Object)
    $path = Join-Path ([IO.Path]::GetTempPath()) ("assignpipe-" + [guid]::NewGuid().ToString('N') + '.json')
    ($Object | ConvertTo-Json -Depth 10) | Set-Content -Path $path -Encoding utf8
    return Get-FileUri $path
}

# ---------------------------------------------------------------------------
# Credentials for a local emulator: any non-empty values are accepted.
# Existing environment credentials (real AWS) are left alone.
# ---------------------------------------------------------------------------
if (-not $env:AWS_ACCESS_KEY_ID)     { $env:AWS_ACCESS_KEY_ID     = 'test' }
if (-not $env:AWS_SECRET_ACCESS_KEY) { $env:AWS_SECRET_ACCESS_KEY = 'test' }
$env:AWS_DEFAULT_REGION = $Region
$env:AWS_PAGER          = ''

Write-Host '============================================================' -ForegroundColor White
Write-Host ' Student assignment submission pipeline - deployment' -ForegroundColor White
Write-Host '============================================================' -ForegroundColor White
Write-Note "endpoint : $(if ($EndpointUrl) { $EndpointUrl } else { 'real AWS' })"
Write-Note "region   : $Region"
Write-Note "prefix   : $ProjectName"

# ---------------------------------------------------------------------------
# 0. Preflight
# ---------------------------------------------------------------------------
Write-Step '0. Preflight'
$cliVersion = (& $script:AwsExe --version 2>&1 | Out-String).Trim()
if ($LASTEXITCODE -ne 0) { throw 'The AWS CLI is not on PATH. Install it (winget install Amazon.AWSCLI) and open a new terminal.' }
Write-Ok $cliVersion

try {
    $identity = Invoke-AwsJson -CliArgs @('sts', 'get-caller-identity')
}
catch {
    throw @"
Could not reach the AWS endpoint '$EndpointUrl'.
Start the emulator first, then run this script again, for example:

    docker run --rm -p 4566:4566 floci/floci

Original error: $($_.Exception.Message)
"@
}
$AccountId = $identity.Account
Write-Ok "account  : $AccountId"

# ---------------------------------------------------------------------------
# 0b. -Recreate: remove whatever already exists under these names
# ---------------------------------------------------------------------------
if ($Recreate) {
    Write-Step '0b. -Recreate: removing existing resources'
    foreach ($q in @($InstructorQueueName, $StaffQueueName)) {
        $url = Invoke-AwsCli -CliArgs @('sqs', 'get-queue-url', '--queue-name', $q, '--query', 'QueueUrl', '--output', 'text') -AllowFailure
        if ($url) {
            Invoke-AwsCli -CliArgs @('sqs', 'delete-queue', '--queue-url', $url) -AllowFailure | Out-Null
            Write-Note "deleted queue $q"
        }
    }
    $topics = Invoke-AwsJson -CliArgs @('sns', 'list-topics') -AllowFailure
    foreach ($t in @($topics.Topics)) {
        if ($t.TopicArn -and $t.TopicArn -like "*:$TopicName") {
            Invoke-AwsCli -CliArgs @('sns', 'delete-topic', '--topic-arn', $t.TopicArn) -AllowFailure | Out-Null
            Write-Note "deleted topic $TopicName"
        }
    }
    $objects = Invoke-AwsCli -CliArgs @('s3api', 'list-objects-v2', '--bucket', $BucketName, '--query', 'Contents[].Key', '--output', 'text') -AllowFailure
    if ($objects) {
        foreach ($key in ($objects -split '\s+')) {
            if ($key) { Invoke-AwsCli -CliArgs @('s3api', 'delete-object', '--bucket', $BucketName, '--key', $key) -AllowFailure | Out-Null }
        }
    }
    Invoke-AwsCli -CliArgs @('s3api', 'delete-bucket', '--bucket', $BucketName) -AllowFailure | Out-Null
    Invoke-AwsCli -CliArgs @('iam', 'detach-role-policy', '--role-name', $RoleName, '--policy-arn', "arn:aws:iam::${AccountId}:policy/$PolicyName") -AllowFailure | Out-Null
    Invoke-AwsCli -CliArgs @('iam', 'delete-role', '--role-name', $RoleName) -AllowFailure | Out-Null
    Invoke-AwsCli -CliArgs @('iam', 'delete-policy', '--policy-arn', "arn:aws:iam::${AccountId}:policy/$PolicyName") -AllowFailure | Out-Null
    Write-Ok 'old resources removed'
}

# ---------------------------------------------------------------------------
# 1. S3 bucket - where the assignment lands
# ---------------------------------------------------------------------------
Write-Step '1. S3 bucket'
if ($Region -eq 'us-east-1') {
    Invoke-AwsCli -CliArgs @('s3api', 'create-bucket', '--bucket', $BucketName) | Out-Null
}
else {
    Invoke-AwsCli -CliArgs @('s3api', 'create-bucket', '--bucket', $BucketName,
                   '--create-bucket-configuration', "LocationConstraint=$Region") | Out-Null
}
$BucketArn = "arn:aws:s3:::$BucketName"
Write-Ok "bucket   : $BucketName"

# ---------------------------------------------------------------------------
# 2. SNS topic - the fan-out point
# ---------------------------------------------------------------------------
Write-Step '2. SNS topic'
$TopicArn = Invoke-AwsCli -CliArgs @('sns', 'create-topic', '--name', $TopicName, '--query', 'TopicArn', '--output', 'text')
Write-Ok "topic    : $TopicArn"

# Topic policy: without this, the S3 service is not allowed to publish to the topic.
# Emulators may not enforce it, but real AWS does - so it is always set.
$topicPolicy = @{
    Version   = '2012-10-17'
    Statement = @(
        @{
            Sid       = 'AllowS3BucketToPublish'
            Effect    = 'Allow'
            Principal = @{ Service = 's3.amazonaws.com' }
            Action    = 'sns:Publish'
            Resource  = $TopicArn
            Condition = @{ ArnLike = @{ 'aws:SourceArn' = $BucketArn } }
        }
    )
}
$topicPolicyUri = New-TempJsonUri -Object $topicPolicy
$topicPolicyResult = Invoke-AwsCli -CliArgs @('sns', 'set-topic-attributes', '--topic-arn', $TopicArn,
                                    '--attribute-name', 'Policy', '--attribute-value', $topicPolicyUri) -AllowFailure
if ($null -eq $topicPolicyResult) {
    Write-Warn 'topic policy not accepted by this endpoint (emulator limitation) - fine locally, required on real AWS'
} else {
    Write-Ok 'topic policy: s3.amazonaws.com may publish to this topic'
}

# ---------------------------------------------------------------------------
# 3. The two SQS queues
# ---------------------------------------------------------------------------
Write-Step '3. SQS queues'
$queueAttributesUri = New-TempJsonUri -Object @{ VisibilityTimeout = '30'; MessageRetentionPeriod = '86400' }

$InstructorQueueUrl = Invoke-AwsCli -CliArgs @('sqs', 'create-queue', '--queue-name', $InstructorQueueName,
                                     '--attributes', $queueAttributesUri, '--query', 'QueueUrl', '--output', 'text')
$StaffQueueUrl      = Invoke-AwsCli -CliArgs @('sqs', 'create-queue', '--queue-name', $StaffQueueName,
                                     '--attributes', $queueAttributesUri, '--query', 'QueueUrl', '--output', 'text')
$InstructorQueueArn = (Invoke-AwsJson -CliArgs @('sqs', 'get-queue-attributes', '--queue-url', $InstructorQueueUrl,
                                       '--attribute-names', 'QueueArn')).Attributes.QueueArn
$StaffQueueArn      = (Invoke-AwsJson -CliArgs @('sqs', 'get-queue-attributes', '--queue-url', $StaffQueueUrl,
                                       '--attribute-names', 'QueueArn')).Attributes.QueueArn
Write-Ok "instructor: $InstructorQueueUrl"
Write-Ok "staff     : $StaffQueueUrl"

# Queue policy: only this topic may send to the queue. Real AWS refuses the
# subscription delivery without it; it also stops any other topic writing here.
foreach ($pair in @(
        @{ Url = $InstructorQueueUrl; Arn = $InstructorQueueArn },
        @{ Url = $StaffQueueUrl;      Arn = $StaffQueueArn })) {
    $queuePolicy = @{
        Version   = '2012-10-17'
        Statement = @(
            @{
                Sid       = 'AllowAssignmentTopicToSendMessages'
                Effect    = 'Allow'
                Principal = @{ Service = 'sns.amazonaws.com' }
                Action    = 'sqs:SendMessage'
                Resource  = $pair.Arn
                Condition = @{ ArnEquals = @{ 'aws:SourceArn' = $TopicArn } }
            }
        )
    }
    $queuePolicyUri = New-TempJsonUri -Object @{
        Policy = ($queuePolicy | ConvertTo-Json -Depth 10 -Compress)
    }
    $queuePolicyResult = Invoke-AwsCli -CliArgs @('sqs', 'set-queue-attributes', '--queue-url', $pair.Url,
                                        '--attributes', $queuePolicyUri) -AllowFailure
    if ($null -eq $queuePolicyResult) {
        Write-Warn "queue policy not accepted for $($pair.Url)"
    } else {
        Write-Ok ("queue policy set on {0}" -f ($pair.Url -split '/')[-1])
    }
}

# ---------------------------------------------------------------------------
# 4. Subscribe both queues to the topic  (this is the fan-out)
# ---------------------------------------------------------------------------
Write-Step '4. SNS -> SQS subscriptions'
$subscriptions = @{}
foreach ($pair in @(
        @{ Name = 'instructor'; Url = $InstructorQueueUrl; Arn = $InstructorQueueArn },
        @{ Name = 'staff';      Url = $StaffQueueUrl;      Arn = $StaffQueueArn })) {
    $subArn = Invoke-AwsCli -CliArgs @('sns', 'subscribe', '--topic-arn', $TopicArn, '--protocol', 'sqs',
                             '--notification-endpoint', $pair.Arn, '--return-subscription-arn',
                             '--query', 'SubscriptionArn', '--output', 'text') -AllowFailure
    if (-not $subArn -or $subArn -eq 'None') {
        # Older CLI versions: look the subscription up instead
        $subs = Invoke-AwsJson -CliArgs @('sns', 'list-subscriptions-by-topic', '--topic-arn', $TopicArn)
        $subArn = ($subs.Subscriptions | Where-Object { $_.Endpoint -eq $pair.Arn }).SubscriptionArn
    }
    $subscriptions[$pair.Name] = $subArn
    Write-Ok "$($pair.Name.PadRight(9)): $subArn"
}

# ---------------------------------------------------------------------------
# 5. IAM: policy + role that the consumer runs as
# ---------------------------------------------------------------------------
Write-Step '5. IAM policy and consumer role'
$policyTemplate = Get-Content -Path (Join-Path $projectRoot 'iam/pipeline-policy.json') -Raw
$policyDocument = $policyTemplate.Replace('{{BUCKET}}', $BucketName).Replace('{{TOPIC_ARN}}', $TopicArn).Replace('{{INSTRUCTOR_QUEUE_ARN}}', $InstructorQueueArn).Replace('{{STAFF_QUEUE_ARN}}', $StaffQueueArn)
$policyPath = Join-Path ([IO.Path]::GetTempPath()) ("assignpipe-policy-" + [guid]::NewGuid().ToString('N') + '.json')
$policyDocument | Set-Content -Path $policyPath -Encoding utf8

$PolicyArn = Invoke-AwsCli -CliArgs @('iam', 'create-policy', '--policy-name', $PolicyName,
                            '--description', 'S3 + SNS + SQS permissions for the assignment submission pipeline',
                            '--policy-document', (Get-FileUri $policyPath),
                            '--query', 'Policy.Arn', '--output', 'text')
Write-Ok "policy   : $PolicyArn"

$trustTemplate = Get-Content -Path (Join-Path $projectRoot 'iam/consumer-role-trust.json') -Raw
$trustPath = Join-Path ([IO.Path]::GetTempPath()) ("assignpipe-trust-" + [guid]::NewGuid().ToString('N') + '.json')
($trustTemplate.Replace('{{ACCOUNT_ID}}', $AccountId)) | Set-Content -Path $trustPath -Encoding utf8

$RoleArn = Invoke-AwsCli -CliArgs @('iam', 'create-role', '--role-name', $RoleName,
                          '--description', 'Consumer role for the assignment submission pipeline',
                          '--assume-role-policy-document', (Get-FileUri $trustPath),
                          '--query', 'Role.Arn', '--output', 'text')
Invoke-AwsCli -CliArgs @('iam', 'attach-role-policy', '--role-name', $RoleName, '--policy-arn', $PolicyArn) | Out-Null
Write-Ok "role     : $RoleArn"
Write-Ok "attached : $PolicyName"

# ---------------------------------------------------------------------------
# 6. Bucket notification: S3 -> SNS on every new object under submissions/
# ---------------------------------------------------------------------------
Write-Step '6. S3 bucket notification configuration'
$notificationConfig = @{
    TopicConfigurations = @(
        @{
            Id       = 'AssignmentUploaded'
            TopicArn = $TopicArn
            Events   = @('s3:ObjectCreated:*')
            Filter   = @{
                Key = @{
                    FilterRules = @(@{ Name = 'prefix'; Value = 'submissions/' })
                }
            }
        }
    )
}
$notificationUri = New-TempJsonUri -Object $notificationConfig
Invoke-AwsCli -CliArgs @('s3api', 'put-bucket-notification-configuration', '--bucket', $BucketName,
               '--notification-configuration', $notificationUri) | Out-Null
Write-Ok 'every object created under submissions/ is published to the topic'

# Read it back so the deployment proves what it configured.
$stored = Invoke-AwsJson -CliArgs @('s3api', 'get-bucket-notification-configuration', '--bucket', $BucketName)
if ($stored.TopicConfigurations) {
    Write-Ok ("stored   : {0} -> {1} ({2})" -f $stored.TopicConfigurations[0].Id,
              $stored.TopicConfigurations[0].TopicArn, ($stored.TopicConfigurations[0].Events -join ','))
} else {
    Write-Warn 'could not read the notification configuration back'
}

# ---------------------------------------------------------------------------
# 7. Save the state the demo and teardown scripts need
# ---------------------------------------------------------------------------
$state = [ordered]@{
    projectName            = $ProjectName
    region                 = $Region
    endpointUrl            = $EndpointUrl
    accountId              = $AccountId
    bucket                 = $BucketName
    bucketArn              = $BucketArn
    topicName              = $TopicName
    topicArn               = $TopicArn
    instructorQueueName    = $InstructorQueueName
    instructorQueueUrl     = $InstructorQueueUrl
    instructorQueueArn     = $InstructorQueueArn
    staffQueueName         = $StaffQueueName
    staffQueueUrl          = $StaffQueueUrl
    staffQueueArn          = $StaffQueueArn
    instructorSubscription = $subscriptions['instructor']
    staffSubscription      = $subscriptions['staff']
    iamPolicyArn           = $PolicyArn
    iamRoleArn             = $RoleArn
    createdAt              = (Get-Date).ToString('o')
}
$state | ConvertTo-Json -Depth 5 | Set-Content -Path $StateFile -Encoding utf8
Write-Step 'Done'
Write-Ok "state written to $StateFile"
Write-Host ''
Write-Host 'Next: ./Invoke-Demo.ps1' -ForegroundColor White
Write-Host ''
