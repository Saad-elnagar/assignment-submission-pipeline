#Requires -Version 7.0
<#
.SYNOPSIS
    A consumer for one SQS queue: receive -> handle -> delete with the ReceiptHandle.

.DESCRIPTION
    This is the "consumer" box in the architecture diagram. It polls a queue,
    unpacks the SNS envelope, reads the S3 event, does the queue's job with it,
    and deletes the message with its ReceiptHandle so the queue does not hand
    the same message out again.

    The delete only happens after the work succeeded. If handling throws, the
    message is left alone: its visibility timeout expires and it becomes
    visible again for a retry. That is the whole reliability story of SQS.

.EXAMPLE
    ./Consume-Queue.ps1 -QueueName instructor

.EXAMPLE
    ./Consume-Queue.ps1 -QueueName staff -MaxMessages 20 -Continuous
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('instructor', 'staff')]
    [string] $QueueName,

    [string] $StateFile,
    [int]    $MaxMessages = 10,
    [int]    $WaitSeconds = 10,
    [switch] $Continuous
)

$ErrorActionPreference = 'Stop'
$projectRoot = $PSScriptRoot
if (-not $StateFile) { $StateFile = Join-Path $projectRoot 'pipeline-state.json' }
if (-not (Test-Path $StateFile)) { throw "No state file at $StateFile. Run ./Deploy-Pipeline.ps1 first." }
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

$queueUrl = if ($QueueName -eq 'instructor') { $state.instructorQueueUrl } else { $state.staffQueueUrl }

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

# What the consumer does with one notification. Different work per queue is the
# whole point of the fan-out: same event, two different jobs.
function Invoke-Handler {
    param([string] $Queue, [pscustomobject] $Event)

    if ($Queue -eq 'instructor') {
        # The instructor queue is for whoever grades: it wants the file itself, so it looks the object up.
        $temp = Join-Path ([IO.Path]::GetTempPath()) ("assignment-" + [guid]::NewGuid().ToString('N') + [IO.Path]::GetExtension($Event.Key))
        Invoke-AwsCli -CliArgs @('s3api', 'get-object', '--bucket', $Event.Bucket, '--key', $Event.Key, $temp) | Out-Null
        $preview = (Get-Content -Path $temp -TotalCount 3) -join ' | '
        Remove-Item $temp -Force
        Write-Host "   [instructor] new submission to grade: $($Event.Key) ($($Event.Size) bytes)"
        Write-Host "   [instructor] first lines: $preview"
    }
    else {
        # The staff queue only records the submission: it never touches the object itself.
        Write-Host "   [staff] recorded one submission: bucket=$($Event.Bucket) size=$($Event.Size) at $($Event.Time)"
    }
}

Write-Host "Consuming queue '$QueueName' -> $queueUrl" -ForegroundColor Cyan
if ($Continuous) { Write-Host 'Press Ctrl+C to stop.' -ForegroundColor DarkGray }

$handled = 0
do {
    $resp = Invoke-AwsJson -CliArgs @('sqs', 'receive-message', '--queue-url', $queueUrl,
                               '--max-number-of-messages', "$MaxMessages",
                               '--wait-time-seconds', "$WaitSeconds",
                               '--attribute-names', 'All')
    $messages = @()
    if ($resp -and $resp.PSObject.Properties.Name -contains 'Messages' -and $resp.Messages) { $messages = @($resp.Messages) }

    foreach ($message in $messages) {
        try {
            $outer = $message.Body | ConvertFrom-Json
            if ($outer.Type -eq 'Notification') { $event = $outer.Message | ConvertFrom-Json } else { $event = $outer }

            if ($event.Records) {
                foreach ($record in @($event.Records)) {
                    Invoke-Handler -Queue $QueueName -Event ([pscustomobject]@{
                        Bucket = $record.s3.bucket.name
                        Key    = [System.Uri]::UnescapeDataString($record.s3.object.key)
                        Size   = $record.s3.object.size
                        Time   = $record.eventTime
                    })
                }
            }
            else {
                Write-Host "   [skip] non-object notification: $($event.Event)"
            }

            # The work is done: now, and only now, delete the message.
            Invoke-AwsCli -CliArgs @('sqs', 'delete-message', '--queue-url', $queueUrl,
                           '--receipt-handle', $message.ReceiptHandle) | Out-Null
            $handled++
            Write-Host "   [delete] message $($message.MessageId) removed with its ReceiptHandle" -ForegroundColor Green
        }
        catch {
            # No delete: the visibility timeout expires and the message comes back.
            Write-Host "   [retry] handling failed, message left in the queue: $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }

    if (-not $messages -and -not $Continuous) { Write-Host '   queue is empty' -ForegroundColor DarkGray }
    if (-not $messages -and $Continuous) { Start-Sleep -Seconds 2 }
} while ($Continuous -or $messages.Count -gt 0)

Write-Host "Handled $handled message(s) from '$QueueName'." -ForegroundColor Cyan
