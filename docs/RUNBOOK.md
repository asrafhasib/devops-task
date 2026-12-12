# Runbook – Windows + WSL2 + Docker Desktop + kind

A step-by-step guide to running and demonstrating every part of this repository
from a Windows machine. All commands except Part 0 run **inside the WSL2 Ubuntu
shell**.

---

## Part 0 – One-time Windows setup

1. **WSL2 + Ubuntu** (PowerShell as Administrator):
   ```powershell
   wsl --install -d Ubuntu-24.04
   wsl --set-default-version 2
   ```
   Reboot if asked, open "Ubuntu 24.04" and create your Linux user.

2. **Docker Desktop** (latest):
   * Settings → General → **Use the WSL 2 based engine** ✔
   * Settings → Resources → WSL integration → **Enable integration with Ubuntu-24.04** ✔
   * Apply & restart.

3. **Give WSL enough memory** for kind (3 nodes) and the monitoring stack. Create
   `C:\Users\<you>\.wslconfig`:
   ```ini
   [wsl2]
   memory=8GB
   processors=4
   swap=4GB
   ```
   Then in PowerShell: `wsl --shutdown` and restart Docker Desktop.

---

## Part 1 – Tools inside WSL (Ubuntu)

```bash
sudo apt-get update
sudo apt-get install -y make git curl jq unzip python3 python3-venv python3-pip shellcheck

# Check that Docker Desktop is reachable from WSL
docker version && docker compose version

# kind - check https://github.com/kubernetes-sigs/kind/releases for the latest version
KIND_VERSION=v0.30.0
curl -Lo ./kind "https://kind.sigs.k8s.io/dl/${KIND_VERSION}/kind-linux-amd64"
chmod +x kind && sudo mv kind /usr/local/bin/kind && kind version

# kubectl (latest stable)
curl -LO "https://dl.k8s.io/release/$(curl -Ls https://dl.k8s.io/release/stable.txt)/bin/linux/amd64/kubectl"
sudo install -m 0755 kubectl /usr/local/bin/kubectl && rm kubectl && kubectl version --client

# Terraform (HashiCorp apt repo)
wget -O- https://apt.releases.hashicorp.com/gpg | sudo gpg --dearmor -o /usr/share/keyrings/hashicorp-archive-keyring.gpg
echo "deb [signed-by=/usr/share/keyrings/hashicorp-archive-keyring.gpg] https://apt.releases.hashicorp.com $(lsb_release -cs) main" \
  | sudo tee /etc/apt/sources.list.d/hashicorp.list
sudo apt-get update && sudo apt-get install -y terraform && terraform version

# AWS CLI v2
curl -s "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" -o awscliv2.zip
unzip -q awscliv2.zip && sudo ./aws/install && rm -rf aws awscliv2.zip && aws --version
```

> **Keep the repo in the Linux filesystem** (`~/devops-task`), **not** under
> `/mnt/c/...`. Bind mounts (Prometheus/Grafana configs) and builds are much
> faster there, and file permissions behave correctly.

---

## Part 2 – Unit tests and lint

```bash
cd ~/devops-task
python3 -m venv .venv && source .venv/bin/activate
pip install -r requirements-dev.txt
ruff check . && ruff format --check .
pytest                                  # 8 passed, coverage ~97 %
shellcheck --severity=style scripts/*.sh
terraform fmt -recursive terraform      # formats Terraform; commit any change
```

---

## Part 3 – Docker image and compose

```bash
make build                              # prints "Image size: ..." -> put it in README (Step 1)
docker image ls devops-task-app
docker inspect devops-task-app:1.0.0 --format '{{.Config.User}} {{json .Config.Labels}}'

cp .env.example .env && nano .env       # set a real GRAFANA_ADMIN_PASSWORD
docker compose up -d --build            # app only
curl -s localhost:8080/ ; echo
docker compose ps                       # STATUS should become "healthy"
docker compose logs app | tail          # JSON lines

# graceful shutdown proof
docker compose stop app && docker compose logs app | tail -n 4
```

---

## Part 4 – Observability stack + screenshots

```bash
docker compose --profile monitoring up -d --build
docker compose --profile monitoring ps
```

Open http://localhost:3000 in your Windows browser (Docker Desktop forwards
ports to Windows), log in, then open **Dashboards → DevOps Task**.

Generate data, then take the screenshots:

```bash
make traffic            # 60 s of normal traffic (run it in a second terminal)
make errors             # 60 s error spike for the walkthrough + alert demo
```

Save these into `docs/screenshots/` (names used by the README):

