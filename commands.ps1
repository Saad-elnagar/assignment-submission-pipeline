# =====================================================
# Student Assignment Submission System - plain commands (S3 + SNS + SQS + IAM)
# Part 1 (steps 0-8) can be run as one file:  ./commands.ps1
# Part 2 (steps 9-11) needs the ReceiptHandle, so run those commands one by one.
# Paths are written for Linux. On Windows use .\assignment.txt instead of ./assignment.txt.
# =====================================================

# ---------- 0) Environment ----------
$env:AWS_ACCESS_KEY_ID="test"
$env:AWS_SECRET_ACCESS_KEY="test"
$env:AWS_DEFAULT_REGION="us-east-1"
$env:AWS_ENDPOINT_URL="http://localhost:4566"
$Account  = "000000000000"
$Bucket   = "assignment-submissions-bucket"
$TopicArn = "arn:aws:sns:us-east-1:${Account}:assignment-submission-uploaded"

aws s3 ls

# ---------- 1) S3 ----------
aws s3 mb s3://$Bucket

# ---------- 2) SNS topic ----------
aws sns create-topic --name assignment-submission-uploaded

# ---------- 3) SQS queues ----------
aws sqs create-queue --queue-name assignment-instructor-queue --attributes VisibilityTimeout=60
aws sqs create-queue --queue-name assignment-staff-queue --attributes VisibilityTimeout=60
aws sqs list-queues
$InstructorQueueUrl = "http://localhost:4566/$Account/assignment-instructor-queue"
$StaffQueueUrl      = "http://localhost:4566/$Account/assignment-staff-queue"

# ---------- 4) Policies ----------
# Without these two policies the fan-out silently does nothing on real AWS:
#   - the topic must allow the S3 service to publish to it
#   - each queue must allow the topic to write to it
$topicPolicy = @{
  Version = "2012-10-17"
  Statement = @(@{
    Effect = "Allow"
    Principal = @{ Service = "s3.amazonaws.com" }
    Action = "SNS:Publish"
    Resource = $TopicArn
    Condition = @{ ArnLike = @{ "aws:SourceArn" = "arn:aws:s3:::$Bucket" } }
  })
}
$topicPolicy | ConvertTo-Json -Depth 10 -Compress | Set-Content topic-policy.json
aws sns set-topic-attributes --topic-arn $TopicArn --attribute-name Policy --attribute-value file://topic-policy.json

foreach ($q in @($InstructorQueueUrl, $StaffQueueUrl)) {
  $queuePolicy = @{
    Version = "2012-10-17"
    Statement = @(@{
      Effect = "Allow"
      Principal = @{ Service = "sns.amazonaws.com" }
      Action = "sqs:SendMessage"
      Resource = "*"
      Condition = @{ ArnEquals = @{ "aws:SourceArn" = $TopicArn } }
    })
  }
  @{ Policy = ($queuePolicy | ConvertTo-Json -Depth 10 -Compress) } |
    ConvertTo-Json -Compress | Set-Content queue-attrs.json
  aws sqs set-queue-attributes --queue-url $q --attributes file://queue-attrs.json
}

# ---------- 5) Fan-out: subscribe both queues to the topic ----------
aws sns subscribe --topic-arn $TopicArn --protocol sqs --notification-endpoint "arn:aws:sqs:us-east-1:${Account}:assignment-instructor-queue"
aws sns subscribe --topic-arn $TopicArn --protocol sqs --notification-endpoint "arn:aws:sqs:us-east-1:${Account}:assignment-staff-queue"
aws sns list-subscriptions-by-topic --topic-arn $TopicArn

# ---------- 6) Bucket notification: an upload under submissions/ is what fires the event ----------
$notification = @{
  TopicConfigurations = @(@{
    Id = "assignment-uploaded"
    TopicArn = $TopicArn
    Events = @("s3:ObjectCreated:*")
    Filter = @{ Key = @{ FilterRules = @(@{ Name = "prefix"; Value = "submissions/" }) } }
  })
}
$notification | ConvertTo-Json -Depth 10 | Set-Content notification.json
aws s3api put-bucket-notification-configuration --bucket $Bucket --notification-configuration file://notification.json
aws s3api get-bucket-notification-configuration --bucket $Bucket

