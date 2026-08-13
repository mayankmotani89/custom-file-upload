# Architecture

## Overview

Event-driven file upload pipeline on AWS. Files are uploaded directly to S3 via
pre-signed URLs, classified (safe vs. threatening), processed through Fargate task
workers, and delivered to a mock Salesforce destination. Every status change is
event-logged to an S3 audit archive.

## Component Diagram

```
┌──────────────────────────────────────────────────────────────────────┐
│ Browser                                                              │
│  1. POST /files ──────────────────────────────► API Gateway          │
│                                                    │                │
│  2. PUT (pre-signed URL) ──────────────────────►  S3 Staging        │
│                                                                      │
│  3. GET /files/{fileId} ◄───── poll every 3s ── API Gateway         │
└──────────────────────────────────────────────────────────────────────┘

API Gateway ──► Lambda presign ──► DynamoDB (status: pending_upload)
                                              │
                                              ▼
              Lambda file-router ◄── S3 ObjectCreated (staging)
                     │
         ┌───────────┴───────────────┐
         ▼                           ▼
    S3 quarantine              S3 clean
    DynamoDB: quarantined      DynamoDB: uploaded
         │                           │
         ▼                           ▼
    SQS quarantine-queue       SQS clean-queue
         │                           │
         └───────────┬───────────────┘
                     ▼
         Fargate: task-runner  (1–50 tasks, auto-scales on queue depth)
              │ quarantine msg      │ clean msg
              ▼                    ▼
         DynamoDB: infected    DynamoDB: processing
                               SQS salesforce-queue
                                    │
                                    ▼
                    Fargate: salesforce-uploader  (1–50 tasks)
                                    │
                                    ▼
                         S3 mock-salesforce (copy)
                         DynamoDB: completed
                                    │
                                    ▼
              DynamoDB Streams ──► Lambda audit-logger ──► S3 audit
```

## Status Transitions

| Status | Set by | Meaning |
|---|---|---|
| `pending_upload` | presign Lambda | Record created, URL issued, waiting for browser upload |
| `uploaded` | file-router Lambda | File received in clean bucket, queued for processing |
| `quarantined` | file-router Lambda | File routed to quarantine (filename contains "bad") |
| `processing` | task-runner Fargate | Task runner picked up the SQS message, forwarding to Salesforce queue |
| `infected` | task-runner Fargate | Task runner processed quarantine message |
| `completed` | salesforce-uploader Fargate | File successfully copied to mock Salesforce bucket |
| `failed` | any component | An error occurred; `errorMessage` field has details |

## AWS Resources

### S3 Buckets

| Bucket | Purpose | Versioning | Public |
|---|---|---|---|
| `custom-file-upload-staging-{accountId}` | Initial upload via pre-signed URL | No | No |
| `custom-file-upload-quarantine-{accountId}` | Files flagged as threats | Yes | No |
| `custom-file-upload-clean-{accountId}` | Safe files awaiting delivery | Yes | No |
| `custom-file-upload-salesforce-{accountId}` | Mock Salesforce destination | Yes | No |
| `custom-file-upload-audit-{accountId}` | Audit log archive (JSON) | Yes | No |
| `custom-file-upload-frontend-{accountId}` | Static website | No | Yes (read) |
| `custom-file-upload-artifacts-{accountId}` | Lambda deployment ZIPs | Yes | No |

### DynamoDB Table: `custom-file-upload-files`

PK: `fileId` (UUID string)

Fields: `fileName`, `contentType`, `fileSize`, `status`, `stagingKey`, `finalKey`,
`presignedUploadUrl`, `createdAt`, `updatedAt`, `errorMessage`

Streams: `NEW_AND_OLD_IMAGES` → audit-logger Lambda

### SQS Queues