| File | What to capture |
|---|---|
| `dashboard-application.png` | Application dashboard during `make errors` (error spike + logs panel) |
| `dashboard-host.png` | Host dashboard |
| `dashboard-containers.png` | Containers dashboard (memory vs limit) |
| `alerts.png` (optional) | Grafana → Alerting → Alert rules, with AppHighErrorRate pending/firing |

Checks:

* Prometheus targets (it is not exposed on the host by design):
  `docker compose exec grafana wget -qO- http://prometheus:9090/api/v1/targets | jq '.data.activeTargets[] | {job: .labels.job, health}'`
* Loki: Grafana → Explore → Loki → `{service="app", level="error"}`.
* Only 3000 and 8080 are published: `docker compose --profile monitoring ps --format '{{.Name}} {{.Ports}}'`.

**Docker Desktop on WSL2:** cAdvisor and Node Exporter see the Docker
Desktop VM, not Windows itself. That is expected; on a Linux server they see the
real host. If cAdvisor shows no per-container series, run
`docker compose --profile monitoring logs cadvisor` and confirm Docker Desktop
uses the WSL 2 engine.

---

## Part 5 – Kubernetes on kind

```bash
./scripts/kind-up.sh
```

This creates the cluster `devops-task` (1 control-plane + 2 workers), installs
ingress-nginx and metrics-server, builds `devops-task-app:1.0.0`, loads it into
the nodes, creates the Secret and applies `k8s/`. At the end it curls the app.

```bash
kubectl -n devops-task get deploy,rs,pods,svc,ingress,hpa,pdb -o wide
curl -s http://localhost:8081/ ; echo          # also works from the Windows browser
kubectl -n devops-task describe deploy devops-task-app | sed -n '/Containers:/,/Volumes:/p'

# prove securityContext: read-only FS, non-root
POD=$(kubectl -n devops-task get pod -l app.kubernetes.io/name=devops-task-app -o name | head -1)
kubectl -n devops-task get "$POD" -o jsonpath='{.spec.containers[0].securityContext}{"\n"}'

# HPA (metrics appear about 60 s after metrics-server starts)
kubectl -n devops-task get hpa -w
```

### Rolling update + rollback demo (for README Step 4)

```bash
./scripts/k8s-rollout-demo.sh
cat docs/k8s-rollout-demo-output.txt           # paste the key parts into README
```

Look for `non-200 responses: 0` in both phases, `"version":"1.1.0"` after the
update and `"version":"1.0.0"` after the undo.

### Optional: watch the HPA scale

```bash
# run the load generator in "default": devops-task enforces the restricted
# Pod Security level, which a root busybox pod would violate
kubectl run load --rm -it --image=busybox:1.37 --restart=Never -- \
  /bin/sh -c 'while true; do wget -q -O- http://devops-task-app.devops-task.svc/ >/dev/null; done'
# in another terminal
kubectl -n devops-task get hpa,pods -w
```

Clean up: `make kind-down`.

### Troubleshooting

| Symptom | Fix |
|---|---|
| `ErrImageNeverPull` / `ErrImagePull` | the image was not loaded: `kind load docker-image devops-task-app:1.0.0 --name devops-task` |
| `curl localhost:8081` refused | ingress controller not ready yet: `kubectl -n ingress-nginx get pods`; port 8081 used by another app → change `hostPort` in `k8s/kind-config.yaml` and recreate the cluster |
| HPA shows `<unknown>` | wait 1–2 min; check `kubectl top pods -n devops-task` |
| Pods `CreateContainerConfigError` | Secret missing → re-run `./scripts/kind-up.sh` |
| `preStop.sleep` not supported | the node image is older than K8s 1.30: use kind ≥ 0.23 |

---

## Part 6 – Health script

```bash
./scripts/system_health.sh
./scripts/system_health.sh --json | jq .
./scripts/system_health.sh --disk 10 ; echo "exit=$?"      # force a warning (exit 1)
./scripts/system_health.sh --disk 5 --disk-crit 10 -q ; echo "exit=$?"   # critical (exit 2)
```

WSL2 Ubuntu 24.04 runs systemd by default, so you can test the timer:

```bash
sudo install -m 0755 scripts/system_health.sh /usr/local/bin/system_health.sh
sudo install -m 0644 scripts/systemd/system-health.{service,timer} /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable --now system-health.timer
systemctl list-timers system-health.timer
sudo systemctl start system-health.service && sudo tail -n 1 /var/log/system_health/health_log.txt
```

---

## Part 7 – GitHub repository, branches and PRs

