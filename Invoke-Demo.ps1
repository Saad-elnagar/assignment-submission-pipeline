#Requires -Version 7.0
<#
.SYNOPSIS
    End-to-end demo of the student assignment submission pipeline (S3 -> SNS -> SQS).

.DESCRIPTION
    Proves, in one run:
      1. An assignment file uploaded to S3 produces an s3:ObjectCreated event.
      2. SNS fans that one notification out to both SQS queues.
      3. Each queue holds its own independent copy of the notification
         (same SNS MessageId, different SQS MessageId).
      4. A consumer deletes each copy with its own ReceiptHandle.
      5. After the delete the queue is empty - the message is gone.

    Exits with code 0 when every check passes, 1 otherwise.

.EXAMPLE
    ./Invoke-Demo.ps1

.EXAMPLE
    ./Invoke-Demo.ps1 -FilePath C:\Users\saad\Desktop\CS301-Assignment3.pdf -TranscriptPath ./demo-output/transcript.txt
#>
[CmdletBinding()]
param(
    [string] $EndpointUrl    = '',
    [string] $Region         = '',
    [string] $StateFile,
    [string] $FilePath,
    [string] $ObjectKey,
    [int]    $WaitSeconds    = 10,
    [int]    $Attempts       = 6,
    [string] $TranscriptPath
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'

$projectRoot = $PSScriptRoot
if (-not $StateFile) { $StateFile = Join-Path $projectRoot 'pipeline-state.json' }
if (-not (Test-Path $StateFile)) {
    throw "No state file at $StateFile. Run ./Deploy-Pipeline.ps1 first."
}
$state = Get-Content -Path $StateFile -Raw | ConvertFrom-Json

# Command-line values win; otherwise use whatever the deployment recorded.
if (-not $EndpointUrl) { $EndpointUrl = $state.endpointUrl }
if (-not $Region)      { $Region      = $state.region }
if (-not $FilePath)    { $FilePath    = Join-Path $projectRoot 'sample/assignment-sample.txt' }
if (-not $ObjectKey)   { $ObjectKey   = "submissions/$(Get-Date -Format 'yyyyMMdd-HHmmss')-assignment.txt" }

if (-not (Test-Path $FilePath)) { throw "assignment file not found: $FilePath" }

if ($TranscriptPath) {
    $transcriptDir = Split-Path -Parent $TranscriptPath
    if ($transcriptDir -and -not (Test-Path $transcriptDir)) { New-Item -ItemType Directory -Path $transcriptDir -Force | Out-Null }
    Start-Transcript -Path $TranscriptPath -Force | Out-Null
}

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

if (-not $env:AWS_ACCESS_KEY_ID)     { $env:AWS_ACCESS_KEY_ID     = 'test' }
if (-not $env:AWS_SECRET_ACCESS_KEY) { $env:AWS_SECRET_ACCESS_KEY = 'test' }
$env:AWS_DEFAULT_REGION = $Region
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

$script:Checks = [System.Collections.Generic.List[object]]::new()

function Write-Step {
    param([string] $Message)
    Write-Host ''
    Write-Host ('-' * 78) -ForegroundColor DarkGray
    Write-Host $Message -ForegroundColor Cyan
    Write-Host ('-' * 78) -ForegroundColor DarkGray
}
function Write-Detail { param([string] $Message) Write-Host "   $Message" }
function Write-Pass   { param([string] $Message) Write-Host "   PASS  $Message" -ForegroundColor Green }
function Write-Fail   { param([string] $Message) Write-Host "   FAIL  $Message" -ForegroundColor Red }
function Write-Info   { param([string] $Message) Write-Host "   [..]  $Message" -ForegroundColor DarkGray }

function Assert-That {
    param([string] $Condition, [bool] $Result, [string] $Detail)
    if ($Result) { Write-Pass $Condition } else { Write-Fail $Condition; if ($Detail) { Write-Info $Detail } }
    $script:Checks.Add([pscustomobject]@{ Condition = $Condition; Passed = $Result })
    return $Result
}

# An SQS body from an SNS subscription is the SNS envelope; its .Message is the S3 event JSON.
function ConvertFrom-SnsEnvelope {
    param([string] $Body)
    $outer = $Body | ConvertFrom-Json
    $info  = [pscustomobject]@{
        SnsMessageId    = $null
        TopicArn        = $null
        EventType       = $null
        IsObjectCreated = $false
        Bucket          = $null
        Key             = $null
        Size            = $null
        RawMessage      = $Body
    }
    if ($outer.PSObject.Properties.Name -contains 'Type' -and $outer.Type -eq 'Notification') {
        $info.SnsMessageId = $outer.MessageId
        $info.TopicArn     = $outer.TopicArn
        $inner = $outer.Message | ConvertFrom-Json
    }
    else {
        $inner = $outer   # raw message delivery was turned on for this subscription
    }
    if ($inner.PSObject.Properties.Name -contains 'Records' -and @($inner.Records).Count -gt 0) {
        $record = @($inner.Records)[0]
        $info.EventType = $record.eventName
        if ($record.s3) {
            $info.Bucket = $record.s3.bucket.name
            $info.Key    = [System.Uri]::UnescapeDataString($record.s3.object.key)   # S3 URL-encodes the key
            $info.Size   = $record.s3.object.size
        }
        if ($record.eventSource -eq 'aws:s3' -and "$($record.eventName)" -like 'ObjectCreated:*') {
            $info.IsObjectCreated = $true
        }
    }
    elseif ($inner.PSObject.Properties.Name -contains 'Event') {
        $info.EventType = $inner.Event   # e.g. s3:TestEvent, sent once when notifications are configured
    }
    return $info
}

function Receive-Messages {
    param([string] $QueueUrl, [int] $Wait = 2)
    $resp = Invoke-AwsJson -CliArgs @('sqs', 'receive-message', '--queue-url', $QueueUrl,
                               '--max-number-of-messages', '10',
                               '--wait-time-seconds', "$Wait",
                               '--attribute-names', 'All',
                               '--message-attribute-names', 'All')
    if ($resp -and $resp.PSObject.Properties.Name -contains 'Messages' -and $resp.Messages) {
        return @($resp.Messages)
    }
    return @()
}

function Remove-Message {
    param([string] $QueueUrl, [string] $ReceiptHandle)
    Invoke-AwsCli -CliArgs @('sqs', 'delete-message', '--queue-url', $QueueUrl, '--receipt-handle', $ReceiptHandle) | Out-Null
}

function Get-QueueDepth {
    param([string] $QueueUrl)
    # one --attribute-names value per list item: comma-joined lists are rejected by some emulators
    $attrs = (Invoke-AwsJson -CliArgs @('sqs', 'get-queue-attributes', '--queue-url', $QueueUrl,
                                 '--attribute-names', 'ApproximateNumberOfMessages',
                                 '--attribute-names', 'ApproximateNumberOfMessagesNotVisible')).Attributes
    return [pscustomobject]@{
        Visible    = [int]$attrs.ApproximateNumberOfMessages
        InFlight   = [int]$attrs.ApproximateNumberOfMessagesNotVisible
    }
}

# Waits for the first real ObjectCreated notification on a queue, deleting any
# s3:TestEvent it meets on the way (S3 sends one when notifications are set up).
function Wait-ForSubmissionNotification {
    param([string] $QueueUrl, [string] $Label, [int] $Wait = 10, [int] $Tries = 6)
    for ($i = 1; $i -le $Tries; $i++) {
        $messages = Receive-Messages -QueueUrl $QueueUrl -Wait $Wait
        foreach ($m in $messages) {
            $env = ConvertFrom-SnsEnvelope -Body $m.Body
            if ($env.IsObjectCreated) {
                return [pscustomobject]@{ Message = $m; Envelope = $env }
            }
            Write-Info "$Label : skipped a non-object message ($($env.EventType)), deleted it"
            Remove-Message -QueueUrl $QueueUrl -ReceiptHandle $m.ReceiptHandle
        }
        if (-not $messages) { Write-Info "$Label : nothing yet, waiting (attempt $i of $Tries)" }
    }
    return $null
}

# ---------------------------------------------------------------------------
Write-Host ''
Write-Host '============================================================' -ForegroundColor White
Write-Host ' END-TO-END DEMO: student submission, S3 -> SNS -> SQS fan-out' -ForegroundColor White
Write-Host '============================================================' -ForegroundColor White
Write-Info "endpoint   : $(if ($EndpointUrl) { $EndpointUrl } else { 'real AWS' })"
Write-Info "region     : $Region"
Write-Info "bucket     : $($state.bucket)"
Write-Info "topic      : $($state.topicArn)"
Write-Info "instructor q: $($state.instructorQueueUrl)"
Write-Info "staff q     : $($state.staffQueueUrl)"
Write-Info "file        : $FilePath"
Write-Info "object key : $ObjectKey"

# ---------------------------------------------------------------------------
Write-Step 'STEP 1 - Baseline: drain anything left over, then prove both queues are empty'
# ---------------------------------------------------------------------------
foreach ($q in @(
        @{ Label = 'instructor'; Url = $state.instructorQueueUrl },
        @{ Label = 'staff';      Url = $state.staffQueueUrl })) {
    $drained = 0
    do {
        $leftovers = Receive-Messages -QueueUrl $q.Url -Wait 0
        foreach ($m in $leftovers) { Remove-Message -QueueUrl $q.Url -ReceiptHandle $m.ReceiptHandle; $drained++ }
    } while ($leftovers.Count -gt 0)
    if ($drained -gt 0) { Write-Info "$($q.Label): drained $drained leftover message(s)" }
}

Start-Sleep -Seconds 1
$instructorBefore = Get-QueueDepth -QueueUrl $state.instructorQueueUrl
$staffBefore      = Get-QueueDepth -QueueUrl $state.staffQueueUrl
Write-Detail "instructor queue: visible=$($instructorBefore.Visible) in-flight=$($instructorBefore.InFlight)"
Write-Detail "staff queue     : visible=$($staffBefore.Visible) in-flight=$($staffBefore.InFlight)"
$baselineOk = Assert-That -Condition 'both queues start empty' `
    -Result (($instructorBefore.Visible -eq 0) -and ($instructorBefore.InFlight -eq 0) -and
             ($staffBefore.Visible -eq 0) -and ($staffBefore.InFlight -eq 0)) `
    -Detail 'a leftover message would make the fan-out proof meaningless'

# ---------------------------------------------------------------------------
Write-Step 'STEP 2 - Upload the assignment file to S3'
# ---------------------------------------------------------------------------
$assignmentSize = (Get-Item $FilePath).Length
Write-Detail "uploading $assignmentSize bytes to s3://$($state.bucket)/$ObjectKey"
Invoke-AwsCli -CliArgs @('s3api', 'put-object', '--bucket', $state.bucket, '--key', $ObjectKey,
               '--body', $FilePath, '--content-type', 'text/plain') | Out-Null
$head = Invoke-AwsJson -CliArgs @('s3api', 'head-object', '--bucket', $state.bucket, '--key', $ObjectKey)
Write-Detail "stored  : $($state.bucket)/$ObjectKey  ($($head.ContentLength) bytes, eTag $($head.ETag))"
Assert-That -Condition 'the assignment file exists in the bucket' -Result ([bool]$head) | Out-Null

# ---------------------------------------------------------------------------
Write-Step 'STEP 3 - Receive the notification from the instructor queue'
# ---------------------------------------------------------------------------
$instructorResult = Wait-ForSubmissionNotification -QueueUrl $state.instructorQueueUrl -Label 'instructor' -Wait $WaitSeconds -Tries $Attempts
if (-not $instructorResult) {
    Write-Fail 'no s3:ObjectCreated notification reached the instructor queue'
    Write-Info 'Check the bucket notification configuration and the instructor subscription, then run the demo again.'
    if ($TranscriptPath) { Stop-Transcript | Out-Null }
    exit 1
}
$instructorEnv = $instructorResult.Envelope
Write-Detail "SQS MessageId   : $($instructorResult.Message.MessageId)"
Write-Detail "ReceiptHandle   : $($instructorResult.Message.ReceiptHandle)"
Write-Detail "SNS MessageId   : $($instructorEnv.SnsMessageId)"
Write-Detail "SNS topic       : $($instructorEnv.TopicArn)"
Write-Detail "event           : $($instructorEnv.EventType)"
Write-Detail "bucket / key    : $($instructorEnv.Bucket) / $($instructorEnv.Key)"
Write-Detail "object size     : $($instructorEnv.Size) bytes"
Write-Detail "receive count   : $($instructorResult.Message.Attributes.ApproximateReceiveCount)"

# ---------------------------------------------------------------------------
Write-Step 'STEP 4 - Receive the notification from the staff queue'
# ---------------------------------------------------------------------------
$staffResult = Wait-ForSubmissionNotification -QueueUrl $state.staffQueueUrl -Label 'staff' -Wait $WaitSeconds -Tries $Attempts
if (-not $staffResult) {
    Write-Fail 'no s3:ObjectCreated notification reached the staff queue'
    Write-Info 'Check the staff subscription, then run the demo again.'
    if ($TranscriptPath) { Stop-Transcript | Out-Null }
    exit 1
}
$staffEnv = $staffResult.Envelope
Write-Detail "SQS MessageId   : $($staffResult.Message.MessageId)"
Write-Detail "ReceiptHandle   : $($staffResult.Message.ReceiptHandle)"
Write-Detail "SNS MessageId   : $($staffEnv.SnsMessageId)"
Write-Detail "SNS topic       : $($staffEnv.TopicArn)"
Write-Detail "event           : $($staffEnv.EventType)"
Write-Detail "bucket / key    : $($staffEnv.Bucket) / $($staffEnv.Key)"
Write-Detail "object size     : $($staffEnv.Size) bytes"

# ---------------------------------------------------------------------------
Write-Step 'STEP 5 - Prove the fan-out: one notification, two independent copies'
# ---------------------------------------------------------------------------
Write-Detail 'The SNS MessageId is the notification SNS published. Both queues carry the same one.'
Write-Detail 'The SQS MessageId is each queue''s own message. Different values mean two separate copies.'
Assert-That -Condition 'instructor and staff got the same SNS notification' `
    -Result ($instructorEnv.SnsMessageId -eq $staffEnv.SnsMessageId) `
    -Detail "instructor=$($instructorEnv.SnsMessageId) staff=$($staffEnv.SnsMessageId)" | Out-Null
Assert-That -Condition 'each queue holds its own message copy (different SQS MessageId)' `
    -Result ($instructorResult.Message.MessageId -ne $staffResult.Message.MessageId) `
    -Detail "instructor=$($instructorResult.Message.MessageId) staff=$($staffResult.Message.MessageId)" | Out-Null
Assert-That -Condition 'both copies describe the same S3 object' `
    -Result (($instructorEnv.Bucket -eq $state.bucket) -and ($instructorEnv.Key -eq $ObjectKey) -and
             ($staffEnv.Bucket -eq $state.bucket) -and ($staffEnv.Key -eq $ObjectKey)) `
    -Detail "instructor=$($instructorEnv.Key) staff=$($staffEnv.Key) expected=$ObjectKey" | Out-Null
Assert-That -Condition 'each copy carries its own ReceiptHandle' `
    -Result ($instructorResult.Message.ReceiptHandle -ne $staffResult.Message.ReceiptHandle) | Out-Null

# ---------------------------------------------------------------------------
Write-Step 'STEP 6 - Delete each message with its ReceiptHandle'
# ---------------------------------------------------------------------------
Write-Detail 'ReceiptHandle is what DeleteMessage takes. It is not the MessageId.'
Write-Detail "deleting instructor copy  with ReceiptHandle $($instructorResult.Message.ReceiptHandle)"
Remove-Message -QueueUrl $state.instructorQueueUrl -ReceiptHandle $instructorResult.Message.ReceiptHandle
Write-Pass 'instructor copy deleted'
Write-Detail "deleting staff copy       with ReceiptHandle $($staffResult.Message.ReceiptHandle)"
Remove-Message -QueueUrl $state.staffQueueUrl -ReceiptHandle $staffResult.Message.ReceiptHandle
Write-Pass 'staff copy deleted'

# ---------------------------------------------------------------------------
Write-Step 'STEP 7 - Verify the messages are gone'
# ---------------------------------------------------------------------------
Start-Sleep -Seconds 2
$instructorAfter = Get-QueueDepth -QueueUrl $state.instructorQueueUrl
$staffAfter      = Get-QueueDepth -QueueUrl $state.staffQueueUrl
Write-Detail "instructor queue: visible=$($instructorAfter.Visible) in-flight=$($instructorAfter.InFlight)"
Write-Detail "staff queue     : visible=$($staffAfter.Visible) in-flight=$($staffAfter.InFlight)"

$instructorEmpty = (Receive-Messages -QueueUrl $state.instructorQueueUrl -Wait 3).Count -eq 0
$staffEmpty      = (Receive-Messages -QueueUrl $state.staffQueueUrl -Wait 3).Count -eq 0
Assert-That -Condition 'instructor queue is empty after the delete' -Result $instructorEmpty | Out-Null
Assert-That -Condition 'staff queue is empty after the delete'      -Result $staffEmpty | Out-Null

# ---------------------------------------------------------------------------
Write-Step 'RESULT'
# ---------------------------------------------------------------------------
$failed = @($script:Checks | Where-Object { -not $_.Passed })
$passedCount = @($script:Checks | Where-Object { $_.Passed }).Count
Write-Detail "$passedCount of $($script:Checks.Count) checks passed"
foreach ($f in $failed) { Write-Fail $f.Condition }

Write-Host ''
if ($failed.Count -eq 0 -and $baselineOk) {
    Write-Host 'DEMO PASSED - the submission pipeline is working end to end.' -ForegroundColor Green
    Write-Host "  S3 object   : s3://$($state.bucket)/$ObjectKey"
    Write-Host "  Notification: SNS $($instructorEnv.SnsMessageId) delivered to both queues"
    Write-Host "  Deleted     : instructor $($instructorResult.Message.MessageId) / staff $($staffResult.Message.MessageId)"
    $exitCode = 0
}
else {
    Write-Host 'DEMO FAILED - see the FAIL lines above.' -ForegroundColor Red
    $exitCode = 1
}
Write-Host ''

if ($TranscriptPath) { Stop-Transcript | Out-Null }
exit $exitCode