| Queue | Triggered by | Consumed by | DLQ |
|---|---|---|---|
| `custom-file-upload-clean-queue` | S3 ObjectCreated on clean bucket | task-runner Fargate | clean-dlq |
| `custom-file-upload-quarantine-queue` | S3 ObjectCreated on quarantine bucket | task-runner Fargate | quarantine-dlq |
| `custom-file-upload-salesforce-queue` | task-runner sends message | salesforce-uploader Fargate | salesforce-dlq |

All queues: SSE-SQS encryption, 14-day retention, visibility timeout 300s, long-poll 20s.

### Lambda Functions

| Function | Trigger | Role | Timeout |
|---|---|---|---|
| `custom-file-upload-presign` | API Gateway POST /files | `lambda-presign-role` | 30s |
| `custom-file-upload-status` | API Gateway GET /files/{fileId} | `lambda-status-role` | 30s |
| `custom-file-upload-file-router` | S3 ObjectCreated (staging) | `lambda-file-router-role` | 60s |
| `custom-file-upload-audit-logger` | DynamoDB Stream | `lambda-audit-role` | 60s |

### ECS Fargate Services

| Service | Queue polled | Min tasks | Max tasks | Scale metric |
|---|---|---|---|---|
| `custom-file-upload-task-runner` | clean + quarantine queues | 1 | 50 | `ApproximateNumberOfMessagesVisible` |
| `custom-file-upload-salesforce-uploader` | salesforce queue | 1 | 50 | `ApproximateNumberOfMessagesVisible` |

Both: 256 CPU / 512 MB memory, `node:22-alpine`, FARGATE launch type, public subnet,
no inbound traffic, HTTPS-only egress.

## Security

### Principle of Least Privilege

Each Lambda and ECS task has its own IAM role. Permissions are scoped to specific
resource ARNs, not account-wide wildcards.

### Pre-signed URLs

- Upload URL: 15-minute expiry, scoped to `{fileId}/{fileName}` key only
- The client uploads directly to S3 — file data never passes through Lambda or API Gateway

### S3 Bucket Security

All buckets block public access at the bucket level. The frontend bucket has a bucket
policy that grants `s3:GetObject` to `*` (required for static website hosting). All
other buckets are completely private.

### SQS Queue Security

Queue policies restrict `sqs:SendMessage` to the corresponding S3 bucket ARN and
account ID only. Queues use SSE-SQS encryption at rest.

### No VPC Configuration

Fargate tasks use the default VPC with public subnets and auto-assigned public IPs.
All AWS service calls (SQS, DynamoDB, S3, ECR) go over HTTPS to public AWS endpoints.
No NAT gateway is required. The security group allows only HTTPS egress (port 443).

## Scaling

The Fargate services auto-scale from 1 to 50 tasks using Application Auto Scaling
with a target tracking policy on the `ApproximateNumberOfMessagesVisible` metric.
Target value is 1.0 — one task per visible message. Scale-out cooldown: 30s.
Scale-in cooldown: 60s.

For 50 concurrent uploads, the system will scale to up to 50 task-runner tasks and
50 salesforce-uploader tasks simultaneously.

## Audit Lifecycle

Audit logs are written to `s3://custom-file-upload-audit-{accountId}/audit/{YYYY}/{MM}/{DD}/{fileId}-{ts}.json`.

**POC configuration**: 1-day expiration on audit logs (for testing the lifecycle mechanism).

**Production recommendation**: Replace expiration with a Glacier transition at 30 days:
```yaml
Transitions:
  - Days: 30
    StorageClass: GLACIER
```

## CloudFormation Stacks

| Stack | Resources | Dependencies |
|---|---|---|
| `custom-file-upload-foundation` | S3, DynamoDB, SQS, IAM | None |
| `custom-file-upload-api` | Lambda presign+status, API Gateway | foundation |
| `custom-file-upload-file-router` | Lambda file-router, S3 notification | foundation |
| `custom-file-upload-fargate` | ECR, ECS, auto-scaling | foundation |
| `custom-file-upload-audit` | Lambda audit-logger, DynamoDB ESM, lifecycle | foundation |
