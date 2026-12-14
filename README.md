# flask-devops-platform

End-to-end DevOps platform for a small Flask web service: **containerization → CI/CD → AWS infrastructure as code → Kubernetes → observability → operations scripting**.

- **App:** Flask 3.0 + Gunicorn, structured JSON logging, Prometheus metrics, graceful SIGTERM shutdown
- **Container:** multi-stage build on `python:3.12.7-alpine3.20` (pinned), non-root `uid 1000`, **111 MB** final image, `HEALTHCHECK`, OCI labels
- **CI/CD:** GitHub Actions — PR gates (lint / test / hadolint / shellcheck / trivy CRITICAL) + main pipeline (multi-arch build → ECR via OIDC → SSM deploy → smoke test → auto rollback)
- **Infra:** Terraform (EC2 + ECR + IAM OIDC + S3 remote state with `use_lockfile`)
- **Runtime:** Kubernetes (2 replicas, rolling update, HPA, probes, securityContext, ConfigMap + Secret)
- **Observability:** Prometheus + Grafana + Loki + Grafana Alloy + Node Exporter + cAdvisor, all provisioned as code
- **Ops:** `system_health.sh` with thresholds, JSON output, log rotation, shellcheck-clean, cron/systemd timer

---

## Table of Contents

1. [Quick Start](#quick-start)
2. [Architecture](#architecture)
3. [Repository Layout](#repository-layout)
4. [Application](#application)
5. [Docker Image](#docker-image)
6. [CI/CD](#cicd)
7. [Terraform (AWS IaC)](#terraform-aws-iac)
8. [Kubernetes](#kubernetes)
9. [Observability](#observability)
10. [Linux Automation](#linux-automation)
11. [Design Decisions](#design-decisions)
12. [Deployment & Rollback Strategy](#deployment--rollback-strategy)
13. [Security Considerations](#security-considerations)
14. [AWS Cost Estimate](#aws-cost-estimate)
15. [What I Would Improve With More Time](#what-i-would-improve-with-more-time)
16. [AI Tools Note](#ai-tools-note)

---

## Quick Start

### Prerequisites

- Docker Engine ≥ 24 + Docker Compose v2
- Git
- Optional: `kubectl` + `kind` (Kubernetes), `terraform` ≥ 1.7 (IaC), `shellcheck` (linting)

### 1. Run the app

```bash
cp .env.example .env          # edit values if you want a different Grafana password
docker compose up -d --build
```

App endpoints:

| Endpoint | Purpose |
|---|---|
| `GET http://localhost:8080/` | Service info + version |
| `GET http://localhost:8080/health` | Liveness / readiness |
| `GET http://localhost:8080/metrics` | Prometheus metrics |

```bash
curl http://localhost:8080/
# {"message":"Hello from DevOps Task!","status":"running","version":"1.0.0"}

curl http://localhost:8080/health
# {"status":"ok"}
```

### 2. Run the observability stack

```bash
docker compose -f docker-compose.monitoring.yml --env-file .env up -d
```

All six required components come up: **Prometheus, Grafana, Loki, Grafana Alloy, Node Exporter, cAdvisor** (+ Alertmanager).

### 3. Access Grafana

- URL: **http://localhost:3000**
- Login: `admin` / `$GF_SECURITY_ADMIN_PASSWORD` (default `changeme` from `.env.example` — **change before use**)

**Provisioned dashboards** (no manual setup needed):

| Dashboard | Location in Grafana |
|---|---|
| **Application** | Dashboards → DevOps → App |
| **Host** | Dashboards → DevOps → Host |
| **Containers** | Dashboards → DevOps → Containers |

Datasources (Prometheus + Loki) and dashboards are provisioned from files in `observability/grafana/`. Nothing is configured through the UI.

### 4. Run tests / lints / scripts

```bash
# Unit tests + coverage (52 tests, 98.08% coverage, 80% gate)
pytest app/tests/ --cov=app --cov-report=term-missing --cov-fail-under=80

# Python lint
ruff check app/

# Dockerfile + shell lints
hadolint Dockerfile
shellcheck scripts/system_health.sh

# System health script
bash scripts/system_health.sh --help
bash scripts/system_health.sh --disk 80 --cpu 90 --mem 85
bash scripts/system_health.sh --json
```

### 5. Kubernetes (local, kind)

```bash
kind create cluster --name devops-test
docker tag flask-devops-platform:local flask-devops-platform:v1
docker tag flask-devops-platform:local flask-devops-platform:v2
kind load docker-image flask-devops-platform:v1 --name devops-test
kind load docker-image flask-devops-platform:v2 --name devops-test

# Create the Secret out-of-band (never commit it)
kubectl -n devops-app create secret generic app-secret --from-literal=DEMO_TOKEN=change-me 2>/dev/null || true
kubectl apply -k k8s/base/

kubectl wait --for=condition=Available deployment/app -n devops-app --timeout=90s
kubectl get pods -n devops-app
```

**Port-forward (no Ingress in local cluster):**

```bash
kubectl port-forward -n devops-app svc/app 8081:80
curl http://localhost:8081/health
```

### 6. Terraform (AWS)

```bash
cd terraform/envs/prod
terraform init
terraform plan -var="github_repo=MdMusfikurRahmanSifar/flask-devops-platform"
terraform apply -auto-approve -var="github_repo=MdMusfikurRahmanSifar/flask-devops-platform"
# ... when done, destroy to avoid cost:
terraform destroy -auto-approve -var="github_repo=MdMusfikurRahmanSifar/flask-devops-platform"
```

State is stored in S3 with native S3 locking (`use_lockfile = true`).

---

## Architecture

```
┌────────────────────────────────────────────────────────────────────────────┐
│                          DEVELOPER WORKFLOW                                │
└────────────────────────────────────────────────────────────────────────────┘
   git push / PR
        │
        ▼
┌─────────────┐  ┌──────────────────────────────────────────────────────────┐
│  GitHub     │  │  PR workflow (pr.yml)                                    │
│  Repository │─▶│  • ruff lint       • pytest + coverage ≥80%              │
└─────────────┘  │  • hadolint        • shellcheck                          │
                 │  • build image     • Trivy scan (fail on CRITICAL)       │
                 └──────────────────────────────────────────────────────────┘
   merge to main
        │
        ▼
┌────────────────────────────────────────────────────────────────────────────┐
│  main workflow (main.yml)                                                  │
│  1. Test (pytest + coverage)                                               │
│  2. Build multi-arch (linux/amd64 + linux/arm64) with GHA layer cache      │
│     tag: sha-<7>  +  semver (git describe, or v0.0.<run_number>)           │
│  3. Push to ECR  (OIDC → GitHub Actions IAM role, no static keys)          │
│  4. Deploy to EC2 via AWS SSM Send-Command (no SSH, no open port 22)       │
│  5. Smoke test: GET http://<ec2-public>:8080/health                        │
│  6. On failure → automatically restore the previous image tag              │
└────────────────────────────────────────────────────────────────────────────┘
        │
        ▼
┌──────────────────────┐    ┌───────────────────────────────────────────────┐
│  AWS EC2 (t3.micro)  │    │  Observability (docker compose)               │
│  Ubuntu 22.04        │    │                                               │
│  docker.io + awscli  │    │  Prometheus ──scrape──▶ app, node-exporter,   │
│  container: app      │    │                         cadvisor               │
│  port 8080           │    │  Alloy ──docker SD──▶ Loki ──queries──┐        │
│  logs → CloudWatch   │    │                                       ▼       │
└──────────────────────┘    │                             Grafana (3000)    │
        ▲                   │                         provisioned dashboards│
        │                   │                                               │
  IAM role:                 │  All on internal `devops-monitoring` network; │
  • ECR read                │  only Grafana exposed to host.               │
  • SSM managed             └───────────────────────────────────────────────┘
  No static keys.
```

### Observability data flow

```
                        ┌────────────┐
                metrics │ Prometheus │ ◀── scrape /metrics   (host.docker.internal:8080)
                        └─────┬──────┘ ◀── scrape :9100      (node-exporter)
                              │        ◀── scrape :8080      (cadvisor)
                              ▼
   app logs ──┐         ┌─────────┐    ┌──────┐
   host logs ─┼──SD──▶  │  Alloy  │───▶│ Loki │
   all ctr ───┘         └─────────┘    └──────┘
                              │            │
                              ▼            ▼
                         ┌──────────────────┐
                         │ Grafana (3000)   │
                         │ provisioned      │
                         │ datasources +    │
                         │ 3 dashboards     │
                         └──────────────────┘
```

---

## Repository Layout

```
flask-devops-platform/
├── app/                                # Application code (Flask)
│   ├── main.py                         # Endpoints, app factory, graceful shutdown
│   ├── config.py                       # Env-driven configuration
│   ├── logging_config.py               # JSON structured logging
│   ├── metrics.py                      # Prometheus counters / histogram
│   ├── requirements.txt
│   └── tests/                          # 52 tests, 98.08% coverage
├── Dockerfile                          # Multi-stage Alpine, non-root, healthcheck
├── .dockerignore
├── docker-compose.yml                  # App (port 8080, limits, healthcheck)
├── docker-compose.monitoring.yml       # Prometheus/Grafana/Loki/Alloy/NE/cAdvisor/AM
├── .github/workflows/
│   ├── pr.yml                          # lint + test + hadolint + shellcheck + trivy
│   └── main.yml                        # test + multi-arch build + ECR push + SSM deploy + rollback
├── terraform/envs/prod/
│   ├── backend.tf                      # S3 remote state + use_lockfile
│   ├── main.tf                         # EC2, ECR, IAM OIDC, SG, user_data
│   └── variables.tf
├── k8s/base/
│   ├── namespace.yaml
│   ├── configmap.yaml
│   ├── secret.example.yaml             # template only (never commit real secrets)
│   ├── deployment.yaml                 # 2 replicas, rolling update, probes, securityContext
│   ├── service.yaml
│   ├── hpa.yaml
│   └── kustomization.yaml
├── observability/
│   ├── prometheus/{prometheus.yaml,rules.yaml}
│   ├── loki/loki-config.yaml
│   ├── alloy/config.alloy
│   ├── alertmanager/alertmanager.yaml
│   └── grafana/{provisioning/,dashboards/{app,host,containers}.json}
├── scripts/
│   ├── system_health.sh
│   ├── system_health.service
│   └── system_health.timer
└── docs/screenshots/                   # Grafana dashboard screenshots
```

---

## Application

### Endpoints

| Endpoint | Response |
|---|---|
| `GET /` | `{"message":"Hello from DevOps Task!","status":"running","version":"1.0.0"}` |
| `GET /health` | `{"status":"ok"}` — used by Docker/K8s liveness + readiness probes |
| `GET /metrics` | Prometheus exposition format (`http_requests_total`, `http_request_errors_total`, `http_request_duration_seconds` histogram) |

### Configuration (env vars)

| Variable | Default | Purpose |
|---|---|---|
| `PORT` | `8080` | Bind port |
| `LOG_LEVEL` | `INFO` | JSON log level |
| `ENV_NAME` | `local` | Added to log records / scrape labels |
| `APP_VERSION` | `1.0.0` | Returned by `/` |

### Behaviour

- **Structured JSON logs** on stdout — includes `timestamp`, `level`, `message`, `path`, `request_id`. Alloy parses this and promotes `level` to a Loki label (low cardinality).
- **Graceful shutdown** — Gunicorn `--graceful-timeout 10`; SIGTERM drains in-flight requests.
- **Tests** — 52 tests, 98.08% line coverage. CI enforces `--cov-fail-under=80`.

---

## Docker Image

### Build

```bash
docker build --network=host -t flask-devops-platform:local .
```

> `--network=host` is only needed in GitHub Codespaces (nested Docker MTU). On a standard host, drop the flag.

### Characteristics

| Property | Value |
|---|---|
| Base image | `python:3.12.7-alpine3.20` (pinned) |
| Build | multi-stage: builder installs deps into `/install`, runtime copies only `/install` |
| User | non-root `appuser` (uid 1000) — matches K8s `runAsUser: 1000` |
| Healthcheck | `python urllib` on `/health` (no `curl` needed on Alpine) |
| OCI labels | title / description / version / source / licenses |
| Final size | **111 MB** |

### Docker Compose (app)

| Requirement | Value |
|---|---|
| Port | `8080:8080` |
| Healthcheck | python urllib `/health` (30s interval, 15s start period) |
| Restart | `unless-stopped` |
| Resource limits | `deploy.resources.limits: cpu 0.50, memory 256M` (reservations 0.10 / 128M) |
| Log rotation (local) | json-file 10 MB × 3 files |
| Log driver (EC2 via CI) | `awslogs` → CloudWatch `/flask-devops/app` (30-day retention) |

---

## CI/CD

### Workflows

**`.github/workflows/pr.yml`** (on pull_request to `main`):

| Job | What it does |
|---|---|
| `lint-python` | `ruff check app/` |
| `test` | `pytest app/tests/ --cov=app --cov-fail-under=80` |
| `lint-dockerfile` | hadolint with `.hadolint.yaml` |
| `lint-shell` | shellcheck on `scripts/system_health.sh` |
| `build-and-scan` | Build image → Trivy scan, `exit-code: 1`, `severity: CRITICAL` → **pipeline fails on CRITICAL** |

**`.github/workflows/main.yml`** (on push to `main` or tags `v*`):

1. **Test** — pytest + coverage gate
2. **Build + push** — multi-arch (`linux/amd64,linux/arm64`) with GHA cache (`type=gha, mode=max`)
   - Tags: `sha-<7>` and semantic version (`git describe --tags`, falling back to `v0.0.<run_number>`). Never rely on `latest` alone.
   - Registry: Amazon ECR (via GitHub OIDC — no static AWS keys)
3. **Deploy to EC2** — via AWS Systems Manager `Send-Command` (`AWS-RunShellScript`):
   - Captures the currently running image (`docker inspect --format '{{.Config.Image}}' app`)
   - Logs into ECR, `docker pull` new tag, recreates the container
   - Smoke test: polls `GET http://<ec2-public-ip>:8080/health` for 60s
   - **Rollback on failure:** `if: failure()` — re-runs the previous image tag

### Required GitHub configuration

| Name | Type | Purpose |
|---|---|---|
| `AWS_ROLE_ARN` | secret | IAM role ARN for GitHub OIDC (`terraform output github_actions_role_arn`) |
| `AWS_ACCOUNT_ID` | secret | Used to build ECR image URI in the deploy step |
| `AWS_REGION` | variable | Default `ap-south-1` |
| `ECR_REPO` | variable | Default `flask-devops-platform` |
| `EC2_INSTANCE_ID` | variable | Target instance ID (`terraform output ec2_instance_id`) |
| `AWS_ENABLED` | variable | `true` to enable build+push to ECR (else just local tag) |
| `DEPLOY_ENABLED` | variable | `true` to enable SSM deploy job |

**No secrets are hardcoded.** All AWS access is via OIDC → short-lived STS credentials.

---

## Terraform (AWS IaC)

### What it provisions (ap-south-1)

| Resource | Details |
|---|---|
| `aws_security_group.app_sg` | ingress 8080/tcp from `0.0.0.0/0`, egress all |
| `aws_ecr_repository.app_repo` | `flask-devops-platform`, mutable tags |
| `aws_iam_role.ec2_role` + instance profile | `AmazonEC2ContainerRegistryReadOnly` + `AmazonSSMManagedInstanceCore` |
| `aws_iam_openid_connect_provider.github` | GitHub Actions OIDC provider |
| `aws_iam_role.github_actions` | trusted for `repo:*flask-devops-platform*`, attached: ECR PowerUser, SSM FullAccess, EC2 ReadOnly |
| `aws_instance.app_server` | t3.micro, Ubuntu 22.04 (Canonical AMI), `user_data` installs `docker.io` + `awscli` |
| `aws_cloudwatch_log_group.app` | `/flask-devops/app`, retention 30 days; Docker daemon uses `awslogs` driver |
| **S3 remote state** | bucket `flask-devops-tfstate-050752609622`, key `prod/terraform.tfstate`, `encrypt = true`, `use_lockfile = true` |

### Deployment evidence

The full CI/CD pipeline ran successfully against the provisioned EC2 instance before resources were destroyed per task instructions. Evidence - GitHub Actions run for commit 2cdab1e:

![GitHub Actions deploy run](docs/screenshots/gh-actions-deploy.png)

Job graph: test pass, build-push pass, ECR push pass, SSM deploy pass, smoke test pass.

terraform validate on the current code:

    Success! The configuration is valid.

### CI state after AWS teardown

All AWS resources were destroyed after testing per the task instructions. Pushes after teardown (runs 7-11) fail at the AWS steps - the OIDC role, ECR repo, and EC2 instance no longer exist. Expected, not a bug.

To keep the pipeline validating code after teardown, repo variables AWS_ENABLED=false and DEPLOY_ENABLED=false were set. Subsequent main runs execute test + build (no push, no deploy) and pass green. Last full-deploy green run: run 6 (2cdab1e).

### Outputs

- `ec2_public_ip` — for the CI smoke test
- `ec2_instance_id` — for the CI SSM deploy
- `github_actions_role_arn` — for `AWS_ROLE_ARN` secret

### Staging vs production

The `backend.tf` key is `prod/terraform.tfstate` and the region/instance type are hardcoded for the demo. Extending to staging is done either by:

- A second directory `terraform/envs/staging/` (copy `main.tf`, change the S3 key to `staging/terraform.tfstate`), **or**
- Converting the hardcoded values (`instance_type`, `sg` CIDRs, `name` prefixes) into `variables.tf` with per-env `*.tfvars` files.

---

## Kubernetes

### Manifests (`k8s/base/`)

| File | Purpose |
|---|---|
| `namespace.yaml` | `devops-app` |
| `configmap.yaml` | `PORT=8080`, `LOG_LEVEL=INFO`, `ENV_NAME=kubernetes-local`, `APP_VERSION=1.0.0` |
| `secret.example.yaml` | **template only** — real Secret created with `kubectl -n devops-app create secret generic app-secret --from-literal=DEMO_TOKEN=...` (never committed) |
| `deployment.yaml` | 2 replicas, `RollingUpdate` (`maxSurge: 1`, `maxUnavailable: 0`), liveness + readiness on `/health`, CPU/mem requests + limits, `securityContext` (`runAsNonRoot: true`, `runAsUser: 1000`, `readOnlyRootFilesystem: true`, `capabilities.drop: [ALL]`, `seccompProfile: RuntimeDefault`), `/tmp` emptyDir volume |
| `service.yaml` | ClusterIP `:80 → :8080` |
| `hpa.yaml` | CPU utilization 70%, `minReplicas: 2`, `maxReplicas: 5` |
| `kustomization.yaml` | composes the above |

### No Ingress manifest — port-forward alternative

For local kind clusters, port-forward is sufficient and avoids ingress-controller overhead:

```bash
kubectl port-forward -n devops-app svc/app 8081:80
curl http://localhost:8081/health
```

An Ingress manifest is listed under *What I'd Improve* — on EKS it would be fronted by the AWS Load Balancer Controller.

### Zero-downtime rolling update + rollback (verified on kind)

```bash
# Initial state
$ kubectl get pods -n devops-app -o wide
NAME                   READY   STATUS    RESTARTS   AGE   IP           NODE
app-547c75447c-2njdj   1/1     Running   0          14s   10.244.0.5   devops-test-control-plane
app-547c75447c-xfn47   1/1     Running   0          14s   10.244.0.4   devops-test-control-plane

# Rolling update to v2 (maxUnavailable: 0 -> zero downtime)
$ kubectl set image deployment/app app=flask-devops-platform:v2 -n devops-app
deployment.apps/app image updated
$ kubectl rollout status deployment/app -n devops-app --timeout=60s
deployment "app" successfully rolled out
$ kubectl get pods -n devops-app -o wide
NAME                   READY   STATUS        RESTARTS   AGE   IP           NODE
app-547c75447c-2njdj   0/1     Terminating   0          36s   <none>       devops-test-control-plane
app-547c75447c-xfn47   1/1     Terminating   0          36s   10.244.0.4   devops-test-control-plane
app-55bb46c9f8-222rx   1/1     Running       0          12s   10.244.0.8   devops-test-control-plane
app-55bb46c9f8-48xrw   1/1     Running       0          22s   10.244.0.7   devops-test-control-plane

# Rollback to previous revision
$ kubectl rollout undo deployment/app -n devops-app
deployment.apps/app rolled back
$ kubectl rollout status deployment/app -n devops-app --timeout=60s
deployment "app" successfully rolled out
$ kubectl get pods -n devops-app -o wide
NAME                   READY   STATUS        RESTARTS   AGE   IP            NODE
app-547c75447c-hsvc7   1/1     Running       0          11s   10.244.0.10   devops-test-control-plane
app-547c75447c-wkhjx   1/1     Running       0          21s   10.244.0.9    devops-test-control-plane
app-55bb46c9f8-48xrw   1/1     Terminating   0          43s   10.244.0.7    devops-test-control-plane

# Rollout history
$ kubectl rollout history deployment/app -n devops-app
REVISION  CHANGE-CAUSE
2         <none>
3         <none>
```

Observations: `maxUnavailable: 0` meant old pods stayed `Running` until both new pods were `Ready` (probes confirmed via `/health`). The `undo` created a new revision (`3`) that restores the previous template. (Change-cause is `<none>` because `kubectl set image` does not record one by default.)

### Scaling behaviour

HPA target is 70% CPU with `minReplicas: 2`, `maxReplicas: 5`. Combined with `maxUnavailable: 0`, both scale-up and rolling deploys keep the Service endpoint list populated.

### How this changes on EKS (production)

| Concern | Local (kind) | EKS production |
|---|---|---|
| Ingress | `kubectl port-forward` | AWS Load Balancer Controller + ALB Ingress |
| Secrets | `kubectl create secret` | External Secrets Operator → AWS Secrets Manager / SSM Parameter Store, OR EKS Pod Identity + CSI driver |
| Node scaling | none (single node) | Karpenter or Cluster Autoscaler; managed node groups |
| Pod AWS permissions | IAM roles on EC2 | IRSA (IAM Roles for Service Accounts) — pods get scoped role, not node role |
| Metrics | Prometheus on compose | Amazon Managed Prometheus (AMP) or kube-prometheus-stack |
| Logs | Alloy → Loki | Fluent Bit → CloudWatch Logs (with retention) or Loki on EBS |
| Registry auth | `kind load` | ECR via IRSA — no pull secret needed |
| Cluster auth | kubeconfig from kind | EKS OIDC + aws-auth ConfigMap / EKS Access Entries |

---

## Observability

All six required components are up in `docker-compose.monitoring.yml`. **Only Grafana is exposed to the host** (port 3000). Everything else communicates over the internal `devops-monitoring` network.

### Components

| Component | Image (pinned) | Role |
|---|---|---|
| **Prometheus** | `prom/prometheus:v2.51.2` | Scrape app `/metrics`, node-exporter, cadvisor; evaluate alert rules |
| **Grafana** | `grafana/grafana:10.4.2` | UI + provisioned datasources / 3 dashboards |
| **Loki** | `grafana/loki:2.9.6` | Log storage |
| **Grafana Alloy** | `grafana/alloy:v1.0.0` | Docker service discovery → parse JSON → ship to Loki |
| **Node Exporter** | `prom/node-exporter:v1.7.0` | Host CPU / memory / disk / network |
| **cAdvisor** | `gcr.io/cadvisor/cadvisor:v0.47.2` | Per-container CPU / memory / network |
| **Alertmanager** | `prom/alertmanager:v0.27.0` | Routes Prometheus alerts |

### Retention

| Store | Setting | Location |
|---|---|---|
| Prometheus | `--storage.tsdb.retention.time=7d` and `--storage.tsdb.retention.size=1GB` | `docker-compose.monitoring.yml` |
| Loki | `retention_period: 168h` (7 days), compactor `retention_enabled: true`, `reject_old_samples_max_age: 168h` | `observability/loki/loki-config.yaml` |

### Log pipeline (Alloy → Loki)

- `discovery.docker` uses `/var/run/docker.sock` to discover every container on the host.
- `discovery.relabel` sets low-cardinality labels: `container` (from container name, stripped of leading `/`), `service` (from `com.docker.compose.service`), `stream` (stdout/stderr).
- `loki.process "parse"` runs `stage.json` on each line and promotes **only `level`** to a Loki label via `stage.labels`. `path`, `message`, `timestamp` are parsed but left in the log body.

**Why only `level`?** Loki indexes labels — high-cardinality values (per-request `request_id`, arbitrary `path` values, timestamps) will destroy index performance and blow up the TSDB. `level` has ~5 distinct values (`DEBUG/INFO/WARNING/ERROR/CRITICAL`), giving useful filtering (`{job="docker", level="error"}`) at ~zero index cost. Everything else is available through LogQL line filters (`|= "error"`, `| json | path="/foo"`).

### Datasources & dashboards (provisioned as code)

Both are provisioned from files in the repo — **nothing is configured through the UI**:

- `observability/grafana/provisioning/datasources/datasources.yaml` → Prometheus (`http://prometheus:9090`, default) + Loki (`http://loki:3100`)
- `observability/grafana/provisioning/dashboards/dashboards.yaml` → loads every `*.json` in `/var/lib/grafana/dashboards`
- Dashboards (JSON): `app.json`, `host.json`, `containers.json`

**Dashboard inventory:**

| Dashboard | Panels |
|---|---|
| **Application** | Request rate (`rate(http_requests_total[5m])`), 5xx error rate, latency p50 / p95 / p99 (`histogram_quantile`), **Loki logs panel** (`{job="docker", service="app"} \| json`) — expand a line to filter by `level`, `path`, `request_id` |
| **Host** | CPU, memory, disk (all mounts), network — from `node_exporter` |
| **Containers** | Per-container CPU (`rate(container_cpu_usage_seconds_total[5m])`), memory (`container_memory_usage_bytes`), and **memory vs limit** (`container_memory_usage_bytes / container_spec_memory_limit_bytes`) from `cadvisor` |

### Alert rules

Defined in `observability/prometheus/rules.yaml`, evaluated every 30s. Each rule has an inline comment explaining the threshold and `for` duration.

| Alert | Threshold | `for` | Reasoning |
|---|---|---|---|
| **AppInstanceDown** | `up{job="app"} == 0` | 1m | 15s scrape interval; 1m covers scrape jitter + Prometheus restarts + rolling deploys (<30s), avoiding false alarms |
| **HighErrorRate** | 5xx / total > 5% | 5m | 5% is the standard SLO breach line; 5m smooths short bursts while still catching real degradations |
| **HostDiskUsageHigh** | avail / size < 20% (i.e. >80% used) | 5m | 80% used gives ~20% headroom to react before log loss / OOM; excludes tmpfs & fuse.lxcfs |
| **ContainerMemoryNearLimit** | usage / limit > 90% | 5m | 10% headroom before the OOM killer fires; 5m suppresses GC / request-burst flapping |

All four alerts carry `severity: critical` (AppInstanceDown) or `severity: warning`.

### Alertmanager

`observability/alertmanager/alertmanager.yaml` groups by `alertname, severity` with `group_wait: 30s`, `repeat_interval: 4h`. The default receiver is a discard endpoint (`http://127.0.0.1:9/`) so the stack is healthy without a real Slack/Discord webhook — **swapping in a Slack webhook is a one-line edit** (see *What I'd Improve*).

### Hygiene and security

| Requirement | How it's met |
|---|---|
| Grafana admin creds from env | `GF_SECURITY_ADMIN_USER: ${GF_SECURITY_ADMIN_USER:-admin}` and `GF_SECURITY_ADMIN_PASSWORD:?must set GF_SECURITY_ADMIN_PASSWORD in .env` (fail-fast) |
| Only Grafana exposed | `ports:` only on `grafana: 3000:3000`. Prometheus, Loki, Alloy, Node Exporter, cAdvisor, Alertmanager are on `monitoring` network without host port bindings |
| Image versions pinned | Every image uses a fixed tag (see table above). No `latest`. |
| Node Exporter host access | `pid: host` + mounts `/:/host:ro,rslave` with `--path.rootfs=/host` — required to read host-level `/proc`, `/sys`, and filesystem capacity from the host's perspective rather than inside the container |
| cAdvisor host access | `privileged: true` + read-only mounts of `/`, `/var/run`, `/sys`, `/var/lib/docker`, `/dev/disk` — required to read cgroup stats and Docker metadata |

### Screenshots

#### Application dashboard
![Application dashboard](docs/screenshots/dashboard-app.png)

#### Host dashboard
![Host dashboard](docs/screenshots/dashboard-host.png)

#### Containers dashboard
![Containers dashboard](docs/screenshots/dashboard-containers.png)

> See the Codespaces limitation note below for why the Containers dashboard is largely flat in this environment.

> **Known limitation in GitHub Codespaces:** the Containers dashboard is provisioned correctly, but on Codespaces' nested Docker, cAdvisor cannot enumerate all sibling container cgroups (cgroup namespace isolation). Only the `buildkit` container is visible there, so the CPU/memory panels are essentially flat and "Memory usage vs limit" shows no data. On a standard EC2/bare-metal host with a non-namespaced cgroup tree, the same dashboard populates with every container. The JSON is the same in both environments; only the host's cgroup visibility differs.

### Walkthrough: error spike → root cause

> **"An error spike appears on the Application dashboard. How do you find the cause using these tools?"**

1. **Confirm the spike** — on the Application dashboard, the *Request rate* and *5xx error rate* panels use `sum(rate(http_requests_total{status=~"5.."}[5m])) / sum(rate(http_requests_total[5m]))`. The spike is visible in both.
2. **Pivot to logs in the same row** — the dashboard includes a Loki logs panel with `{job="docker", service="app"} | json`. The panel time range follows the dashboard time picker, so it's already scoped to the spike window. In the query, add a filter: `| level="ERROR"` (or `| level=~"ERROR|WARNING"`) to focus on failures. Click any log line to expand the full JSON body (`path`, `request_id`, `message`).
3. **Explore (if you need more context)** — Grafana → Explore → Loki: `{job="docker", service="app"} | json | level="ERROR"`, or narrow to the failing route with `{job="docker", service="app"} | json | level="ERROR" | path="/foo"`.
4. **Correlate with latency** — look at the p95/p99 latency panels on the same dashboard. If they rose together, the errors are the cause of the latency, not the other way round. If latency is flat but errors spike, it's a fast-failing path (e.g. 500 on a specific route).
5. **Prometheus confirms the scope** — the metric `http_requests_total{route="/foo", status="500"}` gives the failing endpoint. The `HighErrorRate` alert rule (5% over 5m) would already have fired if the spike persists, and Alertmanager would have routed it.
6. **If needed, verify on the host** — `docker logs app --since <ts>` on the EC2 instance shows the same JSON lines that Loki holds, and the alert's annotations contain the failing route/label, so on-call is paged with the endpoint already identified.

The combination of Prometheus metrics (spike detection + route breakdown) and Loki logs (exception detail) in the same dashboard is the intended workflow — one click, no separate tools.

---

## Linux Automation

`scripts/system_health.sh` — portable Bash for Linux servers.

### What it collects

- CPU usage (`/proc/stat` sample across 1s)
- Memory usage (`/proc/meminfo` — `(MemTotal - MemAvailable) / MemTotal`)
- Disk usage for every mounted filesystem (via `df -P`, excluding virtual filesystems)
- Load average (`/proc/loadavg`, 1/5/15-min)
- Top 5 processes by RSS (`ps -eo pid=,comm=,rss= --sort=-rss | head -5`)

### Flags

| Flag | Default | Description |
|---|---|---|
| `--disk N` | 80 | Disk % warning threshold |
| `--cpu N` | 90 | CPU % warning threshold |
| `--mem N` | 85 | Memory % warning threshold |
| `--log FILE` | `health_log.txt` | Log file path |
| `--json` | off | Emit structured JSON |
| `--quiet` | off | Suppress stdout (log only) |
| `-h`, `--help` | — | Usage |

### Exit codes

| Code | Meaning |
|---|---|
| `0` | Healthy — no thresholds exceeded |
| `1` | Warning — at least one threshold exceeded (still logs + prints `[WARNING]`) |
| `2` | Critical — bad arguments or `/proc` unreadable |

### Log rotation

`rotate_log()` runs before each write. If the file exceeds `MAX_LOG_BYTES=1048576` (1 MiB), it is renamed to `health_log.txt.<YYYYMMDDHHMMSS>` and the 5 oldest rotated files are pruned. Nothing runs forever.

### Cron / systemd

- `scripts/system_health.timer` — `OnBootSec=2min`, `OnUnitActiveSec=5min`
- `scripts/system_health.service` — `Type=oneshot`, `ExecStart=/usr/local/bin/system_health.sh --log /var/log/system_health.log --quiet`

Install:

```bash
sudo install -m 0755 scripts/system_health.sh /usr/local/bin/system_health.sh
sudo cp scripts/system_health.service scripts/system_health.timer /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now system_health.timer
```

Cron alternative:

```
*/5 * * * * /usr/local/bin/system_health.sh --log /var/log/system_health.log --quiet
```

### Static analysis

- `set -euo pipefail`
- `shellcheck scripts/system_health.sh` → **0 warnings**
- Enforced in `pr.yml` on every PR

---

## Design Decisions

### Alpine vs distroless

**Chose Alpine.** Distroless Python images are 100+ MB, have no shell (so `HEALTHCHECK` needs a separate binary), and require more care around Gunicorn's runtime libs. Alpine + multi-stage lands at **111 MB**, keeps the healthcheck in-image, and drops to a single `adduser` step.

**Trade-off:** Alpine has a larger CVE surface than distroless. For a small service that's an acceptable trade — the Trivy gate fails on CRITICAL, and pinning to `3.12.7-alpine3.20` makes base-image upgrades explicit.

### EC2 vs ECS vs EKS

**Chose EC2 + SSM** for the assessment because it demonstrates the entire chain — Terraform → IAM → EC2 → Docker → deploy — with the smallest AWS cost and no cluster overhead. ECS would add a task definition and service update path but remove the SSM rollback narrative; EKS would need a kube context plus IRSA, more moving parts than a 72-hour take-home justifies.

The Kubernetes manifests are provided separately (kind/k3d) to show that the same app works under K8s semantics — probes, rolling update, HPA, securityContext.

### Tagging strategy

- **`sha-<short>`** — immutable, unambiguous per commit
- **`semver`** — from `git describe --tags` or `v0.0.<run_number>` fallback
- **Never `latest` alone** — rollback targets (the previous tag captured via `docker inspect`) only make sense with immutable tags. Ambiguity in what "previous" means is the #1 cause of broken rollbacks.

### Secrets strategy

- **No static AWS keys** anywhere. GitHub Actions assumes a role via OIDC; the trust policy restricts `sub` to `repo:*flask-devops-platform*`.
- **EC2** has an instance profile with ECR ReadOnly + SSM Managed — it can pull images and run SSM commands, nothing more.
- **Local** — Grafana password comes from `.env` (fail-fast `:?` in compose, so the stack won't start with a default password). `.env` is gitignored.
- **K8s** — `secret.example.yaml` is a template. Real secrets are created out-of-band (`kubectl create secret`), never committed.

### Log label choices

Only `level` is promoted from JSON to a Loki label. `path`, `message`, `request_id` stay in the log body. Rationale above (*Log pipeline*).

### Terraform state

S3 backend with `use_lockfile = true` (native S3 locking — no DynamoDB table). Requires Terraform ≥ 1.10 at run time; on 1.7.x add `dynamodb_table = "<table>"` instead (see *What I'd Improve*).

---

## Deployment & Rollback Strategy

### Release path

1. **PR** — `pr.yml` gates: ruff, pytest ≥80%, hadolint, shellcheck, build + Trivy (fail on CRITICAL).
2. **Merge to main** — `main.yml` runs: pytest → multi-arch build (amd64 + arm64) → push to ECR (tags `sha-<7>` + semver) → SSM deploy to EC2.
3. **Deploy step** on the EC2 instance via SSM `AWS-RunShellScript`:
   - captures the currently running image tag (`docker inspect --format '{{.Config.Image}}' app`)
   - logs into ECR, pulls the new tag
   - `docker rm -f app || true` then `docker run -d --name app ... <new image>`
4. **Smoke test** — the workflow polls `GET http://<ec2-public-ip>:8080/health` for up to 60s (30 retries × 2s). If it doesn't return `{"status":"ok"}`, the job fails.
5. **Automatic rollback** — `if: failure()`: re-runs the previous image tag captured in step 3 (if it wasn't `none`). No human intervention.

### Rollback triggers and human rollback

- **Automatic** — smoke test failure triggers the rollback step in `main.yml`.
- **Manual, CI path** — re-trigger the pipeline on the previous commit; the previous SHA tag already exists in ECR.
- **Manual, host path** — `aws ssm send-command --instance-ids <id> --document-name AWS-RunShellScript --parameters 'commands=["docker rm -f app || true","docker run -d --name app -p 8080:8080 <previous-image>"]'`.
- **Kubernetes path** — `kubectl rollout undo deployment/app -n devops-app`.

### Zero-downtime guarantees

- **EC2 / docker** — not strictly zero-downtime during the `docker rm` + `docker run` window (~2–3 seconds). Acceptable for a single-node deployment; noted in *What I'd Improve* (blue-green or ECS service with minimum healthy percent would remove it).
- **Kubernetes** — `RollingUpdate` with `maxUnavailable: 0`, `maxSurge: 1`, and `readinessProbe` on `/health` means new pods must be ready before old ones terminate. Verified with the kind demo above.

---

## Security Considerations

### Secrets

- **AWS** — GitHub Actions uses OIDC; no long-lived access keys anywhere. The trust policy restricts the role to this repo.
- **App** — no secrets in the repo. `.env` is gitignored. `.env.example` documents the required names with dummy values.
- **K8s** — `secret.example.yaml` is a template; real Secret created with `kubectl create secret`.
- **Grafana** — admin password from env, fail-fast via `:?`.

### Image & code scanning

- **Trivy** in `pr.yml` — `exit-code: 1` on `severity: CRITICAL` (fails the pipeline).
- **hadolint** — enforced on the Dockerfile.
- **ruff** — enforced on Python.
- **shellcheck** — enforced on Bash.

### IAM

| Role | Permissions |
|---|---|
| EC2 instance role | `AmazonEC2ContainerRegistryReadOnly`, `AmazonSSMManagedInstanceCore` — pull images, receive SSM commands. No write, no S3, no Secrets Manager. |
| GitHub Actions role | `AmazonEC2ContainerRegistryPowerUser`, `AmazonSSMFullAccess`, `AmazonEC2ReadOnlyAccess` — push images, send SSM commands, read EC2 public IP for the smoke test. No IAM mutation, no EC2 instance control. |

### Network

- **EC2 security group**: ingress on `8080/tcp` from `0.0.0.0/0` only. No SSH port. No RDS/backend ports.
- **Observability**: only Grafana (`3000`) is exposed to the host. Prometheus, Loki, Alloy, Node Exporter, cAdvisor, Alertmanager are all on the internal `devops-monitoring` bridge network.
- **Deploy path**: no SSH — SSM `Send-Command` uses the instance IAM role for authentication.

### Kubernetes

- `runAsNonRoot: true`, `runAsUser: 1000`
- `readOnlyRootFilesystem: true` (with `/tmp` emptyDir)
- `allowPrivilegeEscalation: false`
- `capabilities.drop: [ALL]`
- `seccompProfile.type: RuntimeDefault`

### Known limitations / production hardening

- The EC2 SG exposes 8080 to the world — production would put it behind an ALB + private subnet, restricting ingress to the ALB SG only.
- cAdvisor and Node Exporter have host-level access (documented in *Observability → Hygiene and security*). On a shared host they'd need network-policy isolation so only Prometheus can scrape them.

---

## AWS Cost Estimate

Rough monthly cost in `ap-south-1` for the provisioned resources (1 instance, ~1 GB image, ~5 GB logs):

| Resource | Assumption | Monthly |
|---|---|---|
| EC2 `t3.micro` | 750h, ~$0.0104/h in ap-south-1 | **~$7.80** (free tier: **$0**) |
| EBS gp3 | 8 GB root, ~$0.08/GB-mo | ~$0.64 |
| ECR storage | ~1 GB of tagged images | ~$0.10 |
| ECR data transfer | image pulls by EC2 (same region) | ~$0 |
| S3 state | < 1 MB, ~few writes | < $0.01 |
| CloudWatch Logs | ~5 GB ingested, 30-day retention (container awslogs driver) | ~$2.50 |
| Data transfer out | small | ~$0 |
| **Total (Free Tier active)** | | **~$1** |
| **Total (out of free tier)** | | **~$11 / month** |

Add ~$10–15/mo per additional service for an ALB or additional EC2 instances (not in this deployment).

---

## What I Would Improve With More Time

- **Staging environment** — `variables.tf` declares `github_repo` but `main.tf` hardcodes the region, instance type, and SG. A second directory `terraform/envs/staging/` (or per-env `.tfvars`) would let the same code provision both environments. The OIDC `sub` condition should be templated from `var.github_repo` too.
- **Terraform `use_lockfile`** — requires Terraform ≥ 1.10. On 1.7.x, switch to a DynamoDB lock table.
- **K8s Ingress manifest** — `kubectl port-forward` locally is fine; adding an Ingress (nginx, or a documented ALB Ingress for EKS) would be a one-file addition.
- **cAdvisor on a standard host** — in Codespaces' nested Docker, cAdvisor can't see sibling container cgroups. On a normal EC2 / bare-metal host the same manifest populates every container.
- **Alertmanager routing** — currently routes to a discard endpoint. Plugging in a Slack/Discord webhook is a one-block change.
- **Exact version pinning** — `Flask==3.0.*`, `gunicorn==21.2.*`, `prometheus-client==0.20.*`, `python-json-logger==2.0.*`, `pytest==8.0.*` are range pins. Exact pins (`==3.0.3`) with a lock file (pip-tools) would be more reproducible. `hypothesis` is unpinned.
- **Dev deps in runtime image** — `pytest`, `pytest-cov`, `hypothesis` are in `requirements.txt` and land in `/install` → runtime image. Splitting `requirements-dev.txt` would shave ~15–20 MB.
- **Image signing + SBOM** — Cosign signing and `syft` SBOM generation in `main.yml` (bonus — not implemented).
- **Helm chart** — packaging `k8s/base/` as a Helm chart with per-env values files (bonus — not implemented).
- **Ansible hardening** — basic server hardening + deploying `system_health.sh` (bonus — not implemented).
- **Blue-green for EC2** — the current `docker rm` + `docker run` has ~2–3s downtime. Blue-green (`docker run` new container on a second port behind an ALB target group) or ECS with `minimumHealthyPercent` would eliminate it.
- **K8s secret strategy** — the Secret is created out-of-band; External Secrets Operator + AWS Secrets Manager is the production-grade path.
- **Node / pod-level network policy** — restrict Prometheus → app traffic; currently open on the internal bridge.

---

## AI Tools Note

AI assistance was used for:

- **Reviewing and refining this README** (structure, wording, completeness against the assessment checklist)
- **Dockerfile and Compose best-practice review** (Alpine pinning, non-root, healthcheck via `python urllib`, resource limits, log rotation)
- **Debugging GitHub Codespaces' nested-Docker MTU issue** (the `pip` timeout during `docker build`; fix was `--network=host` or a lower MTU in `/etc/docker/daemon.json`)
- **Reviewing Kubernetes manifest conventions** (probes, `RollingUpdate` semantics, `securityContext`)
- **Grafana dashboard JSON structure** and provisioning layout
- **Terraform module review** (OIDC trust policy shape, S3 backend config)

Not used for: application business logic, PromQL alert rule design (thresholds are explained in `rules.yaml` comments and in this README — every number has a rationale), or the CI/CD workflow composition. Every part of the submission can be walked through in detail.
