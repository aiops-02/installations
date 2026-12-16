# Observability lab: exemplars, alerts, break and troubleshoot

Dec 16, 2026 · @Sivakumar Reddy

Session order: check that the platform is healthy → put load on the app → exemplars → the rules and alerts → break things and troubleshoot → clean up.

## The lab: one app, three signals

The expense app is a three-tier web app on EKS: nginx serves the frontend and proxies `/api/` to a Node.js backend, which stores expenses in MySQL. Every request leaves three kinds of evidence, joined by one `trace_id`.

Logs and spans leave the pods through Alloy; metrics are pulled by Prometheus. Tempo also turns spans into metrics, and the backend attaches `trace_id` to its histogram samples (exemplars). Alerts come from Prometheus rules and the Loki ruler, and Alertmanager routes them by team.

| Signal | Answers | Stored in | Example |
| --- | --- | --- | --- |
| Metrics | *Is something wrong, and how much?* | Prometheus | p99 latency 290 ms, 5xx rate 4 % |
| Traces | *Where did the time go?* | Tempo | 280 ms of 290 ms in one SQL query |
| Logs | *Why did it fail?* | Loki | `getaddrinfo ENOTFOUND mysql` |

## Step 1: check that everything is healthy

A break on a sick platform teaches the wrong lesson, so the session starts only when every check below passes. On the workstation, in the repo:

```bash
cd ~/expense-infra-eks-v1.4.0 && git pull
source /etc/profile.d/expense.sh          # sets DOMAIN for k6
kubectl get nodes                         # 2 nodes, Ready
kubectl -n expense get pods               # frontend x2, backend x2, mysql-0: Running, Ready, 0 restarts
kubectl -n monitoring get pods            # grafana, prometheus, alertmanager, loki-0, tempo-0, alloy (one per node): Running
scripts/check.sh                          # static: rules, dashboards, nginx -t → ALL CHECKS PASSED
scripts/check.sh --live                   # routes, inhibition, Loki ruler, traces, links → ALL CHECKS PASSED
drills/traces/check-netem.sh              # OK on both nodes (breaks 3a and 14 need it)
```

Then in the browser:

- [ ] Grafana (`https://grafana.daws90s.shop`) opens and you are signed in
- [ ] Alertmanager (`https://alertmanager.daws90s.shop`) shows only the expected alerts: `Watchdog` (always firing, it proves the alert path works) and `KubeMemoryOvercommit` (two nodes cannot absorb the loss of one; a known cost choice for this lab)
- [ ] Slack `#expense-alerts` and `#platform-alerts` are open on the screen

If `check.sh --live` fails on a trace check right after the platform starts, wait a minute and run it again: spans take a few seconds to reach Tempo.

## Step 2: put load on the app

Start steady traffic and leave it running for the whole session. Rates, percentiles and SLO burn rates need history to compare against, and every latency panel fills with exemplar dots to click. Wait about 5 minutes before Step 3.

```bash
nohup k6 run -e DOMAIN=$DOMAIN -e DURATION=90m load/journey.js > /tmp/k6.log 2>&1 &
tail -f /tmp/k6.log          # Ctrl+C stops the tail, not the load
```

The load is 5 virtual users (5 simulated users, not CPUs), each about one request per second: listing and creating expenses. `DURATION=90m` covers the session; stop it early with `pkill -f "k6 run"`.

Before moving on: Expense / Request journey shows every segment with data, and Alertmanager still shows only the expected alerts.

## Step 3: Exemplars: one real request behind a metric

An exemplar is one real request's `trace_id` attached to a metric sample. It turns “p99 is 290 ms” into “here is a 290 ms request, open it”.

**The problem it solves.** A metric is a count or a histogram: it tells you *that* requests got slow, never *which* request. A trace tells you exactly where one request spent its time, but there are thousands of traces. Without a bridge you search Tempo by hand and hope to pick a slow one.

**How it works here.** When the backend records a request in the histogram `http_request_duration_seconds`, it also stores that request's `trace_id` next to the bucket it fell into. Prometheus keeps a few of these per series (exemplar storage), and Grafana draws them as dots on latency panels. A dot high up on the chart is one slow request; View trace opens its trace in Tempo.

Metrics in this lab that carry exemplars:

| Metric | What one dot is | Use it to answer |
| --- | --- | --- |
| `http_request_duration_seconds` (backend) | one HTTP request | Why is this request slow? |
| `db_query_duration_seconds` | one SQL query | Which query, and is the time in MySQL or on the network? |
| `db_pool_acquire_seconds` | one wait for a DB connection | Is the app queuing for connections? |
| Tempo span metrics | one span | Which service or operation is slow? |

