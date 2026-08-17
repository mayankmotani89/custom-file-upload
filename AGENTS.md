# AGENTS.md

## Cursor Cloud specific instructions

This repo is a **fully AWS-native, event-driven file-upload pipeline** (CloudFormation +
Lambda + Fargate + S3/DynamoDB/SQS + API Gateway). There is **no traditional local dev
server** — the product normally runs by deploying to AWS. See `README.md` and `CLAUDE.md`
for the architecture, deploy phases, and status transitions (don't duplicate them here).

### Toolchain (already provisioned in the environment)
- **Node.js 22**, **AWS CLI v2**, and **Docker** are pre-installed. The startup update
  script only refreshes the Fargate npm dependencies (`fargate/task-runner`,
  `fargate/salesforce-uploader`); Lambdas use the runtime-bundled AWS SDK and have no
  installable deps.

### Non-obvious startup caveats
- **Docker is not auto-started.** Start it before any `docker build` / LocalStack work:
  `sudo dockerd` (run it in a background/tmux session), then
  `sudo chmod 666 /var/run/docker.sock` so the CLI works without sudo.
  Docker 29 note: `/etc/docker/daemon.json` must set `storage-driver: fuse-overlayfs`
  and `features.containerd-snapshotter: false`, and iptables must be `iptables-legacy`
  (already configured in the snapshot).

### Lint / test / build
- **Lint:** there is no ESLint/Prettier config and no test suite. Syntax-check the ESM
  sources with `node --check lambdas/*/index.mjs fargate/*/index.mjs frontend/app.js`.
- **Build (Fargate images):** `docker build -t custom-file-upload-task-runner fargate/task-runner`
  and likewise for `fargate/salesforce-uploader`.
- **Deploy (real run):** `bash scripts/deploy.sh` (or the `scripts/*.ps1` equivalents).
  Requires **AWS credentials** with broad permissions and region `ap-southeast-2`.

### Running the pipeline WITHOUT real AWS (LocalStack)
When no AWS credentials are available, the full pipeline can be exercised against
**LocalStack community `localstack/localstack:3.8`** (S3/SQS/DynamoDB). Important gotchas:
- **Do not use `localstack/localstack:latest`** — recent images require a paid
  `LOCALSTACK_AUTH_TOKEN` and exit immediately without one. Pin an older community tag
  (e.g. `:3.8`).
- The unmodified source reads endpoints from SDK env vars, so no code changes are needed:
  set `AWS_ENDPOINT_URL_S3=http://s3.localhost.localstack.cloud:4566` (so the presign
  Lambda's **virtual-host presigned URLs resolve** — `*.localhost.localstack.cloud` → 127.0.0.1),
  and `AWS_ENDPOINT_URL_DYNAMODB` / `AWS_ENDPOINT_URL_SQS` = `http://localhost:4566`.
- Set `AWS_REQUEST_CHECKSUM_CALCULATION=WHEN_REQUIRED`, otherwise the SDK v3 default
  checksum trailer makes plain `PUT`s to presigned URLs fail with HTTP 400 in LocalStack.
- Triggers that AWS provides automatically must be emulated locally: run the two Fargate
  workers as plain `node index.mjs` processes (they poll SQS), and invoke the
  **file-router** Lambda from an S3-staging → SQS event (LocalStack community cannot invoke
  a local Lambda). The API Gateway tier can be emulated with a tiny HTTP shim that calls
  the `presign`/`status` handlers, letting the static `frontend/` run via any static server.
- Timing note: LocalStack's near-instant S3→SQS delivery can let the task-runner set a
  quarantined file to `infected` **before** file-router's trailing `quarantined` write
  lands, so the final stored state may read `quarantined` instead of `infected`. This is a
  local-emulation race, not an app bug; both are valid quarantine-path UI states.