# ---------- 7) IAM ----------
aws iam create-user --user-name student-user
aws iam create-user --user-name instructor-user
aws iam create-user --user-name staff-user

# Student: upload the assignment + publish the notification only
@'
{
  "Version": "2012-10-17",
  "Statement": [
    { "Effect": "Allow", "Action": "s3:PutObject", "Resource": "arn:aws:s3:::assignment-submissions-bucket/submissions/*" },
    { "Effect": "Allow", "Action": "sns:Publish", "Resource": "arn:aws:sns:us-east-1:000000000000:assignment-submission-uploaded" }
  ]
}
'@ | Set-Content student.json
aws iam put-user-policy --user-name student-user --policy-name StudentPolicy --policy-document file://student.json

# Instructor: receive/delete from the instructor queue + download assignments
@'
{
  "Version": "2012-10-17",
  "Statement": [
    { "Effect": "Allow", "Action": ["sqs:ReceiveMessage","sqs:DeleteMessage"], "Resource": "arn:aws:sqs:us-east-1:000000000000:assignment-instructor-queue" },
    { "Effect": "Allow", "Action": "s3:GetObject", "Resource": "arn:aws:s3:::assignment-submissions-bucket/submissions/*" }
  ]
}
'@ | Set-Content instructor.json
aws iam put-user-policy --user-name instructor-user --policy-name InstructorPolicy --policy-document file://instructor.json

# Staff: receive/delete from the staff queue + download assignments
@'
{
  "Version": "2012-10-17",
  "Statement": [
    { "Effect": "Allow", "Action": ["sqs:ReceiveMessage","sqs:DeleteMessage"], "Resource": "arn:aws:sqs:us-east-1:000000000000:assignment-staff-queue" },
    { "Effect": "Allow", "Action": "s3:GetObject", "Resource": "arn:aws:s3:::assignment-submissions-bucket/submissions/*" }
  ]
}
'@ | Set-Content staff.json
aws iam put-user-policy --user-name staff-user --policy-name StaffPolicy --policy-document file://staff.json

# The demo below runs with the test/root credentials. The three users above are the
# least-privilege model: the student can only upload and publish, the instructor and
# the staff member can only read their own queue and download assignments.

# =====================================================
# DEMO
# =====================================================

# ---------- 8) Student uploads the assignment - this upload is what fires the notification ----------
"Assignment 3 - Saad Elnagar" | Set-Content assignment.txt
aws s3 cp ./assignment.txt s3://$Bucket/submissions/2026/student-123-assignment.txt
aws s3 ls s3://$Bucket/submissions/2026/
Start-Sleep -Seconds 3

# =====================================================
# PART 2 - copy and run these ONE BY ONE (not part of the automatic run)
# =====================================================

# ---------- 9) Instructor: receive, download, delete ----------
# aws sqs receive-message --queue-url http://localhost:4566/000000000000/assignment-instructor-queue
# aws s3 cp s3://assignment-submissions-bucket/submissions/2026/student-123-assignment.txt ./instructor-copy.txt
# aws sqs delete-message --queue-url http://localhost:4566/000000000000/assignment-instructor-queue --receipt-handle "PASTE-RECEIPT-HANDLE-HERE"

# ---------- 10) Staff: receive, download, delete ----------
# aws sqs receive-message --queue-url http://localhost:4566/000000000000/assignment-staff-queue
# aws s3 cp s3://assignment-submissions-bucket/submissions/2026/student-123-assignment.txt ./staff-copy.txt
# aws sqs delete-message --queue-url http://localhost:4566/000000000000/assignment-staff-queue --receipt-handle "PASTE-RECEIPT-HANDLE-HERE"

# ---------- 11) Verify both queues are empty (should print nothing) ----------
# aws sqs receive-message --queue-url http://localhost:4566/000000000000/assignment-instructor-queue
# aws sqs receive-message --queue-url http://localhost:4566/000000000000/assignment-staff-queue

# ---------- Cleanup ----------
# aws s3 rb s3://assignment-submissions-bucket --force
# aws sqs delete-queue --queue-url http://localhost:4566/000000000000/assignment-instructor-queue
# aws sqs delete-queue --queue-url http://localhost:4566/000000000000/assignment-staff-queue
# aws sns delete-topic --topic-arn arn:aws:sns:us-east-1:000000000000:assignment-submission-uploaded