**Rules to remember.**

- An exemplar is a **sample**, not every request. Prometheus keeps a few per series, so the slowest request may not have a dot. Use dots to explain, not to count.
- Exemplars never become labels. `trace_id` as a label would create one series per request and kill Prometheus (cardinality). They live beside the sample instead.
- A dot only opens a trace if that request was traced. With head sampling (drill T7) many dots point to traces that were never kept.

**Try it.** Expense / Request journey → “Backend p99 by route (with exemplars)” → hover the highest dot → View trace. Then, in the trace, “Logs for this trace” shows the nginx and backend log lines of the same request. Metric → trace → logs in three clicks.

## Step 4: Rules and alerts: 46 recording rules, 61 alerting rules

The lab has two kinds of rules. **Recording rules** (46) pre-compute expensive queries on a schedule and save the answer as a new series, for example `job:http_errors:ratio_rate2m` or the SLO burn rates. **Alerting rules** (61) check a condition, and if it stays true for the `for:` time, send an alert to Alertmanager. 55 alerting rules run in Prometheus on metrics; 6 run in the Loki ruler on log lines. No rule queries traces directly: traces are where you go *after* an alert.

| Category | Evaluated on | Alerts | Owner |
| --- | --- | --- | --- |
| Pod and cluster health | kube-state-metrics, cAdvisor | 19: PodCrashLooping, PodImagePullFailing, PodContainerConfigError, PodOOMKilled, PodRestartingOften, PodNotReady, PodUnschedulable, ContainerMemoryNearLimit, ContainerCPUThrottled, DeploymentReplicasMismatch, DeploymentScaledToZero, StatefulSetReplicasMismatch, StatefulSetScaledToZero, JobFailed, PVCPending, PVCAlmostFull, NodeNotReady, ClusterWideImpact, NamespaceWithoutOwner | the namespace's owner; nodes and unowned namespaces → platform |
| App: backend and nginx | app metrics, nginx-exporter | 4: BackendDown, BackendHighErrorRate, BackendHighLatencyP99, NginxDown | expense |
| App: DB connection pool | backend pool metrics | 3: BackendDBPoolExhausted, BackendDBPoolWaitHigh, BackendDBErrors | expense |
| MySQL | mysqld-exporter | 11: MySQLDown, MySQLConnectionsNearLimit, MySQLConnectionsRefused, MySQLAuthFailures, MySQLThreadsRunningHigh, MySQLLongRunningQuery, MySQLRowLockWaits, MySQLDeadlocks, MySQLBufferPoolHitLow, MySQLSlowQueriesHigh, MySQLRestarted | expense |
| Blackbox (outside-in) | blackbox-exporter probes | 3: ProbeFailed, CertExpiringSoon (14 days warning, 7 days critical) | expense |
| SLO and error budget | SLI recording rules, burn rates | 5: AvailabilitySLOFastBurn, AvailabilitySLOSlowBurn, LatencySLOFastBurn, LatencySLOSlowBurn, AvailabilitySLO15dOverBudget | expense |
| Latency breakdown | DB time measured by the app vs MySQL's own server time | 2: BackendDBTimeHigh (expense), DBNetworkGapHigh (platform) | split |
| Logs (LogQL) | Loki ruler on log lines | 6: BackendErrorLogsHigh, BackendCannotReachMySQL, FrontendServing5xx, MySQLSlowQueryLogged, MySQLAccessDeniedLogged, MySQLDeadlockLogged | expense |
| Log pipeline | Loki, Alloy metrics | 5: LokiDown, LokiRejectingLogs, LokiS3Errors, AlloyNotOnEveryNode, AlloyCannotSendLogs | platform |
| Trace pipeline | Tempo, Alloy metrics | 3: TempoDown, AlloyCannotSendSpans, TempoDiscardingSpans | platform |

kube-prometheus-stack also ships its own alerts on top of these (for example `KubeMemoryOvercommit`, and `Watchdog`, which fires all the time to prove the alert path works).

**How an alert reaches a person.**

