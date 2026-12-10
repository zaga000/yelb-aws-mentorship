# Phase 9 — ECS Load Test & EC2 vs ECS Autoscaling

## Setup

- **Load generator:** the same Locust host and `locustfile.py` as in Phase 5 (`modules/locust`), pointed at the same ALB — which now routes to the ECS `yelb-ui` service
- **Load profile:** 100 users, spawn rate 2/s, `wait_time = constant(0)`, weighted 20:1:1:1:1 (mostly `GET /api/getvotes`, occasional votes)
- **ECS cluster:** EC2 launch type, capacity provider on an ASG of `t3.micro` (min 2 / max 8), `managed_scaling.target_capacity = 100`
- **Service autoscaling:** target tracking on `ECSServiceAverageCPUUtilization`, target 50%, `yelb-appserver` and `yelb-ui` min 1 / max 3
- **Task sizing:** `yelb-appserver` reserves `cpu = 128` (0.125 vCPU) and 384 MB + ADOT sidecar 128 MB
- **Networking:** `awsvpc` — every task gets its own ENI. A `t3.micro` has 2 ENIs and the host uses one, so **one task fits per instance**
- **Database:** RDS PostgreSQL `db.t3.micro` (single-AZ)

## Run 1 — what went wrong (kept on purpose)

| Time (UTC) | Event |
|---|---|
| 14:40 | RDS recreated by `terraform apply` after the previous session's `destroy` — **empty database, schema not initialised** |
| 15:24:19 | Load started. **Every DB endpoint returned 500** (`PG::UndefinedTable: relation "restaurants" does not exist`); only `/api/pageviews` (Redis) worked |
| 15:29:10 | Service Auto Scaling: `yelb-appserver` desired 1 → 3 |
| 15:29:16 | 2 new tasks started on existing capacity; the 3rd stayed in `PROVISIONING` waiting for an instance |
| 15:31–15:46 | 5 failed instance launches: `Invalid value 't3te.micro' for InstanceType` (typo in `dev.tfvars`) |
| 16:02:53 | Typo fixed, instance launched; 3rd task `RUNNING` ~16:05 |
| ≈16:13 | Load stopped |
| 16:31:31 / 16:33:31 | Scale-in: desired 3 → 2 → 1 |

Scaling mechanics were real (CPU is spent on error handling too), but latency/throughput from this run are not comparable: Locust measured how fast the app returns 500s.

## Run 2 — clean run

Pre-check (smoke test): `getvotes`, `pageviews`, `ihop` → all `200`.

### Timeline (UTC)

| Time | Event | Delta |
|---|---|---|
| 20:05:34 | Load started (100 users reached ~20:06:24) | — |
| 20:10:10 | `yelb-appserver` desired 1 → **3 in one step** | +4 m 36 s from start |
| ≤ 20:12:00 | 3/3 tasks `RUNNING` — no new instances needed (8 instances were still up after run 1) | ≤ 1 m 50 s after the decision |
| 20:12 → 20:41 | Capacity provider removes idle instances **while load is still running**: 8 → 7 → 6 → 5 | — |
| 20:35:56 | Load stopped | — |
| 20:53:31 | desired 3 → 2 | +17 m 35 s after stop |
| 20:55:31 | desired 2 → 1 | +19 m 35 s after stop |

`yelb-ui` and `redis-server` stayed at 1 task for the whole test.

### Metrics under load

| Metric | Value |
|---|---|
| Locust failures | **0%** |
| Throughput | ~25 RPS with 1 task → **~50 RPS** with 3 tasks (ALB ~3.03K requests/min) |
| Locust response time | p50 ~1.5–3 s, p95 ~4–6 s, spikes up to 14 s |
| ALB `TargetResponseTime` p95 | up to 8.3 s |
| `yelb-appserver` CPU | 600–1,230% **of its 128-unit reservation** (≈ a whole `t3.micro` per task) |
| RDS `CPUUtilization` | 51% (first 5 min) → **~95%** from 20:10 until load stopped → ~5% after |
| RDS `DatabaseConnections` | max 15 |

## Findings

**1. The database is the bottleneck, not the containers.**
Tripling appserver tasks only doubled throughput, and latency stayed in seconds. RDS CPU sat at ~95% for the whole test while connections stayed low (max 15), so it is CPU, not the connection limit. The Phase 8 traces explain why: every `GET /api/getvotes` opens **4 new Postgres connections** (one per restaurant), and each connection costs Postgres a new backend process and authentication. More app tasks just produce more connection churn against the same `db.t3.micro`. Fix belongs in the app (reuse a connection / pool, one `SELECT` for all restaurants), not in autoscaling.

