# swift-stream

A cloud video processing pipeline modeled on how streaming services prepare content: upload a video and get back an adaptive bitrate HLS ladder, a standalone audio track, and translated subtitles. It is built on S3, SQS, DynamoDB and Go workers that run FFmpeg, not on a managed transcoding service.

> **Status: early.** Today the pipeline does one thing end to end: the browser uploads a video, a Go worker extracts its audio as MP3, and the web app plays it and offers it for download. The worker's ECS service is defined in Terraform but has not yet run on real AWS. The API's ECS service, the HLS ladder, subtitles and orchestration are not built yet. See [Roadmap](#roadmap).

## Tech stack and architecture

| Component | Stack |
| --- | --- |
| API (`server/`) | Python 3.11+, FastAPI, uvicorn, boto3 |
| Worker (`worker/`) | Go 1.26, AWS SDK for Go v2, FFmpeg and ffprobe (arguments built with `u2takey/ffmpeg-go`) |
| Web app (`client/`) | React 19, TypeScript, Vite, Bun |
| Infrastructure (`infra/`) | Terraform ≥ 1.10, AWS provider `~> 6.44`, `terraform-aws-modules` |
| AWS services | S3, SQS (with a dead-letter queue), DynamoDB, ECR, ECS on Fargate (arm64), AWS Budgets |

### Request flow

```text
Browser ──POST /upload──> API ──creates job (pending)──> DynamoDB
Browser ──PUT (presigned URL)──> S3 raw bucket  uploads/<job id>/source.<ext>
S3 ObjectCreated event ──> SQS job queue ──> Go worker
    worker: download → ffmpeg (extract audio) → ffprobe check → upload
    ──> S3 processed bucket  uploads/<job id>/audio.mp3
    ──> DynamoDB job status: processing → completed | failed
Browser ──GET /jobs/<job id>/audio (polls)──> API ──> presigned play and download URLs
```

Video bytes never pass through the API: the browser uploads directly to S3 with a presigned PUT URL. The URL signs the content type and exact size, so S3 rejects an upload that doesn't match.

SQS delivers each message at least once, so the worker has to tolerate duplicates. It writes the output to a key derived from the source key, so a redelivery overwrites the same object. Its DynamoDB updates are conditional, so a late duplicate can't reopen or fail a job that has already completed. While a job runs, a heartbeat keeps extending the message's visibility timeout. On SIGTERM the worker releases the message to another worker. Every FFmpeg run has a timeout tied to a `context`.

### Repository layout

```text
server/                 FastAPI app
  app/main.py           app setup, startup config checks, CORS
  app/routes/           HTTP layer: /health, /ready, /upload, /jobs/{id}/audio
  app/handlers/         request logic (no FastAPI imports)
  app/aws.py            credential check (STS), S3 presigners
  app/jobs.py           DynamoDB job records
  tests/
worker/                 Go module github.com/lavale1012/ss-go-wrkr
  main.go               config, wiring, signal handling
  consumer/             SQS long-poll loop, visibility heartbeat, retry limit
  job/                  S3 event parsing, download → process → upload
  media/                FFmpeg/ffprobe execution (audio extraction)
  jobstate/             DynamoDB job state with conditional updates
  workdir/              per-process scratch directory with a file lock
  awsclient/            AWS config loading and STS check
client/                 Vite + React upload page with an audio player
infra/                  Terraform for the AWS resources (one file per service)
  bootstrap/            separate config that creates the Terraform state bucket
scripts/
  push-image.sh         builds an image and pushes it to ECR
  smoke-test-worker.sh  uploads a clip and checks that the deployed worker completes it
```

`server/` and `worker/` each have a `Dockerfile`; both build for arm64 (Fargate on Graviton) and amd64.

## Prerequisites and installation

You need:

- Go 1.26.3 or later
- Python 3.11 or later
- [Bun](https://bun.sh)
- FFmpeg and ffprobe on your `PATH` (the worker checks for both at startup)
- Terraform 1.10 or later
- An AWS account, with credentials available through the default chain (environment variables, `~/.aws/credentials`, or SSO). Those credentials need permission to create the resources in `infra/`. They also need the access the services use: S3 get and put, SQS receive and delete, and DynamoDB get, put and update.
- `jq` and `curl`, for the command-line example in [Usage](#usage)

Clone the repository and install each component's dependencies:

```sh
git clone https://github.com/Lavale1012/swift-stream.git
cd swift-stream

# API
python3 -m venv server/.venv
server/.venv/bin/pip install -e "server[dev]"

# Worker
(cd worker && go mod download)

# Web app
(cd client && bun install)
```

### Provision the AWS resources

The API and worker need a real raw-upload bucket, processed bucket, job queue and jobs table, even when you run them locally. Terraform creates all of them.

**1. Create the state bucket.** You only do this once. `infra/bootstrap/` is a separate configuration that keeps its own state in a local, gitignored `terraform.tfstate`.

```sh
terraform -chdir=infra/bootstrap init
terraform -chdir=infra/bootstrap apply -var state_bucket_name=<globally-unique-state-bucket>
```

**2. Initialise the main configuration** against that bucket. The backend's region is hard-coded to `us-east-1` in `infra/versions.tf`.

```sh
terraform -chdir=infra init -backend-config="bucket=<globally-unique-state-bucket>"
```

**3. Set the required variables.** Create `infra/terraform.tfvars`, which is gitignored:

```hcl
availability_zones      = ["us-east-1a", "us-east-1b"]
raw_uploads_bucket_name = "<unique-name>-raw"
processed_bucket_name   = "<unique-name>-processed"
web_bucket_name         = "<unique-name>-web"
budget_alert_emails     = ["you@example.com"]

# The NAT gateway bills hourly. Only the deployed worker needs it (it pulls its
# image and reaches AWS APIs through it), so leave it off while the services run
# on your machine.
enable_nat_gateway = false
```

**4. Apply:**

```sh
terraform -chdir=infra plan
terraform -chdir=infra apply
```

To tear everything down, run `terraform -chdir=infra destroy`. `force_destroy_buckets` defaults to `true`, so the destroy also deletes the objects in the buckets.

## Configuration

### API (`server/`)

| Variable | Required | Default | Purpose |
| --- | --- | --- | --- |
| `UPLOAD_BUCKET` | yes | none | Raw uploads bucket (Terraform output `raw_uploads_bucket_name`) |
| `OUTPUT_BUCKET` | yes | none | Processed bucket (`processed_bucket_name`) |
| `JOBS_TABLE` | yes | none | Jobs table (`jobs_table_name`) |
| `AWS_DEFAULT_REGION` | yes, unless set in `~/.aws/config` | none | boto3 reads this variable, **not** `AWS_REGION` |
| `CORS_ALLOWED_ORIGINS` | no | `http://localhost:5173` | Comma-separated origins allowed to call the API. Keep in step with `upload_cors_allowed_origins` in `infra/variable.tf`, which sets the upload bucket's CORS rule. |
| `PORT` | no | `8080` | Listen port for `python -m app` |

At startup the API verifies its credentials with an STS call. It exits if a required variable, the credentials, or the region is missing.

### Worker (`worker/`)

| Variable | Required | Default | Purpose |
| --- | --- | --- | --- |
| `JOB_QUEUE_URL` | yes | none | SQS job queue (`job_queue_url`) |
| `OUTPUT_BUCKET` | yes | none | Processed bucket (`processed_bucket_name`) |
| `JOBS_TABLE` | yes | none | Jobs table (`jobs_table_name`) |
| `AWS_REGION` | yes, unless set in `~/.aws/config` | none | The Go SDK reads this variable |
| `WORK_DIR` | no | `$TMPDIR/swift-stream-worker` | Scratch directory for downloaded videos. Several workers can share it. |

Fixed limits in code: up to 5 delivery attempts per message (`maxAttempts` in `worker/main.go`; the queue's dead-letter `maxReceiveCount` defaults to 3 and must stay below 5), a 10-minute timeout per FFmpeg run, and a 2-minute SQS visibility timeout renewed every minute.

### Web app (`client/`)

| Variable | Default | Purpose |
| --- | --- | --- |
| `VITE_API_URL` | `http://localhost:8080` | API base URL. Copy `client/.env.example` to `client/.env.local` to change it. |

Uploads are limited to 1 GiB. Accepted types are `video/mp4`, `video/quicktime`, `video/webm` and `video/x-matroska`. The limits are enforced by the API and mirrored in `client/src/api.ts`.

### Loading Terraform outputs into your shell

From the repository root, write the outputs to `local.env`. The name matches `*.env` in `.gitignore`, so the file won't be committed.

```sh
cat > local.env <<EOF
UPLOAD_BUCKET=$(terraform -chdir=infra output -raw raw_uploads_bucket_name)
OUTPUT_BUCKET=$(terraform -chdir=infra output -raw processed_bucket_name)
JOBS_TABLE=$(terraform -chdir=infra output -raw jobs_table_name)
JOB_QUEUE_URL=$(terraform -chdir=infra output -raw job_queue_url)
AWS_REGION=$(terraform -chdir=infra output -raw aws_region)
AWS_DEFAULT_REGION=$(terraform -chdir=infra output -raw aws_region)
EOF
```

Load it in each terminal you start a service from:

```sh
set -a; . ./local.env; set +a
```

## Usage

Run each service in its own terminal from the repository root, after loading `local.env`:

```sh
# Terminal 1: API on http://localhost:8080 (interactive docs at /docs)
cd server && .venv/bin/python -m app

# Terminal 2: worker, long-polling the job queue
cd worker && go run .

# Terminal 3: web app on http://localhost:5173
cd client && bun run dev
```

Open <http://localhost:5173> and drop in a video. The page uploads it to S3 with a progress bar, then polls until the worker finishes, then shows an audio player and a download link. Use a short clip of 30–60 seconds: every run costs S3, SQS and DynamoDB requests.

For development, `cd server && .venv/bin/uvicorn app.main:app --reload --port 8080` runs the API with auto-reload.

### The same flow from the command line

```sh
# A 10-second test clip with a 440 Hz tone
ffmpeg -f lavfi -i testsrc=duration=10:size=1280x720:rate=30 \
       -f lavfi -i sine=frequency=440:duration=10 \
       -c:v libx264 -pix_fmt yuv420p -c:a aac -shortest clip.mp4

# 1. Ask the API for a presigned upload URL; this also creates the job
SIZE=$(wc -c < clip.mp4 | tr -d ' ')
RESP=$(curl -sS -X POST http://localhost:8080/upload \
  -H 'Content-Type: application/json' \
  -d "{\"contentType\":\"video/mp4\",\"size\":$SIZE}")
JOB_ID=$(echo "$RESP" | jq -r .jobId)

# 2. Upload straight to S3. Content-Type and size must match what was signed.
curl -sS -X PUT -H 'Content-Type: video/mp4' --upload-file clip.mp4 "$(echo "$RESP" | jq -r .url)"

# 3. Poll for the audio: 409 {"detail":"audio not ready: job is processing"} until done,
#    then 200 {"playUrl": ..., "downloadUrl": ..., "expiresIn": 900}
curl -sS http://localhost:8080/jobs/$JOB_ID/audio | jq .

# 4. Download the MP3
curl -sS -o audio.mp3 "$(curl -sS http://localhost:8080/jobs/$JOB_ID/audio | jq -r .downloadUrl)"
```

### API reference

| Method and path | Request | Responses |
| --- | --- | --- |
| `POST /upload` | `{"contentType": "video/mp4", "size": <bytes>}` | 200 `{jobId, url, method, headers, key, expiresIn}` (URL valid for 15 minutes); 422 for an invalid type or size; 500 if presigning or the job write fails |
| `GET /jobs/{job_id}/audio` | `job_id`: 32 lowercase hex characters | 200 `{playUrl, downloadUrl, expiresIn}` (inline and attachment URLs, 15 minutes); 404 for an unknown job; 409 while it is pending, processing or failed; 422 for a malformed ID |
| `GET /health`, `GET /ready` | none | Liveness and readiness |

A failed job returns 409 until its retries run out. SQS redelivers it, so the web app treats `failed` as final only after 3 minutes.

## Testing

None of the test suites need AWS access.

```sh
# API: 48 tests. The app's AWS startup is skipped, and DynamoDB calls are checked with botocore's Stubber.
cd server && .venv/bin/pytest
.venv/bin/pytest tests/test_api.py::test_upload_returns_presigned_url    # a single test

# Worker
cd worker
go vet ./...
go test ./...
go test -run TestExtractAudio ./media/                                   # a single test
DYNAMODB_ENDPOINT=http://localhost:8000 go test ./jobstate/              # also checks the update expressions against DynamoDB Local or moto
```

The `media` tests run real FFmpeg on generated clips and skip when FFmpeg isn't installed. `TestAgainstDynamoDB` in `jobstate` runs only when `DYNAMODB_ENDPOINT` is set.

```sh
# Web app: no tests yet. Lint, then type-check and build.
cd client
bun run lint
bun run build

# Terraform: formatting and validation, without AWS access
terraform -chdir=infra init -backend=false
terraform -chdir=infra fmt -recursive -check
terraform -chdir=infra validate
```

There is no CI yet. Run these checks before you open a pull request.

## Roadmap

- [x] **0. FFmpeg locally:** a 3-rendition HLS ladder with a separate audio group and a master playlist, played in hls.js
- [ ] **1. Go worker locally:** SQS consumer, job state, audio extraction, timeouts and a Docker image work. FFmpeg progress reporting remains.
- [ ] **2. Terraform cloud skeleton:** VPC, S3 buckets, SQS with a DLQ, S3 → SQS notification, DynamoDB, ECR, IAM task roles and a budget are defined, but not yet applied to a real account.
- [ ] **3. Workers on ECS Fargate:** the worker's service and task role are defined with a fixed task count. Scaling on queue depth, down to zero when idle, remains.
- [ ] **4. Orchestration:** split each job into stages with parallel branches (Step Functions or Temporal, undecided)
- [ ] **5. Subtitles:** speech-to-text → WebVTT → translations → subtitle tracks in the master playlist
- [ ] **6. Chunked parallel encoding:** split at keyframes, encode chunks in parallel, stitch them together, and benchmark the result
- [ ] **7. Per-title encoding:** complexity analysis and VMAF scores choose a bitrate ladder for each video
- [ ] **8. Frontend, CloudFront, observability:** player with quality and subtitle selectors, status page, per-stage metrics
