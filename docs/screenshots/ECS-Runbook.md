# Runbook — yelb on AWS (ECS on EC2)

How to stand the environment up, ship changes, find logs/metrics/traces, load-test it, fix the usual problems and tear it all down.

| | |
|---|---|
| **App** | yelb: `yelb-ui` (nginx) → `yelb-appserver` (Ruby/Sinatra) → `redis-server` + RDS PostgreSQL |
| **Platform** | ECS on EC2 (`t3.micro`, capacity provider on an ASG), Cloud Map namespace `yelb.local`, ALB in public subnets |
| **Observability** | Container Insights, CloudWatch Logs (`/ecs/<env>/<service>`), ADOT sidecar → X-Ray, dashboard `<env>-yelb-ecs` |
| **Region** | `us-east-1` |
| **IaC / CI** | Terraform (S3 backend, native lockfile), GitHub Actions with OIDC (no AWS keys) |

| Environment | AWS account | State bucket | GitHub Environment |
|---|---|---|---|
| dev | `138086456914` | `yelb-tf-state-dev-138086456914` | `dev` (`vars.ROLE_ARN`) |
| prod | _TBD — see [Prod setup](#7-prod-setup-not-done-yet)_ | _TBD_ | `prod` (`vars.ROLE_ARN`, required reviewer) |

---

## 1. One-time local setup

**Tools:** AWS CLI v2, Terraform ≥ 1.14, Docker with `buildx`, GitHub CLI (`gh`).

**AWS profile** (IAM user `artur-admin` in the dev account):

```bash
aws configure --profile yelb-dev          # region us-east-1, output json
echo 'export AWS_PROFILE=yelb-dev' >> ~/.zshrc
echo 'setopt interactivecomments' >> ~/.zshrc   # lets you paste commands with # comments
source ~/.zshrc
aws sts get-caller-identity               # → account 138086456914, user/artur-admin
```

If Terraform says `No valid credential sources found ... refresh cached SSO token failed`, `AWS_PROFILE` is not set in this terminal (an old SSO `[default]` profile is being used). Run `export AWS_PROFILE=yelb-dev`, or delete the stale `[default]` SSO block from `~/.aws/config`.

**Terraform init** (once per clone, or after changing the backend file):

```bash
cd infra
terraform init -reconfigure -backend-config=env/dev.s3.tfbackend
```

---

## 2. Start a session from scratch (after `destroy`)

`terraform destroy` removes **everything**, including the ECR repositories with their images (`force_delete = true`) and the RDS database with its data. The order below matters.

```bash
cd infra
export AWS_PROFILE=yelb-dev

# 1. Registries first — tasks cannot start without images
terraform apply -var-file=env/dev.tfvars -target=module.ecr
```

**2. Build and push images.** Either run GitHub Actions → *Build & Push Images (Dev)* → **Run workflow** (tags = first 7 chars of the commit SHA), or build locally:

```bash
cd ..
REGISTRY=$(aws sts get-caller-identity --query Account --output text).dkr.ecr.us-east-1.amazonaws.com
TAG=$(git rev-parse --short=7 HEAD)
aws ecr get-login-password --region us-east-1 | docker login --username AWS --password-stdin $REGISTRY
for svc in yelb-appserver yelb-ui; do
  docker buildx build --platform linux/amd64 -t $REGISTRY/$svc:$TAG --push app/$svc   # amd64: EC2 is x86, a Mac M-chip is not
done
```

**3. Point Terraform at those tags** in `infra/env/dev.tfvars`:

```hcl
appserver_image_tag = "<TAG>"
ui_image_tag        = "<TAG>"
```

**4. Apply everything** (~15 min, RDS is the slowest):

```bash
cd infra
terraform plan -var-file=env/dev.tfvars -out=tfplan   # read it: no unexpected destroy
terraform apply tfplan
```

**5. Initialise the database schema.** The new RDS instance is empty; until this runs, every DB endpoint returns `500` (`PG::UndefinedTable`).

```bash
NET=$(aws ecs describe-services --cluster dev-yelb-cluster --services yelb-appserver \
  --query 'services[0].networkConfiguration' --output json)
aws ecs run-task --cluster dev-yelb-cluster --task-definition dev-db-init \
  --network-configuration "$NET" --query 'tasks[0].taskArn' --output text

aws logs tail /ecs/dev/db-init --since 10m     # expect CREATE TABLE and INSERT 0 4
```

The task may sit in `PROVISIONING` for a few minutes: one `awsvpc` task fits per `t3.micro`, so the capacity provider may need to add an instance.

**6. Smoke test** — all three must be `200`:

```bash
URL=$(terraform output -raw website_url)
for p in getvotes pageviews ihop; do echo -n "$p: "; curl -s -o /dev/null -w "%{http_code}\n" $URL/api/$p; done
```

`getvotes`/`ihop` use Postgres, `pageviews` uses Redis — a failure on one group points to that component.

---

## 3. Shipping changes

### Infrastructure (`infra/**`)

1. Branch → change → `terraform fmt -recursive && terraform validate`.
2. Open a PR to `main`. **Terraform Plan (PR)** posts `init`/`validate`/`plan` as a PR comment. Read the plan, especially any `-/+` (replace) on stateful resources like `aws_db_instance`.
3. Merge → **Terraform Deploy (Dev)** applies to dev.

Optional: apply locally from the branch first to test, then open the PR; the PR plan should then show `No changes`.

### Application (`app/**`)

1. PR with the code change; test locally first with `cd app && docker compose up --build`.
   For traces locally, `OTEL_TRACES_EXPORTER=console` in `docker-compose.yaml` prints spans to the container log.
2. Merge → **Build & Push Images (Dev)** pushes `yelb-ui` and `yelb-appserver` tagged with the short SHA.
3. Second small PR: bump `appserver_image_tag` / `ui_image_tag` in `env/dev.tfvars` to that SHA → merge → deploy.
   ECS rolls the service: starts new tasks, then stops old ones.

### Prod

Publish a GitHub **Release** (or run **Terraform Deploy (Prod)** manually). The job uses the `prod` GitHub Environment and waits for a reviewer's approval before `apply`. **Not usable yet** — see [Prod setup](#7-prod-setup-not-done-yet).

---

## 4. Where to look

| What | Where |
|---|---|
| Overview dashboard | CloudWatch → Dashboards → **`dev-yelb-ecs`**: service CPU/memory, running tasks, instances & `CapacityProviderReservation`, ALB requests/5xx/latency, appserver errors |
| Per-service / per-task metrics | CloudWatch → Container Insights → ECS Services → `dev-yelb-cluster` |
| Logs | CloudWatch → Log groups → `/ecs/dev/yelb-ui`, `/ecs/dev/yelb-appserver` (streams `yelb-appserver/…` and `adot/…`), `/ecs/dev/redis-server`, `/ecs/dev/db-init` |
| Traces | CloudWatch → X-Ray traces → **Trace Map** (`client → yelb-appserver → yelbdatabase / redis-server.yelb.local`) and **Traces** for one request's timeline |
| Scaling history | ECS → service → **Events**; EC2 → Auto Scaling Groups → `dev-ecs-task-asg` → **Activity** |
| App URL | `terraform output -raw website_url` |

From the terminal:

```bash
aws logs tail /ecs/dev/yelb-appserver --since 10m --follow
aws ecs describe-services --cluster dev-yelb-cluster --services yelb-ui yelb-appserver redis-server \
  --query 'services[].{name:serviceName,desired:desiredCount,running:runningCount,pending:pendingCount}' --output table
aws xray get-trace-summaries --start-time $(date -v-5M +%s) --end-time $(date +%s) --query 'length(TraceSummaries)'
```

### Alarms

| Alarm | Meaning |
|---|---|
| `dev-<service>-cpu-high` / `-memory-high` | > 80% for 3 min (relative to the task's reservation — CPU above 100% is normal under load) |
| `dev-<service>-no-running-tasks` | the service has no running task |
| `dev-yelb-ecs-target-5xx` | > 5 target 5xx per minute |
| `TargetTracking-…-AlarmHigh` / `AlarmLow` | created by autoscaling, drive scale-out/in. **`AlarmLow` in `ALARM` at idle is expected** — it wants to scale in but is already at the minimum |

The custom alarms have no actions (no SNS); they only change state in the console.

### How the telemetry flows

- **Logs:** container stdout → `awslogs` driver → CloudWatch Logs. Uses the **execution role**.
- **Metrics:** ECS agent → Container Insights (`containerInsights = enabled` on the cluster).
- **Traces:** Ruby OTel SDK (Sinatra/pg/redis instrumentation) → `http://localhost:4318` → ADOT sidecar in the same task → X-Ray. The sidecar uses the **task role** (`dev-ecs-task-role`). Config: `infra/config/otel-config.yaml`.

---

## 5. Load testing (Locust)

1. Smoke test first (section 2, step 6). Do not load-test a broken app.
2. Make sure your IP can reach the UI: `curl -s https://checkip.amazonaws.com` → `locust_allowed_cidr = "<ip>/32"` in `dev.tfvars` → `terraform apply -target=module.locust`.
3. Open `terraform output -raw locust_web_ui`. Profile used so far: **100 users, spawn rate 2/s**.
4. Watch the dashboard, ECS service Events and ASG Activity. Note start/stop times in UTC (`date -u +%H:%M:%S`).
5. Stop the test and wait ~20 min for scale-in.
6. Remove the load generator: `terraform destroy -var-file=env/dev.tfvars -target=module.locust`.

Keep tests short: `t3.micro` runs in *unlimited* CPU-credit mode, so sustained 100% CPU costs credits. Results and the EC2-vs-ECS comparison: `docs/phase-9.md`.

---

## 6. Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| `No valid credential sources found … SSO token` | `AWS_PROFILE` not set | `export AWS_PROFILE=yelb-dev` |
| `500` on `getvotes`/votes, `200` on `pageviews`; logs show `PG::UndefinedTable` | Fresh RDS, schema not initialised | Run `dev-db-init` (section 2, step 5) |
| Task stuck in `PROVISIONING` | No free instance (1 task per `t3.micro`) and ASG can't launch | ASG → Activity. Look for invalid instance type, `VcpuLimitExceeded` (quota: `aws service-quotas get-service-quota --service-code ec2 --quota-code L-1216C47A`) or Free plan restrictions |
| ASG: `not eligible for Free Tier` | Account on the new Free plan | Use `t3.micro`/`t3.small` in `app_instance_type` |
| `CannotPullContainerError` | Image tag not in ECR (ECR is emptied by `destroy`) | Push images, check tags in `dev.tfvars` |
| `adot/…` log: `AccessDeniedException … assumed-role/<role>` | Collector runs with the wrong role | The role name in the error must be `dev-ecs-task-role`; check `task_role_arn` wiring |
| No traces but app works | pg/redis required after `OpenTelemetry::SDK.configure`, or sidecar not running | Startup log must show `Instrumentation: … was successfully installed`; task must have the `aws-otel-collector` container |
| Locust UI times out | Your IP changed | Update `locust_allowed_cidr` (section 5) |
| PR plan fails on `fmt` | Unformatted files | `terraform fmt -recursive` |
| `file()`: no file exists | Path wrong relative to `infra/` | Collector config lives at `infra/config/otel-config.yaml` |

---

## 7. Prod setup (not done yet)

Checklist to make the prod pipeline work in a separate account:

- [ ] IAM admin user + local profile `yelb-prod`; MFA on root; AWS Budgets ($5 / $20)
- [ ] State bucket `yelb-tf-state-prod-<account-id>` (versioned, public access blocked); update `env/prod.s3.tfbackend` (`use_lockfile = true`, no `dynamodb_table`)
- [ ] GitHub OIDC provider + role `github-actions-yelb-prod` trusting `repo:zaga000/yelb-aws-mentorship:environment:prod`
- [ ] GitHub Environment `prod`: variable `ROLE_ARN`, **required reviewer** (this is the approval gate)
- [ ] Complete `env/prod.tfvars` — today it only has `env`, `region`, `vpc_cidr`, `instance_size`; it needs every variable `dev.tfvars` sets (`t3.micro`, DB settings, image tags, …)
- [ ] Images in the prod account's ECR (decide: push from the pipeline to both accounts, or cross-account pull from dev ECR)
- [ ] After the first apply: run `prod-db-init`, smoke test

---

## 8. Tear down & cost check

The billable pieces are the **NAT gateway**, **ALB**, **RDS** and the EC2 instances. At the end of every session:

```bash
cd infra
terraform destroy -var-file=env/dev.tfvars
```

Then confirm nothing is left behind:

```bash
aws ec2 describe-nat-gateways --filter Name=state,Values=available --query 'NatGateways[].NatGatewayId'
aws ec2 describe-addresses --query 'Addresses[].PublicIp'
aws elbv2 describe-load-balancers --query 'LoadBalancers[].LoadBalancerName'
aws rds describe-db-instances --query 'DBInstances[].DBInstanceIdentifier'
aws ec2 describe-instances --filters Name=instance-state-name,Values=running --query 'Reservations[].Instances[].InstanceId'
```

All should return `[]`. Check **Billing → Budgets** now and then.

Next session: start again at [section 2](#2-start-a-session-from-scratch-after-destroy).

---

## 9. Known limitations / backlog

- **DB schema init is manual** after every fresh apply (candidate: `terraform_data` trigger on the RDS id, or an init container in the appserver task).
- **Every `getvotes` opens 4 new Postgres connections**; under load RDS CPU hits ~95% and caps throughput at ~50 RPS (see `docs/phase-9.md`). Needs connection reuse / one query in the app.
- **DB credentials** are plain-text in `tfvars`, task environment and Ruby code (`docs/services.md`, issue #1). Move to SSM Parameter Store + task `secrets`.
- **`target_capacity = 100`** keeps no spare instances, so task scale-out waits for EC2 boot.
- **RDS has no deletion protection and `skip_final_snapshot = true`**; a replace or destroy means data loss.
- **No validation on `app_instance_type`**: a typo (`t3te.micro`) passed `plan`/`apply` and only failed when the ASG tried to launch an instance. Add a `validation` block.
- ADOT collector config has no `batch` processor.