**2. ECS jumped straight to max; EC2 stepped +1 at a time.**
Target tracking scales proportionally to how far the metric is above target. EC2 CPU tops out at 100% (75% vs 50% target → ×1.5 → +1 instance). ECS service CPU is measured against the task's *reservation*: 1,200% vs 50% target asks for ~24× capacity, so the service went 1 → 3 (its max) in a single action.

**3. ECS on EC2 is only as fast as its spare capacity.**
- Run 2: free instances existed → new tasks were `RUNNING` within ~2 minutes of the scaling decision.
- Run 1: no free instance → the task waited in `PROVISIONING` for the capacity provider to grow the ASG — the same instance boot wait as Phase 5 (here made much longer by the launch template typo).

With `target_capacity = 100` the capacity provider keeps **no headroom** (it even removed idle instances during the test), and with one `awsvpc` task per `t3.micro`, every new task normally needs a new instance. Faster task scaling would need headroom (`target_capacity < 100`), instances with more ENIs / ENI trunking, `bridge` networking, or Fargate — each costs money or flexibility.

**4. Scale-in is deliberately slow and two-level.**
Tasks scaled in ~18–20 minutes after load stopped (the `AlarmLow` needs 15 low datapoints), one step every 2 minutes. Instances are released separately by the capacity provider once `CapacityProviderReservation` drops below 100%.

## EC2 (Phase 5) vs ECS (Phase 9)

| | EC2 + ASG (Phase 5) | ECS on EC2 (Phase 9, run 2) |
|---|---|---|
| Scaling unit | Instance running the **whole stack** (ui + appserver + redis) | Task of **one service** — only `yelb-appserver` scaled |
| Scaling levels | 1 (ASG) | 2 (Service Auto Scaling → capacity provider → ASG) |
| Scale-out pattern | 2 → 3, then 3 → 4 nine minutes later | 1 → 3 in one action |
| Time to new capacity | Instance boot + user data (Docker install, image pull) | ~2 min with spare instances; instance boot when none |
| Peak throughput | ~3.45K requests/period (~57 RPS if period = 60 s) | ~3.03K requests/min (~50 RPS) |
| Latency under load | up to 6.8 s | p95 4–6 s (ALB p95 up to 8.3 s) |
| Errors | 172 5xx at peak | 0% |
| Scale-in | 4 → 3 → 2 (12:06–12:08) | 3 → 2 → 1, ~18–20 min after load stopped |
| Observability | EC2 metrics + CloudWatch agent (memory/disk per instance) | Container Insights per service/task, task count, X-Ray traces down to SQL calls |

**Summary.** Containers gave finer-grained scaling (only the hot service grew), a faster reaction when capacity is available, and much better visibility — Container Insights plus traces pointed straight at the real bottleneck. They did not raise the ceiling: both platforms land around 50–57 RPS because the shared database saturates first. On small burstable instances with `awsvpc`, ECS on EC2 inherits EC2's instance boot time, so the "containers start in seconds" advantage only shows up with spare capacity or Fargate.

## Lessons learned

- **Smoke-test before load-testing.** Three `curl` calls would have caught the empty database before 100% of a 50-minute test failed.
- **`destroy` → `apply` empties the database.** Schema initialisation is manual today (`dev-db-init` task) and must be run after every fresh apply — see the runbook. Candidate for automation.
- **Some config errors only appear when scaling.** The `t3te.micro` typo passed `plan`, `apply` and a normal deploy; it surfaced only when the ASG had to launch a new instance. Added a `validation` block on `app_instance_type`.
- **New AWS accounts are on the Free plan:** `t2.micro` cannot be launched; `t3.micro` runs in *unlimited* CPU-credit mode by default, so sustained load can cost credits — keep tests short.
- **ECS CPU % is relative to the task's reservation**, so values above 100% are normal and drive aggressive scaling.

## Evidence

<!-- TODO: save screenshots under docs/screenshots/ and check the file names -->
![Locust charts — run 2](screenshots/phase9-locust-run2.png)
![Locust failures — run 1 (500 on DB endpoints)](screenshots/phase9-locust-failures-run1.png)
![ECS dashboard during run 2](screenshots/phase9-dashboard-run2.png)
![Appserver errors: PG::UndefinedTable (run 1)](screenshots/phase9-undefined-table.png)
![ASG activity: t3te.micro failures, then successful launches](screenshots/phase9-asg-activity.png)
![Container Insights — appserver CPU vs reservation](screenshots/phase9-container-insights.png)