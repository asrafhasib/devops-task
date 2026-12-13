# DevOps Task – build, ship, deploy and observe a small web service

A FastAPI service taken from source to a hardened container, a gated CI/CD
pipeline, AWS infrastructure as code, a Kubernetes (kind) deployment and a
full Prometheus / Grafana / Loki / Alloy observability stack.

> **TODO before submitting** – replace every `TODO` / `CHANGE_ME` in this file
> and in `terraform/envs/*.tfvars`, `terraform/backend/*.hcl` and the
> `Dockerfile` source label, and add your screenshots to `docs/screenshots/`.

## Contents

1. [Repository layout](#repository-layout)
2. [Quick start (local)](#quick-start-local)
3. [Step 1 – Application & container](#step-1--application--container)
4. [Step 2 – CI/CD](#step-2--cicd-github-actions)
5. [Step 3 – Terraform](#step-3--infrastructure-as-code-terraform)
6. [Step 4 – Kubernetes on kind](#step-4--kubernetes-kind)
7. [Step 5 – Observability](#step-5--observability-stack)
8. [Step 6 – Health script](#step-6--linux-automation-system_healthsh)
9. [Architecture](#architecture)
10. [Design decisions](#design-decisions)
11. [Deployment & rollback strategy](#deployment--rollback-strategy)
12. [Security considerations](#security-considerations)
13. [AWS cost estimate](#rough-monthly-aws-cost-estimate)
14. [What I would improve with more time](#what-i-would-improve-with-more-time)
15. [Use of AI tools](#use-of-ai-tools)

A detailed walkthrough for **Windows + WSL2 + Docker Desktop + kind** is in
[`docs/RUNBOOK.md`](docs/RUNBOOK.md).

---

## Repository layout

```
app/                    FastAPI service (config, JSON logging, metrics)
tests/                  pytest unit tests (coverage gate 85 %)
Dockerfile              multi-stage, distroless, non-root, HEALTHCHECK, OCI labels
docker-compose.yml      app + "monitoring" profile (6 observability components)
monitoring/             Prometheus, alert rules, Loki, Alloy, Grafana provisioning + dashboards
.github/workflows/      ci.yml (PR) · cd.yml (main) · deploy.yml (reusable deploy + rollback)
terraform/              bootstrap/ (state bucket) · shared/ (ECR + OIDC) · root = per-env EC2 stack
k8s/                    Kustomize manifests + kind cluster config
scripts/                system_health.sh · deploy-app.sh (EC2) · kind-up.sh · k8s-rollout-demo.sh
scripts/systemd, cron/  5-minute schedule for the health script
docs/                   runbook, screenshots, captured demo output
```

## Quick start (local)

**Prerequisites:** Docker Engine 24+ with Compose v2 (Docker Desktop on
Windows/macOS), `make`, `curl`. For Python tests: Python 3.11+. For Kubernetes:
`kind` ≥ 0.27 and `kubectl` ≥ 1.30. For AWS: Terraform ≥ 1.10 and AWS CLI v2.

```bash
git clone https://github.com/asrafhasib/devops-task.git && cd devops-task
cp .env.example .env                       # set GRAFANA_ADMIN_PASSWORD

# App only
docker compose up -d --build
curl -s localhost:8080/        # {"message":"Hello from DevOps Task!","status":"running","version":"1.0.0"}
curl -s localhost:8080/health  # {"status":"ok"}
curl -s localhost:8080/metrics | head

# App + observability stack
docker compose --profile monitoring up -d --build
docker compose --profile monitoring ps     # all should be "running"/"healthy"
make traffic &                              # optional: generate requests
```

Open **Grafana at http://localhost:3000** and log in with the credentials from
`.env`. The dashboards are in the **DevOps Task** folder:
*Application – Overview*, *Host – Node Exporter*, *Containers – cAdvisor*.
Stop with `docker compose --profile monitoring down` (add `-v` to delete data).

---

## Step 1 – Application & container

| Endpoint | Purpose |
|---|---|
| `GET /` | `{"message": "Hello from DevOps Task!", "status": "running", "version": "<APP_VERSION>"}` |
| `GET /health` | liveness + readiness (`{"status":"ok"}`) |
| `GET /metrics` | Prometheus: `http_requests_total`, `http_request_errors_total`, `http_request_duration_seconds` histogram, `http_requests_in_progress`, `app_info` |
| `GET /debug/error` | returns 500 on purpose for alert/dashboard demos – **only registered if `ENABLE_DEBUG_ENDPOINTS=true`** |

* **Configuration from env only:** `PORT`, `LOG_LEVEL`, `APP_ENV`, `APP_VERSION`,
  `ENABLE_DEBUG_ENDPOINTS`, `SHUTDOWN_TIMEOUT_SECONDS` (`app/config.py`).
* **Structured logs:** one JSON object per line on stdout (`ts, level, logger, msg, service, env, version`
  plus `method, path, status, duration_ms` on request logs). Probe/scrape requests log at DEBUG to cut noise.
* **Metric label cardinality:** the `path` label is the *route template*;
  unknown URLs collapse into `path="unmatched"`, so scanners cannot explode the series count.
* **Graceful shutdown:** on SIGTERM uvicorn stops accepting connections, drains in-flight
  requests for up to `SHUTDOWN_TIMEOUT_SECONDS`, runs the FastAPI lifespan shutdown hook and exits.

### Tests

```bash
python3 -m venv .venv && . .venv/bin/activate
pip install -r requirements-dev.txt
ruff check . && ruff format --check .
pytest                       # 8 tests, coverage report, fails under 85 %
```

### Dockerfile

* **Multi-stage:** `python:3.11.14-slim-bookworm` builds wheels into `/install`,
  runtime is `gcr.io/distroless/python3-debian12:nonroot` (no shell, no package manager).
* **Pinned bases** via build args (pin to `@sha256:` digests for full immutability; Dependabot keeps them fresh).
* **Non-root:** numeric `USER 65532:65532`, so Kubernetes `runAsNonRoot` can verify it.
* **Read-only friendly:** bytecode is compiled at build time.
* **HEALTHCHECK** in exec form with the Python interpreter (no curl in distroless).
* **OCI labels:** title, version, revision, created, source, licenses, base.name.
* **`.dockerignore`** is an allow-list: only `requirements.txt` and `app/` enter the build context.
* **Final image size: `TODO` MB** (`docker image ls devops-task-app` – expected ≈ 70–80 MB; the
  distroless Python base is ~50 MB of that).

### docker-compose

`docker-compose.yml` runs the app on **8080** with a health check,
`restart: unless-stopped`, CPU/memory limits and reservations, a read-only root
filesystem, `cap_drop: [ALL]` and `no-new-privileges`.

---

## Step 2 – CI/CD (GitHub Actions)

| Workflow | Trigger | What it does |
|---|---|---|
| `ci.yml` | every PR (and reused by `cd.yml`) | **lint-and-test:** ruff, pytest + coverage (gate 85 %, markdown summary, XML artifact) · **lint-infra:** hadolint, shellcheck, `terraform fmt`/`validate` for all 3 stacks, kubeconform on rendered Kustomize, `docker compose config` · **build-and-scan:** build, **Trivy fails the job on any fixable CRITICAL CVE**, SARIF upload, container smoke test (non-root, read-only, SIGTERM) |
| `cd.yml` | push to `main` | runs `ci.yml` → Trivy gate → **multi-arch build (amd64 + arm64)** with GitHub Actions layer cache → push to **ECR via OIDC** with tags `<git-sha>` and `<semver>` → SBOM + provenance → **cosign keyless signature** → deploy staging → deploy production (optional, approval) |
| `deploy.yml` | reusable | assume environment-scoped role (OIDC) → **SSM Run Command** `deploy-app.sh <image>` (host smoke test + automatic rollback) → **external smoke test** of `/health` and the served version → on failure **`deploy-app.sh --rollback`** |

**Tagging:** `VERSION` holds `MAJOR.MINOR`; the patch number is the workflow run
number, so every main build gets a unique, increasing semver (e.g. `1.0.42`)
plus the full commit SHA. `latest` is never used. ECR tags are **immutable**, so
a tag always means the same bytes and rollbacks are exact. Re-running a workflow
skips the build if the SHA tag already exists.

### Required configuration (no secrets in the repo)

AWS access uses **GitHub OIDC** – there are **no AWS access keys** anywhere,
and the workflows need **no GitHub *secrets* at all**, only *variables*:

| Scope | Variable | Value (from Terraform outputs) |
|---|---|---|
| Repository | `AWS_REGION` | e.g. `ap-southeast-1` |
| Repository | `AWS_ACCOUNT_ID` | 12-digit account id |
| Repository | `ECR_REPOSITORY` | `devops-task-app` |
| Repository | `AWS_CI_PUSH_ROLE_ARN` | `terraform/shared` output `ci_push_role_arn` |
| Repository | `ENABLE_PRODUCTION_DEPLOY` | `true` to enable the production job |
| Environment `staging` | `AWS_DEPLOY_ROLE_ARN`, `EC2_INSTANCE_ID`, `APP_URL` | staging stack outputs |
| Environment `production` | same three | production stack outputs; add **required reviewers** |

Set them under *Settings → Secrets and variables → Actions → Variables* and
*Settings → Environments*. The IAM trust policies only accept tokens from
`repo:<owner>/<repo>:ref:refs/heads/main` (push role) and
`repo:<owner>/<repo>:environment:<env>` (deploy roles).

**Evidence of a deploy run:** `TODO` – add a screenshot of a green CD run to
`docs/screenshots/cd-run.png` (or link the run) if AWS resources were destroyed.

> **Supply-chain note.** In March 2026 76 of 77 `aquasecurity/trivy-action` tags
> were force-pushed to credential-stealing code (CVE-2026-33634). This repo uses
> the unaffected `trivy-action@v0.35.0` with Trivy `v0.69.3`. For production I
> would pin **every** action to a full commit SHA (e.g. with `pinact`) and let
> Dependabot bump them.

---

## Step 3 – Infrastructure as code (Terraform)

Three stacks, applied in order:

| Stack | State | Creates |
|---|---|---|
| `terraform/bootstrap` | local (once) | S3 state bucket: versioning, SSE, public-access block, TLS-only policy |
| `terraform/shared` | S3 `devops-task/shared/…` | ECR repo (immutable tags, scan on push, lifecycle), GitHub OIDC provider, CI push role |
| `terraform/` (root) | S3 `devops-task/<env>/…` | per env: security group, EC2 (AL2023, IMDSv2, encrypted gp3), instance profile, CloudWatch log group with retention, GitHub deploy role |

* **Remote state + locking:** S3 backend with `use_lockfile = true` (S3-native
  locking, Terraform ≥ 1.10 – no DynamoDB table needed).
* **Staging vs production:** same code, different `envs/<env>.tfvars` and
  `backend/<env>.hcl` (separate state files).
* **Least privilege:** the instance role can only pull from *one* ECR repo and
  write to *one* log group, plus `AmazonSSMManagedInstanceCore` for SSM. The
  deploy role can only `ssm:SendCommand` `AWS-RunShellScript` on *its* instance.
* **Network:** default VPC; the security group allows only the app port (80)
  inbound. **No SSH** – port 22 is closed; use `aws ssm start-session`.
  Egress is limited to 443.
* **Bootstrap:** user data installs Docker and the ECR credential helper (Docker
  authenticates with the instance role), writes config and installs
  `/usr/local/bin/deploy-app.sh`.
* **Logs:** containers use the `awslogs` driver → `/devops-task/<env>/app`
  (7 days staging, 30 days production).

```bash
# 0) once per account
cd terraform/bootstrap
terraform init && terraform apply -var="state_bucket_name=<unique-bucket>"
# put the bucket name into terraform/backend/*.hcl

# 1) shared resources
cd ../shared
terraform init -backend-config=../backend/shared.hcl
terraform apply -var="github_repository=<owner>/<repo>"

# 2) an environment
cd ..
terraform init -backend-config=backend/staging.hcl -reconfigure
terraform plan  -var-file=envs/staging.tfvars -out=staging.tfplan
terraform apply staging.tfplan
terraform output              # copy values into GitHub variables

# clean up
terraform destroy -var-file=envs/staging.tfvars
(cd shared && terraform destroy -var="github_repository=<owner>/<repo>")
```

**Evidence:** `TODO` – `docs/screenshots/terraform-plan.png` and `terraform-apply.png`.

---

## Step 4 – Kubernetes (kind)

Manifests are under `k8s/` and applied with Kustomize (`kubectl apply -k k8s`):

| File | Highlights |
|---|---|
| `deployment.yaml` | 2 replicas, `RollingUpdate maxUnavailable: 0 / maxSurge: 1`, `minReadySeconds: 5`; startup/readiness/liveness probes on `/health`; requests 50m/64Mi, limits 250m/128Mi; `runAsNonRoot`, UID 65532, `readOnlyRootFilesystem`, `drop: [ALL]`, seccomp `RuntimeDefault`; native `preStop: sleep 5` so endpoints are removed before SIGTERM; topology spread across nodes; SA token not mounted |
| `configmap.yaml` | non-secret config (`PORT`, `LOG_LEVEL`, `APP_ENV`, …) |
| Secret | **not committed** – `kind-up.sh` generates it with `kubectl create secret … --from-literal`; `secret.example.yaml` documents the shape only |
| `service.yaml` / `ingress.yaml` | ClusterIP + ingress-nginx; kind maps host **8081** → ingress 80 |
| `hpa.yaml` | CPU 70 % of request, 2–6 replicas, fast scale-up, 5-min scale-down stabilisation |
| `pdb.yaml` | `minAvailable: 1` during node drains |
| `namespace.yaml` | Pod Security Admission **restricted** enforced |

```bash
./scripts/kind-up.sh        # cluster (1 control-plane + 2 workers), ingress-nginx, metrics-server,
                            # build + kind load image, create Secret, apply manifests
curl -s http://localhost:8081/
kubectl -n devops-task get deploy,pods,svc,ingress,hpa
# port-forward alternative to the ingress:
kubectl -n devops-task port-forward svc/devops-task-app 8082:80
```

### Zero-downtime rolling update and rollback

`./scripts/k8s-rollout-demo.sh` builds `1.1.0`, sends a request every 50 ms
through the ingress during the rollout, counts non-200 responses, then rolls
back with `kubectl rollout undo` under the same load. It saves the full
transcript to `docs/k8s-rollout-demo-output.txt`.

Commands it runs:

```bash
docker build --build-arg APP_VERSION=1.1.0 -t devops-task-app:1.1.0 .
kind load docker-image devops-task-app:1.1.0 --name devops-task
kubectl -n devops-task set image deployment/devops-task-app app=devops-task-app:1.1.0
kubectl -n devops-task annotate deployment/devops-task-app kubernetes.io/change-cause="update to 1.1.0" --overwrite
kubectl -n devops-task rollout status deployment/devops-task-app
kubectl -n devops-task rollout history deployment/devops-task-app
kubectl -n devops-task rollout undo deployment/devops-task-app
kubectl -n devops-task rollout status deployment/devops-task-app
```

Output from my run:

```text
TODO: paste the contents of docs/k8s-rollout-demo-output.txt here
(key lines: "requests sent during rollout: N, non-200 responses: 0",
 curl showing "version":"1.1.0" after the update and "version":"1.0.0" after the undo,
 and the rollout history revisions)
```

**Why it is zero-downtime:** `maxUnavailable: 0` keeps full capacity; a new pod
only receives traffic after its readiness probe passes and stays ready for
`minReadySeconds`; old pods get `preStop sleep 5` so ingress-nginx stops routing
to them **before** SIGTERM, then uvicorn drains in-flight requests.

### How this changes on EKS

* **Ingress:** AWS Load Balancer Controller (ALB, ACM TLS, WAF) instead of
  ingress-nginx. ingress-nginx is retired upstream as of March 2026, so I would
  move to Gateway API over time.
* **Secrets:** External Secrets Operator (or Secrets Store CSI driver) syncing from
  AWS Secrets Manager/SSM Parameter Store; no `kubectl create secret` by hand.
* **Identity:** IRSA or EKS Pod Identity bound to the ServiceAccount (annotation
  already stubbed); pods get scoped AWS permissions with no node-wide credentials.
* **Node autoscaling:** Karpenter (or Cluster Autoscaler) on managed node groups
  across 3 AZs; the HPA scales pods, Karpenter scales nodes.
* **Delivery:** images from ECR by digest; Argo CD/Flux GitOps with Helm or Kustomize
  overlays per environment; Argo Rollouts for canaries.
* **Hardening:** NetworkPolicies (VPC CNI), private API endpoint, control-plane
  logging, Pod Security Admission restricted, Kyverno to require signed images.
* **Observability:** kube-prometheus-stack or Amazon Managed Prometheus/Grafana,
  Loki on S3, Alloy as a DaemonSet.

---

## Step 5 – Observability stack

`docker compose --profile monitoring up -d` adds **Prometheus, Grafana, Loki,
Grafana Alloy, Node Exporter and cAdvisor** (all image versions pinned).

```mermaid
flowchart LR
  app[app /metrics] --> prom[Prometheus<br/>15d / 5GB retention]
  ne[Node Exporter<br/>host metrics] --> prom
  cad[cAdvisor<br/>container metrics] --> prom
  dock[(Docker socket<br/>container logs)] --> alloy[Grafana Alloy<br/>JSON parsing]
  alloy --> loki[Loki<br/>7d retention]
  prom --> graf[Grafana :3000<br/>provisioned as code]
  loki --> graf
  prom --> rules[Alert rules]
```

### Metrics
Prometheus scrapes `app:8080/metrics`, `node-exporter:9100`, `cadvisor:8080` (plus
itself, Loki and Alloy) every 15 s. **Retention:** `--storage.tsdb.retention.time=15d`
and `--storage.tsdb.retention.size=5GB`, whichever is hit first.

### Logs and label choices
Alloy discovers every container through the Docker API, tails its logs and
ships them to Loki. Containers with the label `logging.format=json` (the app)
go through a JSON pipeline that also takes the event timestamp from the log line.

| Field | Stored as | Why |
|---|---|---|
| `container`, `service`, `compose_project` | label | a handful of values; the natural way to select a stream |
| `level` | label | ≤ 5 values; "show me errors" is the most common query |
| `method`, `path`, `status` | **structured metadata** | filterable (`{service="app"} \| status="500"`) but not indexed; `path × status × method` would multiply streams |
| request duration, client IP, message | log line only | unbounded – never a label |

Loki **retention:** `retention_period: 168h` (7 days) enforced by the compactor.

### Dashboards (provisioned from `monitoring/grafana/`)
Data sources and dashboards are files loaded at startup; the UI cannot edit them
(`allowUiUpdates: false`).

* **Application – Overview:** request rate, 5xx error rate, p50/p95/p99 latency,
  in-flight requests, log volume by level, and **Loki error/warning logs right under
  the metrics**.
* **Host – Node Exporter:** CPU by mode, load, memory, disk usage per mountpoint, disk I/O, network.
* **Containers – cAdvisor:** CPU per container and vs. CPU limit, memory working set,
  **memory as a fraction of the configured limit**, network, plus container logs (variable `$container`).

| Application | Host | Containers |
|---|---|---|
| ![app](docs/screenshots/dashboard-application.png) | ![host](docs/screenshots/dashboard-host.png) | ![containers](docs/screenshots/dashboard-containers.png) |

### Alerting rules (`monitoring/prometheus/alerts.yml`)

| Alert | Condition | `for` | Reasoning |
|---|---|---|---|
| **AppInstanceDown** | `up{job="app"} == 0` | 1m | 4 failed scrapes. Long enough to ignore a restart or one lost scrape, short enough that a real outage pages within ~1–2 min. |
| **AppHighErrorRate** | 5xx ratio > 5 % **and** > 0.1 req/s | 5m | 5 % is well above normal noise for a simple API and a common SLO alert line. The traffic floor stops 1 error out of 3 requests from paging at night. 5 minutes filters out short blips. |
| **AppHighLatencyP95** | p95 > 500 ms | 10m | The service normally answers in a few ms, so 500 ms means real degradation. It is a warning, not a page, so a longer window is fine. |
| **HostDiskUsageHigh** | filesystem > 80 % | 10m | 80 % leaves time to act before disk-full breaks Docker, Prometheus and Loki. Disk fills slowly, so 10 minutes avoids noise from temporary files. |
| **HostHighCpuUsage** | CPU > 90 % | 15m | Short CPU spikes are normal (builds, compaction). Only sustained saturation matters. |
| **ContainerMemoryNearLimit** | working set > 90 % of limit | 5m | Above 90 % an OOM kill is close. 5 minutes ignores GC/caching spikes. Only containers with a limit are evaluated. |

The rules show in Prometheus (*Alerts*) and Grafana (*Alerting → Alert rules*,
data-source managed). Routing to Slack/Discord through Alertmanager is listed
under improvements.

### Hygiene and security
* Grafana admin user/password come from `.env` (`${VAR:?}` makes compose refuse to start without them).
* **Only Grafana (3000) and the app (8080) publish ports.** The other components sit on the
  `observability` network, which is `internal: true` (no published ports, no outbound route).
* All images are pinned to exact versions.
* **Host access granted:**

| Component | Mount / privilege | Why |
|---|---|---|
| Node Exporter | `/:/host:ro,rslave`, `pid: host`, read-only container, `cap_drop: ALL` | reads host `/proc`, `/sys` and filesystems for host metrics; read-only, no capabilities |
| cAdvisor | `privileged: true`, `/dev/kmsg`, `/`, `/var/run`, `/sys`, `/var/lib/docker`, `/dev/disk` (all read-only) | needs every container's cgroup stats and Docker metadata; cAdvisor does not work fully without privileged mode. Mitigation: no published port, internal network only, heavy collectors disabled |
| Alloy | `/var/run/docker.sock:ro` | Docker service discovery and log tailing. The socket is still powerful even when mounted read-only; on a real host I'd put a docker-socket-proxy allowing only `GET /containers` in front of it |

### Walkthrough: "An error spike appears on the Application dashboard – how do you find the cause?"

Try it: `make errors` (calls `/debug/error` for 60 s).

1. **Scope it (Application dashboard, top row):** the *Error rate* stat turns red;
   *Error rate by path* shows **which route** fails, and *Request rate by path & status*
   shows whether it is 500s or 4xx and whether traffic changed at the same time (a bad
   deploy vs. a load spike).
2. **Check latency:** if p95/p99 rose with the errors, suspect a slow dependency or
   saturation; if latency is flat, it is more likely a code or config bug.
3. **Read the logs in the same view:** the *Log volume by level* panel shows the error
   spike, and the *App error & warning logs* panel below it lists the matching lines
   (`{service="app", level="error"}`). Expand a line to see `path`, `status` and any
   `exc` stack trace. Narrow down with
   `{service="app"} | status="500" | path="/debug/error"` or `| json | duration_ms > 500`.
4. **Rule out infrastructure:** on *Containers* check whether the app restarted, hit its
   CPU limit or is near 100 % of its memory limit (OOM kills look like errors plus
   restarts); on *Host* check disk, memory and CPU saturation.
5. **Correlate with change:** compare the spike start with the latest deploy (the
   `version` field in every log line and `app_info{version}`). If a release caused it,
   roll back (`deploy-app.sh --rollback` / `kubectl rollout undo`) and then fix forward.

---

## Step 6 – Linux automation (`system_health.sh`)

```bash
./scripts/system_health.sh --help
./scripts/system_health.sh                               # human-readable report
./scripts/system_health.sh --json                        # one JSON line
./scripts/system_health.sh --disk 80 --cpu 90 --mem 85   # warning thresholds
./scripts/system_health.sh --disk-crit 95 -q             # only print [WARNING]/[CRITICAL]
echo $?                                                  # 0 healthy · 1 warning · 2 critical · 3 usage error
```

* Collects CPU % (two `/proc/stat` samples), memory % (`MemAvailable`), every real
  mounted filesystem, load average and the top 5 processes by memory.
* Appends a timestamped entry (text or JSON) to `health_log.txt` (`--log-file`).
* **Log rotation:** when the log exceeds `--max-size` KB (default 1024) it is rotated to
  `.1 … .N` (`--keep`, default 5).
* `set -euo pipefail`, input validation, `--help`, `--version`. No dependencies beyond
  coreutils/procps/awk.
* Optional: `HEALTH_WEBHOOK_URL` posts warnings to Slack/Discord.

**Schedule every 5 minutes (systemd, preferred):**

```bash
sudo install -m 0755 scripts/system_health.sh /usr/local/bin/system_health.sh
sudo install -m 0644 scripts/systemd/system-health.{service,timer} /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable --now system-health.timer
systemctl list-timers system-health.timer
```

The service sets `SuccessExitStatus=1 2`, so warnings don't mark the unit as
failed, and it is sandboxed (`ProtectSystem=strict`, `NoNewPrivileges`).
**Cron alternative:** `scripts/cron/system-health.cron` → `/etc/cron.d/`.

---

## Architecture

```mermaid
flowchart TB
  dev[Developer] -->|feature branch + PR| gh[GitHub]

  subgraph CI["CI – ci.yml (every PR and every main push)"]
    lint[ruff · pytest + coverage]
    ilint[hadolint · shellcheck · terraform validate · kubeconform]
    scan[docker build → Trivy<br/>fail on CRITICAL]
  end
  gh --> CI

  subgraph CD["CD – cd.yml (push to main)"]
    build[buildx amd64+arm64<br/>gha cache, SBOM, provenance]
    sign[cosign keyless sign]
  end
  CI -->|green| build --> ecr[(Amazon ECR<br/>immutable tags: sha + semver)]
  build --> sign

  subgraph AWS["AWS (Terraform)"]
    direction TB
    ssm[SSM Run Command]
    ec2[EC2 AL2023<br/>Docker · deploy-app.sh]
    cw[(CloudWatch Logs)]
  end
  CD -->|OIDC role| ssm --> ec2
  ec2 -->|pull via instance role| ecr
  ec2 -->|awslogs driver| cw
  ec2 -->|/health smoke test → rollback on failure| CD

  subgraph K8S["Local Kubernetes – kind"]
    ing[ingress-nginx :8081] --> svc[Service] --> pods[Deployment ×2–6<br/>HPA · PDB]
  end
  dev -->|docker build + kind load + kubectl apply -k| K8S

  subgraph OBS["Observability – docker compose --profile monitoring"]
    appc[app] -->|/metrics| prom[Prometheus]
    nodee[Node Exporter] --> prom
    cadv[cAdvisor] --> prom
    appc -->|stdout JSON| alloy[Alloy] --> loki[Loki]
    prom --> graf[Grafana]
    loki --> graf
  end
```

---

## Design decisions

* **FastAPI + uvicorn:** small and async, Prometheus support through
  `prometheus_client`, and uvicorn already handles SIGTERM draining correctly.
* **Distroless vs Alpine:** distroless has no shell or package manager, so a smaller
  attack surface and fewer CVEs, and it keeps glibc, so manylinux wheels work (on Alpine
  `pydantic-core` must be built from source or use musl wheels). Trade-off: no `sh` for
  debugging. Use `kubectl debug` with an ephemeral container instead. Health checks use
  the Python interpreter, and `preStop` uses the native `sleep` action.
* **EC2 vs ECS vs EKS:** the task asks for a single deployment target. One EC2 instance
  with Docker is the cheapest (Free Tier) and the most transparent. ECS Fargate would be my
  production choice for one service (managed rollouts, ALB integration, no hosts to patch).
  EKS is worth its ~$73/month control-plane fee once there are many services or a platform
  team. All three use the same image.
* **SSM instead of SSH for deploys:** no inbound port 22, no SSH keys to rotate,
  IAM-scoped to one instance, and every command is audited in CloudTrail.
* **Tagging:** `<git-sha>` (traceability) + `MAJOR.MINOR.<run>` semver (readable and
  ordered); immutable ECR tags; never `latest`.
* **Secrets:** OIDC everywhere in CI (no stored cloud credentials); Grafana credentials in
  a git-ignored `.env`; the Kubernetes Secret is generated at deploy time; on AWS the
  instance role is the only credential.
* **Log labels:** only bounded fields are labels; request attributes are structured
  metadata (details above).
* **Compose profiles** instead of a second file: one source of truth, and
  `docker compose up` still starts only the app.
* **Kustomize** instead of Helm for the base manifests: plain YAML that is easy to review.
  Overlays or a Helm chart would be the next step for multiple environments.

## Deployment & rollback strategy

1. Work on a feature branch → PR → `ci.yml` must be green (lint, tests, coverage,
   IaC/K8s validation, CRITICAL-free image) → review → squash-merge.
2. Merge to `main` → the same CI runs again → the image is scanned, built for both
   architectures, pushed with immutable tags and signed.
3. **Staging** deploys automatically. On the host, `deploy-app.sh` pulls the image first
   (a failed pull changes nothing), stops the old container gracefully, starts the new one
   and smoke-tests `/health`. If that fails it **restores the previous container**
   automatically. The workflow then smoke-tests from the internet and checks the served
   `version`; on failure it runs `deploy-app.sh --rollback`.
4. **Production** runs the same job behind a protected GitHub environment (required
   reviewers), promoting the **same image** that passed staging.
5. **Manual rollback:** re-run the CD workflow of an older commit (tags are immutable, and
   a re-run skips the build), run `deploy-app.sh --rollback` via SSM, or on Kubernetes
   `kubectl rollout undo deployment/devops-task-app [--to-revision=N]`.

*Limitation:* a single EC2 instance has a few seconds of downtime while the
container is swapped (one host port). Zero-downtime on AWS needs two instances
behind an ALB (blue/green or rolling with deregistration delay) or ECS. The
Kubernetes deployment already shows the zero-downtime pattern.

## Security considerations

* **Secrets:** none in git (`.gitignore` covers `.env`, state, keys). CI uses GitHub OIDC
  with short-lived credentials whose trust is scoped to a branch or environment. Grafana
  credentials come from env vars. The K8s Secret is created out-of-band; on EKS it would
  come from Secrets Manager via External Secrets.
* **Image security:** distroless, non-root UID 65532, read-only root FS, all capabilities
  dropped, `no-new-privileges`. Trivy blocks fixable CRITICAL CVEs and reports HIGH to the
  Security tab. ECR scan-on-push gives a second opinion. Images ship with SBOM, provenance
  and a cosign signature. Dependabot covers pip, Docker, Actions and Terraform.
* **CI supply chain:** a known-safe Trivy version is pinned (see note above). Workflows
  run with least-privilege `permissions:`, and the deploy input is validated before it
  reaches a shell on the host.
* **IAM:** separate roles for CI push (one repo), per-environment deploy (one instance,
  one SSM document) and runtime (pull one repo, write one log group). No static keys.
  IMDSv2 is required with hop limit 1, so containers cannot steal instance credentials.
* **Network exposure:** the AWS security group allows only the app port in and 443 out;
  no SSH. Locally only the app and Grafana publish ports, and the monitoring components
  sit on an internal network. In Kubernetes, Pod Security Admission `restricted` is
  enforced and the ServiceAccount token is not mounted.
* **Data:** EBS and the state bucket are encrypted, the state bucket is versioned,
  TLS-only and blocks public access.

## Rough monthly AWS cost estimate

On-demand list prices in ap-southeast-1 (Singapore), approximate, excluding Free
Tier credits and tax. Check with the AWS Pricing Calculator before relying on them.

| Item | Minimal (this repo, 1 instance) | Production-like (2 × AZ + ALB) |
|---|---|---|
| EC2 | t3.small ≈ $19 | 2 × t3.small ≈ $38 |
| EBS gp3 | 16 GB ≈ $2 | 2 × 16 GB ≈ $4 |
| Public IPv4 | ≈ $4 | (instances private) $0 |
| Application Load Balancer | – | ≈ $20–25 |
| CloudWatch Logs (≈5 GB ingest + storage) | ≈ $4 | ≈ $8 |
| ECR (≈2 GB) | ≈ $0.2 | ≈ $0.2 |
| Data transfer out (≈20 GB) | ≈ $2.5 | ≈ $2.5 |
| S3 state, SSM, IAM | < $1 | < $1 |
| NAT Gateway (private subnets) | – | ≈ $40 (or VPC endpoints) |
| **Total** | **≈ $30 / month** | **≈ $115–120 / month** |

On EKS, add ≈ $73/month for the control plane plus worker nodes. Savings Plans or
Graviton (`t4g`, and the image is already arm64) would cut compute by roughly 20–40 %.

## What I would improve with more time

* Alertmanager with Slack/Discord routing, inhibition and runbook links. Grafana
  alerting as code for log-based alerts.
* Blue/green on AWS: two instances behind an ALB (or ECS with deployment circuit breaker)
  for true zero-downtime and automatic rollback on ALB health checks.
* Pin every GitHub Action and base image to a commit SHA or digest, enforce cosign
  verification at deploy time (Kyverno on K8s, `cosign verify` in `deploy-app.sh`).
* Helm chart with staging/production values, and kube-prometheus-stack + Loki on the kind
  cluster, managed by Argo CD.
* OpenTelemetry tracing with Grafana Tempo, with exemplars linking latency spikes to traces.
* tflint/checkov/trivy-config for IaC, plus Terratest or `terraform test`.
* A docker-socket-proxy for Alloy, and NetworkPolicies on the cluster.
* Separate `/livez` and `/readyz` endpoints with a dependency-aware readiness check.
* Ansible playbook for host hardening (CIS basics, unattended upgrades) and health-script rollout.

## Use of AI tools

`TODO – write this in your own words.` For example: *I used Claude (Anthropic) as an
assistant to scaffold files and review configuration. I ran and checked every
component myself (tests, compose stack, kind demo, Terraform plan/apply, CI runs),
adjusted it where needed, and can explain every decision in this repository.*