1. The rule's condition is true → the alert is *pending*.
2. It stays true for `for:` → *firing*, sent to Alertmanager. In this lab almost every alert waits **1 minute** so breaks show up quickly in class (BackendHighLatencyP99 2 min; the SLO slow burns 15 min; CertExpiringSoon 1 h). Production values are longer and are written as comments in the rule files.
3. Alertmanager routes by the `team` label: `expense` → #expense-alerts, `platform` → #platform-alerts. Critical alerts also go by e-mail.
4. **Inhibition** drops follow-on alerts while their cause fires: when MySQL is down, “backend DB errors” and “backend pod not ready” stay silent so one cause pages once.
5. The condition clears → `[RESOLVED]` message.

**Three ideas to keep.**

- **Symptom vs cause.** Blackbox and SLO alerts say users are hurt. Pod, MySQL and pool alerts say why. Page on symptoms; investigate with causes.
- **Ownership.** The same slow page can belong to two teams. A network delay to MySQL is platform’s (DBNetworkGapHigh); slow queries are the app team’s (BackendDBTimeHigh).
- **`up` is not health.** `up = 1` only means Prometheus could scrape the target. MySQL’s exporter keeps answering while mysqld itself restarts next to it.

## Step 5: Break and troubleshoot

The instructor breaks one thing; you find it using only what the platform shows you. Work from the widest signal to the narrowest, and let each step name the next place to look:

1. **Alert.** Name, `team`, `severity`, start time. Which channel? Anything inhibited in Alertmanager?
2. **Dashboard.** Request journey (latency), Expense / MySQL (database), Pod health (Kubernetes), the pipeline dashboards (observability). Which panel moved, and when?
3. **One request.** An exemplar dot, or a Loki line filtered with `| json` (`db_ms`, `db_wait_ms`, `status`, `err_code`).
4. **Trace.** Which span is long, missing, or red? Is the time inside a span or in a gap between spans?
5. **Slow log or error log.** The SQL statement, the MySQL error, the stack.
6. **Confirm.** `kubectl describe`, `get events`, `EXPLAIN`, `SHOW PROCESSLIST`.

### The breaks

One at a time. The instructor undoes each break and waits for `[RESOLVED]` before the next.

| # | What breaks | What you will see first | Where the answer is | Root cause |
| --- | --- | --- | --- | --- |
| 1 | the backend disappears | ProbeFailed, BackendDown (critical), DeploymentScaledToZero in #expense-alerts; SLO burn after a few minutes | Pod health: backend 0 of 0 | Deployment scaled to 0 |
| 2 | the database disappears | MySQLDown (critical); the backend’s follow-on alerts appear under Inhibited | Alertmanager with Inhibited ticked; `kubectl get pods` | StatefulSet scaled to 0 |
| 3a | everything DB-related gets \~30 ms slower | DBNetworkGapHigh in **#platform-alerts** | Request journey: backend → MySQL segment up, MySQL server time flat | network delay to MySQL (platform) |
| 3b | the same pages get slow | BackendDBTimeHigh in **#expense-alerts**, no DBNetworkGapHigh | Request journey: MySQL server time up, network gap flat | a table lock inside MySQL (expense) |
| 4 | the expense list gets slow | MySQLSlowQueriesHigh, MySQLSlowQueryLogged, BackendDBTimeHigh | slow-log line → TraceID (SQL) → long mysql2 span → `EXPLAIN` | a missing index: \~300k rows examined to return 25 |
| 5 | requests queue, MySQL looks idle | BackendDBPoolExhausted (critical), BackendDBPoolWaitHigh | exemplar → trace with a gap *before* the mysql2 span; MySQL connections only 4 | the app’s connection pool is too small |
| 6 | users get errors, DB is fine | BackendErrorLogsHigh (a log alert), SLO burn; no DB alert | error spans with an exception event; the stack in Loki | a bug in the code |
| 7 | traces stop arriving | TempoDown, then AlloyCannotSendSpans in #platform-alerts | Tracing pipeline: failed spans; the app itself is fine | the trace backend is down |

Breaks 3a and 3b are the most important pair: the same slow page, two different owners, and one panel that tells them apart.

### More breaks