1. Create an **empty public** repo `devops-task` on GitHub (no README).
2. Replace `CHANGE_ME` everywhere:
   `grep -rn CHANGE_ME --exclude-dir=.git .`
3. Create the commit history with your identity (the helper script that came with
   this repo creates one atomic commit per logical change on stacked feature branches):
   ```bash
   git config --global user.name  "Your Name"
   git config --global user.email "you@example.com"
   bash ../setup-git-history.sh          # run from inside ~/devops-task
   git remote add origin git@github.com:<you>/devops-task.git
   git push -u origin main
   git push origin --all
   ```
4. Open PRs **in this order**, each based on `main` after the previous one is merged:
   `feat/app` → `feat/health-script` → `feat/terraform` → `feat/k8s` →
   `feat/observability` → `feat/ci-cd` → `docs/readme`.
   Merge with **"Create a merge commit"** or **"Rebase and merge"**. Squash would
   make the following stacked branches conflict.
   From `feat/ci-cd` onwards, every PR runs the CI workflow, which is your evidence.

---

## Part 8 – AWS (Terraform + CD)

> Region default is `ap-southeast-1` (Singapore). Change it in the tfvars and
> backend files if you prefer another region.

```bash
aws configure sso    # or: aws configure  (your own admin user, used only on your laptop)
aws sts get-caller-identity

# 1. state bucket
cd terraform/bootstrap
terraform init
terraform apply -var="state_bucket_name=<you>-devops-task-tfstate"
#    -> put the bucket name into terraform/backend/{shared,staging,production}.hcl

# 2. shared: ECR + OIDC provider + CI push role
cd ../shared
terraform init -backend-config=../backend/shared.hcl
terraform apply -var="github_repository=<you>/devops-task"
# (set -var="create_github_oidc_provider=false" if your account already has the GitHub OIDC provider)
terraform output

# 3. staging environment
cd ..
terraform init -backend-config=backend/staging.hcl -reconfigure
terraform plan -var-file=envs/staging.tfvars -out=staging.tfplan | tee ../docs/terraform-plan-staging.txt
terraform apply staging.tfplan
terraform output
```

Take screenshots of the plan and apply output (`docs/screenshots/terraform-plan.png`,
`terraform-apply.png`).

**Configure GitHub** (Settings → Secrets and variables → Actions → *Variables*):

| Where | Name | Value |
|---|---|---|
| Repository variable | `AWS_REGION` | `ap-southeast-1` |
| Repository variable | `AWS_ACCOUNT_ID` | `aws sts get-caller-identity --query Account --output text` |
| Repository variable | `ECR_REPOSITORY` | `devops-task-app` |
| Repository variable | `AWS_CI_PUSH_ROLE_ARN` | shared output `ci_push_role_arn` |
| Environment `staging` (Settings → Environments → New) | `AWS_DEPLOY_ROLE_ARN` / `EC2_INSTANCE_ID` / `APP_URL` | staging outputs `deploy_role_arn` / `instance_id` / `app_url` |

Then push to `main` (or *Actions → CD → Run workflow*). Watch for: CI ✔ → push ✔ →
deploy-staging ✔. Open `APP_URL` in a browser. Screenshot the green run
(`docs/screenshots/cd-run.png`).

**Rollback demo on EC2 (optional):** push a commit that breaks `/health`, for
example by temporarily returning 500 there. CI fails at the container smoke test,
so nothing is deployed. To test the on-host rollback directly:

```bash
aws ssm start-session --target <instance-id>
sudo /usr/local/bin/deploy-app.sh --status
sudo /usr/local/bin/deploy-app.sh public.ecr.aws/docker/library/nginx:alpine   # no /health -> auto rollback
sudo /usr/local/bin/deploy-app.sh --status
```

CloudWatch logs: `aws logs tail /devops-task/staging/app --follow`.

**Destroy afterwards** (the task asks for this):

```bash
cd terraform && terraform destroy -var-file=envs/staging.tfvars
cd shared && terraform destroy -var="github_repository=<you>/devops-task"
# ECR repos with images: delete the images first, or empty the repo in the console
# the state bucket has prevent_destroy - delete it manually if you want it gone
```

---

## Final checklist before submitting

- [ ] `README.md`: image size, rollout demo output, screenshots, AI note, all `TODO`s
- [ ] `docs/screenshots/`: 3 dashboards, Terraform plan/apply, CD run
- [ ] No `.env`, `*.tfstate` or keys committed (`git ls-files | grep -E '\.env$|tfstate|pem'` prints nothing)
- [ ] PRs merged, CI green on the last PR, CD run evidence
- [ ] AWS resources destroyed
