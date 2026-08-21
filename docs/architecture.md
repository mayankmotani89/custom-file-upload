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
| `custom-file-upload-staging-*` | Initial upload via pre-signed URL | No | No |
| `custom-file-upload-quarantine-*` | Files flagged as threats | Yes | No |
| `custom-file-upload-clean-*` | Safe files awaiting delivery | Yes | No |
| `custom-file-upload-salesforce-*` | Mock Salesforce destination | Yes | No |
| `custom-file-upload-audit-*` | Audit log archive (JSON) | Yes | No |
| `custom-file-upload-frontend-*` | Static website (CloudFront origin) | No | No (OAI) |
| `custom-file-upload-artifacts-*` | Lambda deployment ZIPs | Yes | No |

*Bucket suffix is internal to AWS — not exposed via CloudFront or API Gateway URLs.*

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
| `custom-file-upload-task-runner` | clean + quarantine queues | 1 | 5 | `ApproximateNumberOfMessagesVisible` |
| `custom-file-upload-salesforce-uploader` | salesforce queue | 1 | 5 | `ApproximateNumberOfMessagesVisible` |

Both: 256 CPU / 512 MB memory, `node:22-alpine`, FARGATE launch type, **private subnets in cx-dev-vpc**,
`AssignPublicIp: DISABLED`, no inbound traffic, HTTPS-only egress to AWS services (via VPC endpoints or NAT).

### VPC Networking (cx-dev-vpc)

Fargate workers are placed in **private subnets only** — public subnets are not used for ECS tasks.

| Subnet | ID | Type | Used by |
|---|---|---|---|
| cx-dev-priv-az1-subnet | `subnet-0afd80a8b60bc2ebd` | Private | Fargate (AZ1) |
| cx-dev-priv-az3-subnet | `subnet-0fd91ac76e28660a3` | Private | Fargate (AZ3) |
| cx-dev-pub-az1-subnet | `subnet-0ba185fb46251a951` | Public | — |
| cx-dev-pub-az3-subnet | `subnet-068ea8c2ddfdb5fc0` | Public | — |
| cx-dev-n2ws-az1-subnet | `subnet-0a0446c6711a67102` | — | — (not used) |

```mermaid
flowchart TB
    subgraph Public["Public edge (no account ID in URLs)"]
        Browser[Browser]
        CF[CloudFront HTTPS]
        APIGW[API Gateway HTTPS]
    end

    subgraph Regional["Regional services (not in VPC)"]
        Presign[Lambda presign]
        Status[Lambda status]
        Router[Lambda file-router]
        Audit[Lambda audit-logger]
        DDB[(DynamoDB)]
        SQS[SQS queues]
        S3[S3 buckets]
    end

    subgraph VPC["cx-dev-vpc (vpc-015eea101191eeeba)"]
        subgraph PrivateSubnets["Private subnets"]
            TR[Fargate task-runner]
            SF[Fargate salesforce-uploader]
        end
        VPCE[VPC endpoints / NAT]
    end

    Browser --> CF
    Browser --> APIGW
    CF --> S3
    APIGW --> Presign
    APIGW --> Status
    Presign --> DDB
    Presign --> S3
    Status --> DDB
    Router --> S3
    Router --> DDB
    S3 --> Router
    S3 --> SQS
    TR --> VPCE
    SF --> VPCE
    VPCE --> SQS
    VPCE --> DDB
    VPCE --> S3
    SQS --> TR
    SQS --> SF
    TR --> SQS
    SF --> S3
    SF --> DDB
    DDB --> Audit
    Audit --> S3
```

**Public endpoints** exposed to users (no AWS account number in URLs):

- CloudFront: `https://<distribution-id>.cloudfront.net`
- API Gateway: `https://<api-id>.execute-api.ap-southeast-2.amazonaws.com/prod`

Lambdas, DynamoDB, SQS, and S3 buckets are regional AWS services — not placed inside the VPC.
Only Fargate task ENIs are created in cx-dev-vpc private subnets.

## Security

### Principle of Least Privilege

Each Lambda and ECS task has its own IAM role. Permissions are scoped to specific
resource ARNs, not account-wide wildcards.

### Pre-signed URLs

- Upload URL: 15-minute expiry, scoped to `{fileId}/{fileName}` key only
- The client uploads directly to S3 — file data never passes through Lambda or API Gateway

### S3 Bucket Security

All buckets block public access. The frontend is served via **CloudFront OAI** — the S3
origin bucket is private. All other buckets are completely private.

### SQS Queue Security

Queue policies restrict `sqs:SendMessage` to the corresponding S3 bucket ARN only.
Queues use SSE-SQS encryption at rest.

### VPC Configuration

Fargate tasks run in **cx-dev-vpc** private subnets (`cx-dev-priv-az1-subnet`,
`cx-dev-priv-az3-subnet`) with `AssignPublicIp: DISABLED`. AWS service calls
(SQS, DynamoDB, S3, ECR, CloudWatch Logs) reach endpoints via **VPC endpoints or NAT**
within the shared VPC. A dedicated security group allows HTTPS egress only; no inbound rules.

See [VPC Networking](#vpc-networking-cx-dev-vpc) above for subnet layout.

## Scaling

The Fargate services auto-scale from 1 to 50 tasks using Application Auto Scaling
with a target tracking policy on the `ApproximateNumberOfMessagesVisible` metric.
Target value is 1.0 — one task per visible message. Scale-out cooldown: 30s.
Scale-in cooldown: 60s.

For 50 concurrent uploads, the system will scale to up to 50 task-runner tasks and
50 salesforce-uploader tasks simultaneously.

## Audit Lifecycle

Audit logs are written to `s3://custom-file-upload-audit-*/audit/{YYYY}/{MM}/{DD}/{fileId}-{ts}.json`.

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