| # | What breaks | What you will see first | Where the answer is | Root cause |
| --- | --- | --- | --- | --- |
| 8 | a new pod keeps restarting | PodCrashLooping, later DeploymentReplicasMismatch | Pod health: Containers waiting = CrashLoopBackOff; `kubectl logs --previous` | the program exits at start: a missing setting |
| 9 | a pod is killed again and again | PodOOMKilled, then PodCrashLooping | Pod health: Last termination reason = OOMKilled | the process needs more memory than its limit |
| 10 | the app can’t get DB connections | MySQLConnectionsRefused (critical); NearLimit and BackendDBErrors under Inhibited | Expense / MySQL: connections at the limit; `SHOW PROCESSLIST` shows who holds them | MySQL’s connection limit is too low and something hogs it |
| 11 | someone hammers MySQL with a wrong password | MySQLAuthFailures, MySQLAccessDeniedLogged (a log alert) | Loki MySQL error log: `Access denied` lines with the client’s IP → the pod; no trace, the app is not involved | a client outside the app with bad credentials |
| 12 | two transactions lock each other | MySQLDeadlocks, MySQLDeadlockLogged | the deadlock report in the MySQL error log names both statements | two writers lock the same rows in opposite order |
| 13 | requests get slower and slower over minutes | BackendDBPoolWaitHigh, later BackendDBPoolExhausted | backend pool panel: in-use climbs like a staircase, idle drops to 0 | the app takes DB connections and never gives them back |
| 14 | MySQL is running but unreachable | BackendCannotReachMySQL (a log alert), BackendDBErrors; **no** MySQLDown | backend logs: `ETIMEDOUT`; `mysql_up` stays 1 because the exporter sits inside the MySQL pod | packets to MySQL are dropped: a network problem (platform) |
| 15 | logs stop arriving | LokiDown (critical) in #platform-alerts | Logging pipeline dashboard; after the restart the gap fills in | the log store is down; Alloy keeps reading the files and catches up |
| 16 | one page makes 150 tiny queries | nothing fires | Expense / MySQL: statements/s up while each query stays fast; one trace with 150 mysql2 spans | an N+1 query pattern in the code |

Break 16 has no alert on purpose. Ask the class which alert *should* have caught it, and what it would measure.

Compare 7 and 15: after Tempo comes back, the missing traces are gone for good. After Loki comes back, the missing logs arrive, because they were still in files on the node.

### Instructor: commands

| # | Break | Undo |
| --- | --- | --- |
| 1 | `kubectl -n expense scale deploy/backend --replicas=0` | `kubectl -n expense scale deploy/backend --replicas=2` |
| 2 | `kubectl -n expense scale statefulset/mysql --replicas=0` | `kubectl -n expense scale statefulset/mysql --replicas=1` |
| 3a | `bash drills/traces/netem.sh expense mysql-0 30` (under load) | `bash drills/traces/netem.sh --clear expense mysql-0` |
| 3b | `bash drills/db/mysql-shell.sh -e "LOCK TABLES expenses WRITE; DO SLEEP(90); UNLOCK TABLES;"` (repeat if needed) | ends by itself |
| 4 | seed, `bash drills/db/mysql-shell.sh -e "ALTER TABLE expenses ALTER INDEX idx_expenses_user_date INVISIBLE"`, `bash drills/db/app-as-drill-user.sh list 300` | `bash drills/db/mysql-shell.sh -e "ALTER TABLE expenses ALTER INDEX idx_expenses_user_date VISIBLE"`, `bash drills/db/reset-slow-log.sh` |
| 5 | `kubectl -n expense set env deploy/backend DB_POOL_SIZE=2`, `kubectl apply -f k8s/expense/loadtest/k6-spike.yaml` | `kubectl delete -f k8s/expense/loadtest/k6-spike.yaml`, `kubectl -n expense set env deploy/backend DB_POOL_SIZE=10` |
| 6 | `bash drills/db/debug-endpoints.sh on`, `bash drills/db/drill-curl.sh "/api/debug/error" 50` | `bash drills/db/debug-endpoints.sh off` |
| 7 | `kubectl -n monitoring scale statefulset/tempo --replicas=0`, wait 5 min | `kubectl -n monitoring scale statefulset/tempo --replicas=1` |
| 8 | `kubectl apply -f drills/01-crashloop.yaml` | `kubectl delete -f drills/01-crashloop.yaml` |
| 9 | `kubectl apply -f drills/03-oomkilled.yaml` | `kubectl delete -f drills/03-oomkilled.yaml` |
| 10 | `bash drills/db/restore-mysql.sh save`, `bash drills/db/mysql-shell.sh -e "SET GLOBAL max_connections = 10"`, `kubectl apply -f drills/db/connections-hog.yaml`, `kubectl apply -f k8s/expense/loadtest/k6-smoke.yaml` | `kubectl -n expense delete pod drill-d01-connections-hog`, `kubectl -n expense delete -f k8s/expense/loadtest/k6-smoke.yaml --ignore-not-found`, `bash drills/db/restore-mysql.sh` |
| 11 | `kubectl apply -f drills/db/auth-fail.yaml` | `kubectl -n expense delete pod drill-d02-auth-fail` |
| 12 | two shells, each `bash drills/db/mysql-shell.sh`; pick two ids with `SELECT id FROM expenses ORDER BY id LIMIT 2`. A: `BEGIN; UPDATE expenses SET amount = amount WHERE id = 1;` B: `BEGIN; UPDATE expenses SET amount = amount WHERE id = 2;` A: `UPDATE expenses SET amount = amount WHERE id = 2;` (waits) B: `UPDATE expenses SET amount = amount WHERE id = 1;` (B gets ERROR 1213) | A: `COMMIT;` B: `ROLLBACK;` |
| 13 | `bash drills/db/debug-endpoints.sh on`, `bash drills/db/drill-curl.sh "/api/debug/leak?count=1" 10 POST 30` | `kubectl -n expense rollout restart deploy/backend`, `bash drills/db/debug-endpoints.sh off` |
| 14 | `bash drills/traces/netem.sh expense mysql-0 loss=100%`, `kubectl apply -f k8s/expense/loadtest/k6-smoke.yaml` | `bash drills/traces/netem.sh --clear expense mysql-0`, `kubectl -n expense delete -f k8s/expense/loadtest/k6-smoke.yaml --ignore-not-found` |
| 15 | `kubectl -n monitoring scale statefulset/loki --replicas=0`, wait 3 min | `kubectl -n monitoring scale statefulset/loki --replicas=1` |
| 16 | `bash drills/db/debug-endpoints.sh on`, `bash drills/db/drill-curl.sh "/api/debug/n-plus-one?n=150" 20` | `bash drills/db/debug-endpoints.sh off` |

The load from Step 2 keeps running in the background through all the breaks: `tail /tmp/k6.log` shows it. Breaks 10 and 14 also start a short smoke job of their own.

## Step 6: Clean up the infrastructure

Tear down in three steps, in this order: undo the drills, release the load balancer bindings from the workstation, then destroy everything from the laptop. The order matters because `terraform destroy` also deletes the workstation, so anything that needs kubectl must happen first.

**1. Workstation: undo every drill.**

```bash
cd ~/expense-infra-eks-v1.4.0
pkill -f "k6 run"                                     # stop the Step 2 load
kubectl -n expense delete deploy,job,pod,pvc -l drill=true
kubectl -n expense delete -f k8s/expense/loadtest/k6-spike.yaml --ignore-not-found
kubectl -n expense delete -f k8s/expense/loadtest/k6-smoke.yaml --ignore-not-found
drills/traces/netem.sh --clear expense mysql-0
drills/db/debug-endpoints.sh off
drills/db/restore-mysql.sh
kubectl -n monitoring scale statefulset/tempo --replicas=1
kubectl -n monitoring scale statefulset/loki --replicas=1
```

**2. Workstation: remove the TargetGroupBindings.** Each binding keeps pod IPs registered in an ALB target group, and its finalizer waits for the AWS Load Balancer Controller. Removing them while the controller still runs lets it deregister the targets cleanly, so the destroy does not hang on them.

```bash
kubectl get targetgroupbindings -A          # frontend, frontend-api (expense); grafana, prometheus, alertmanager (monitoring)
kubectl delete targetgroupbindings -A --all --wait --timeout=3m
kubectl get targetgroupbindings -A          # must print: No resources found
```

If the delete times out, save the controller's log, then clear the finalizers by hand:

```bash
kubectl -n kube-system logs deploy/aws-load-balancer-controller --tail=100 > /tmp/lbc.log
for ns in expense monitoring; do
  for t in $(kubectl -n $ns get targetgroupbindings -o name); do
    kubectl -n $ns patch $t --type=merge -p '{"metadata":{"finalizers":null}}'
  done
done
```

From here the app and Grafana are offline: the ALB has no targets.

**3. Laptop: destroy.** From `C:\learning\aiops-02\expense-infra-eks-v1.4.0\terraform`, where the Terraform state lives:

```bash
terraform destroy        # one run; EKS alone takes about 10–15 min to delete
terraform state list     # must print nothing
```

Terraform deletes in reverse order: the app manifests, the Helm releases, the namespaces with their EBS volumes, the load balancer controller and the workstation, then the cluster, the ALB, and the Loki, Tempo and ALB-log buckets (emptied first). `destroy` cannot be undone: the next class starts again with `terraform apply` from zero.