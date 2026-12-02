
# Cardinality

## Series and samples

Look at what the backend exposes on `/metrics`:

```
http_requests_total{method="GET",  route="/api/expenses", status_code="200"}  152
http_requests_total{method="GET",  route="/api/expenses", status_code="500"}    3
http_requests_total{method="POST", route="/api/expenses", status_code="201"}   41
```

One metric name, **three series**.

- **Series** = metric name + one unique combination of label values
- **Sample** = one value at one timestamp, written into a series on every scrape

```
Series {route="/api/expenses", status_code="200"}
   19:45:00 → 152
   19:45:15 → 158      ← new sample, same series
   19:45:30 → 158      ← new sample, same series
```

**The clerk and the notebooks**

Think of Prometheus as a clerk:
- Every unique label combination gets **its own notebook** (a series)
- Every 15 seconds the clerk writes **one line** in each notebook (a sample)
- All the notebooks in use stay **open on the desk**, and the desk is RAM

Writing a line is cheap. Opening a new notebook is expensive. **Prometheus memory is driven by the number of notebooks (series), not the number of lines (samples).**

---

## Labels multiply

Count the possible values of each label:

| Label | Values | Count |
|---|---|---|
| `method` | GET, POST, PUT, DELETE | 4 |
| `route` | /api/expenses, /api/expenses/:id, /health, unmatched … | 10 |
| `status_code` | 200, 201, 400, 404, 500 | 5 |

```
4 × 10 × 5                     =         200 series
4 × 10 × 5 × user_id (10,000)  =   2,000,000 series
```

Adding one label doesn't **add** series, it **multiplies** them. This is a **cardinality explosion**.

**Cardinality = the number of unique series.**

### Good labels and bad labels

| Bounded (safe) | Unbounded (dangerous) |
|---|---|
| `method`, `status_code` | `user_id`, `email`, `phone` |
| `route` as a template: `/api/expenses/:id` | raw URL: `/api/expenses/8231` |
| `job`, `instance`, `tier`, `env` | `request_id`, `session_id`, `trace_id` |
| `le` (histogram buckets) | error message text, SQL text, timestamps |

**Rule:** if you can't write every possible value on the whiteboard, it is not a label.
Per-user or per-request detail belongs in **logs (Loki)** or **traces (Tempo)**, not in metrics.

### Two kinds of problems

1. **High cardinality:** too many series at the same time (`user_id`)
2. **Churn:** each scrape looks small, but label values keep **changing** (`request_id`, Kubernetes pod names). New series keep being created and the old ones stay in memory.

---

## How Prometheus stores data

```
            scrape every 15s
                   │
                   ▼
 ┌──────────── HEAD (RAM) ────────────────┐
 │  last ~2–3 hours                       │
 │  every active series: labels + index   │
 │  + recent samples in chunks            │
 └────────────────────────────────────────┘
        │ written at the same time                  │ every ~2 hours
        ▼                                            ▼
   WAL on disk                              Blocks on disk
   (crash recovery)                         (/var/lib/prometheus/01J…)
                                            older data, up to retention
```

- **Head:** recent data in RAM, fast to write and query
- **Chunk:** each series' samples are packed into chunks of up to **120 samples** (at 15 s that's ~30 minutes), compressed to ~1–2 bytes per sample
- **WAL:** a copy on disk so the head can be rebuilt after a crash
- **Compaction:** when the head spans ~3 hours, the oldest 2 hours are written to a **block** on disk and removed from RAM. Series with no new samples are removed from the head at this point, and not before.

**Desk and cupboard:** the desk (RAM) holds the last ~3 hours. Every 2 hours the oldest pages are filed into the cupboard (disk). The desk stays the same size, and the cupboard holds the history.

---

## Measure your Prometheus today

Run each query and **note the numbers**. You'll compare them after the bomb.

```promql
# Series in RAM right now
prometheus_tsdb_head_series

# Prometheus server memory (MB)
process_resident_memory_bytes{job="prometheus"} / 1024 / 1024

# Active series per job
count by (job) ({__name__=~".+"})

# Top 10 metrics by series count
topk(10, count by (__name__) ({__name__=~".+"}))

# Samples each target returned in its last scrape
sort_desc(scrape_samples_scraped)
```

### Reading the results

**`process_resident_memory_bytes`** is the RAM of the **process that reports it**:
- `job="prometheus"` → the Prometheus server (scraping, head, rules, queries)
- `job="node"` → the node_exporter process, **not** the VM
- For the VM's real memory use: `node_memory_MemTotal_bytes - node_memory_MemAvailable_bytes`

**`__name__`** is the metric name stored as a hidden label. `{__name__=~".+"}` selects every series. `count by (__name__)` counts series per metric name.

**`scrape_samples_scraped` vs `count by (job)`:**

| | `scrape_samples_scraped` | `count by (job) ({__name__=~".+"})` |
|---|---|---|
| Counts | What the target **sent** | What Prometheus **stored** |
| Per | Target | Job (all targets added together) |
| Relabeling | Before | After |
| Includes `up`, `scrape_*`, recording rules | No | Yes |

### TSDB Status page

Open `http://<monitoring-vm>:9090/tsdb-status`.

| Field | Meaning |
|---|---|
| Number of Series | Same as `prometheus_tsdb_head_series` |
| Number of Chunks | Chunks in the head, roughly series × (head hours × 2) |
| Number of Label Pairs | Unique `name="value"` pairs. This is the size of the index |
| Current Min / Max Time | Time range held in RAM (UTC) |

Below that are tables for top metrics, top label names by **value count**, and top label pairs. A cardinality problem shows up here first.

Same data from the command line:
```bash
curl -s localhost:9090/api/v1/status/tsdb | jq '.data.seriesCountByMetricName[:5]'
curl -s localhost:9090/api/v1/status/tsdb | jq '.data.labelValueCountByLabelName[:5]'
```

**Try it:** note Min Time and Number of Chunks now, and again after the next compaction. What changes, and what doesn't?

---

## Is our app safe?

The backend records `route` as a **template**, not the raw URL. Let's check that instead of trusting it.

Before:
```promql
count(http_requests_total)
count by (route) (http_requests_total)
```

Hit 700 different URLs:
```bash
for i in $(seq 1 500); do curl -s -o /dev/null https://expense.daws90s.shop/api/expenses/$i; done
for i in $(seq 1 200); do curl -s -o /dev/null https://expense.daws90s.shop/random-$RANDOM; done
```

Wait 30 seconds and run the queries again.

**Observe:** did the series count go up by 700? Which `route` values appeared?

---

## Build the cardinality bomb

A small exporter that behaves like a badly instrumented app: a counter with a `user_id` label. We control it live with two files.

On the **monitoring VM**:

```bash
sudo mkdir -p /opt/cardinality-bomb /etc/cardinality-bomb
echo 10 | sudo tee /etc/cardinality-bomb/users     # number of user_id values
echo 0  | sudo tee /etc/cardinality-bomb/churn     # 1 = user_ids change every 15s

sudo tee /opt/cardinality-bomb/bomb.py > /dev/null <<'PY'
#!/usr/bin/env python3
# Cardinality bomb: a deliberately badly designed exporter for the lab.
import http.server, time

USERS_FILE = "/etc/cardinality-bomb/users"
CHURN_FILE = "/etc/cardinality-bomb/churn"

def read_int(path, default):
    try:
        with open(path) as f:
            return int(f.read().strip())
    except Exception:
        return default

class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != "/metrics":
            self.send_response(404); self.end_headers(); return
        n = read_int(USERS_FILE, 10)
        churn = read_int(CHURN_FILE, 0)
        offset = int(time.time() // 15) * n if churn else 0
        now = int(time.time())
        out = [
            "# HELP expense_api_requests_by_user_total Requests per user. BAD DESIGN, lab only.",
            "# TYPE expense_api_requests_by_user_total counter",
        ]
        for i in range(n):
            uid = offset + i
            out.append('expense_api_requests_by_user_total{user_id="u%d",route="/api/expenses"} %d' % (uid, now % 100000 + i))
        body = ("\n".join(out) + "\n").encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; version=0.0.4")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass

http.server.ThreadingHTTPServer(("0.0.0.0", 9200), Handler).serve_forever()
PY

sudo tee /etc/systemd/system/cardinality-bomb.service > /dev/null <<'UNIT'
[Unit]
Description=Cardinality bomb (lab only)
After=network.target

[Service]
User=nobody
ExecStart=/usr/bin/python3 /opt/cardinality-bomb/bomb.py
Restart=on-failure

[Install]
WantedBy=multi-user.target
UNIT

sudo systemctl daemon-reload
sudo systemctl enable --now cardinality-bomb
sudo systemctl status cardinality-bomb --no-pager
```

Check it:
```bash
curl -s localhost:9200/metrics | grep -v '^#' | wc -l     # 10
curl -s localhost:9200/metrics | tail -3                  # u7, u8, u9
```

Add a scrape job. First confirm which config file the service uses:
```bash
systemctl cat prometheus | grep config.file
```

Add under `scrape_configs:`:
```yaml
  - job_name: cardinality-bomb
    static_configs:
      - targets: ['localhost:9200']
        labels:
          tier: monitoring
```

Validate and reload:
```bash
sudo /opt/prometheus/promtool check config /etc/prometheus/prometheus.yml
curl -X POST localhost:9090/-/reload
```

Verify:
```promql
up{job="cardinality-bomb"}                       # 1
count(expense_api_requests_by_user_total)        # 10
```

---

## Drill 1: the explosion

Put these on one graph (range 15m):
```promql
prometheus_tsdb_head_series
process_resident_memory_bytes{job="prometheus"} / 1024 / 1024
scrape_duration_seconds{job="cardinality-bomb"}
```

Increase users one step at a time. Wait 1–2 minutes after each step and fill in the table:

```bash
echo 1000  | sudo tee /etc/cardinality-bomb/users
echo 5000  | sudo tee /etc/cardinality-bomb/users
echo 10000 | sudo tee /etc/cardinality-bomb/users
```

| Users | head_series | Prometheus RSS (MB) | Label pairs (TSDB Status) |
|---|---|---|---|
| 10 | | | |
| 1,000 | | | |
| 5,000 | | | |
| 10,000 | | | |

### Cost of one series

```
(RSS at 10,000 − RSS at 10)  ÷  (series at 10,000 − series at 10)  =  MB per series  → × 1024 = KB
```

Or let PromQL do it (set the offset to a time **before** you increased users):
```promql
(
  process_resident_memory_bytes{job="prometheus"}
  - process_resident_memory_bytes{job="prometheus"} offset 10m
)
/
(
  prometheus_tsdb_head_series
  - prometheus_tsdb_head_series offset 10m
)
/ 1024
```

For a steadier number, use `go_memstats_heap_inuse_bytes{job="prometheus"}` in place of RSS.

**Paper estimate vs measured:**

| | Bytes |
|---|---|
| Label text `__name__` + `user_id="u5"` + `route="/api/expenses"` | ~70 |
| 2 hours of samples (480 × ~1.5 bytes) | ~700 |
| **Paper total** | **~1 KB** |
| **Measured** | **____ KB** |

Why is the measured number higher? (Hint: index entries, the series object, the open chunk, Go garbage collection.)

Scale it up: **2,000,000 series × your number = ____ GB.** Our monitoring VM has 2 GB.

### Find the culprit, as if you didn't know

1. `topk(10, count by (__name__) ({__name__=~".+"}))` → which metric?
2. TSDB Status → label names by value count → which label?
3. `count by (job) ({__name__=~".+"})` → which job, and which team owns it?
4. How many different values does the label have?
   ```promql
   count(count by (user_id) (expense_api_requests_by_user_total))
   ```

---

## Drill 2: churn

Reset to 500 users, then turn churn on:
```bash
echo 500 | sudo tee /etc/cardinality-bomb/users
echo 1   | sudo tee /etc/cardinality-bomb/churn
```

**What changes:**

| | Churn OFF | Churn ON |
|---|---|---|
| user_ids each scrape | u0 … u499, always the same | a **new** set every 15 s |
| What Prometheus does | appends a sample to existing series | creates 500 **new** series |
| Old series | still updated | never updated again, but still in RAM |

Watch:
```promql
scrape_samples_scraped{job="cardinality-bomb"}           # stays at 500
scrape_series_added{job="cardinality-bomb"}              # ~500 every scrape
rate(prometheus_tsdb_head_series_created_total[5m])      # new series per second
prometheus_tsdb_head_series                              # keeps climbing
```

**Observe:** if you only watched `scrape_samples_scraped`, would you notice anything wrong?

Turn churn off:
```bash
echo 0 | sudo tee /etc/cardinality-bomb/churn
```

Graph these two together:
```promql
prometheus_tsdb_head_series                  # everything in RAM
sum(count by (job) ({__name__=~".+"}))       # only active series
```

**Observe:** the problem has stopped, so why doesn't `prometheus_tsdb_head_series` come down? When will it? Would restarting Prometheus help? (Think about the WAL.)

**Where churn happens in real life:** Kubernetes pod restarts and deploys (`pod` label), autoscaling VMs (`instance`), `request_id` / `session_id` labels, short-lived CI and batch jobs.

---

## Guardrail: `sample_limit`

Set users to 10,000 (churn off) and add limits to the job:

```yaml
  - job_name: cardinality-bomb
    sample_limit: 5000
    label_limit: 30
    label_value_length_limit: 200
    static_configs:
      - targets: ['localhost:9200']
        labels:
          tier: monitoring
```

```bash
sudo /opt/prometheus/promtool check config /etc/prometheus/prometheus.yml && curl -X POST localhost:9090/-/reload
```

| Setting | Limits |
|---|---|
| `sample_limit` | Samples in **one scrape** of **one target** |
| `label_limit` | Number of labels on one series |
| `label_value_length_limit` | Characters in one label value |

Check the Targets page and run:
```promql
up{job="cardinality-bomb"}
prometheus_target_scrapes_exceeded_sample_limit_total
count(expense_api_requests_by_user_total)
```
Also run `curl localhost:9200/metrics` on the VM. Is the bomb actually down?

**Discuss:**
- Prometheus is protected. What did we lose?
- With churn ON at 500 users, would `sample_limit: 5000` have stopped the churn?

---

## Fixing it: `drop` vs `labeldrop`

**Option A: drop the metric**
```yaml
    metric_relabel_configs:
      - source_labels: [__name__]
        regex: expense_api_requests_by_user_total
        action: drop
```
Reload. Compare:
```promql
up{job="cardinality-bomb"}
scrape_samples_scraped{job="cardinality-bomb"}
scrape_samples_post_metric_relabeling{job="cardinality-bomb"}
```

**Option B: drop only the `user_id` label**
```yaml
    metric_relabel_configs:
      - regex: user_id
        action: labeldrop
```
Reload and check:
```promql
rate(prometheus_target_scrapes_sample_duplicate_timestamp_total[5m])
expense_api_requests_by_user_total
```

**Discuss:** after removing `user_id`, how many series have identical labels? Can relabeling add their values together? Is the stored number correct?

**Remember:** relabeling can **remove** data, but it can't **aggregate** it. The real fix is in the application code.

Leave Option A in place for the remote write section.

---

## Alerts for cardinality

Add to your rules file (thresholds for this lab):

```yaml
groups:
  - name: cardinality_rules
    rules:
      - alert: PrometheusHeadSeriesHigh
        expr: prometheus_tsdb_head_series > 20000
        for: 5m
        labels:
          severity: warning
        annotations:
          summary: "Prometheus has {{ $value }} series in memory"
          description: "Check Status → TSDB Status for the top metric and label."

      - alert: PrometheusSeriesChurnHigh
        expr: rate(prometheus_tsdb_head_series_created_total[10m]) > 50
        for: 10m
        labels:
          severity: warning
        annotations:
          summary: "Creating {{ $value | humanize }} new series/sec. Possible churn."

      - alert: ScrapeSampleLimitHit
        expr: increase(prometheus_target_scrapes_exceeded_sample_limit_total[5m]) > 0
        labels:
          severity: warning
        annotations:
          summary: "A target exceeded sample_limit and is being dropped"
```

Remove the limit and the drop rule, push the bomb to 10,000 again, and watch `PrometheusHeadSeriesHigh` go **Inactive → Pending → Firing**.

---

## Side note: `exported_` labels

Your EC2 service discovery adds a `name` label to every target. Some exporters (Grafana, for example) have their own `name` label. When the two clash, Prometheus keeps yours and renames the exporter's to **`exported_name`**.

```promql
count by (job, __name__) ({exported_name!=""})
```

To avoid it, use a specific target label such as `ec2_name` in place of `name`.

---

# Remote Write

## Why remote write

Our Prometheus has three limits:
1. **Retention:** 15 days. SLO reports need 30 days, and audits need a year.
2. **One VM:** if the monitoring VM dies, the history dies with it.
3. **One view:** 10 AWS accounts × 5 clusters = 50 Prometheus UIs to check.

**Remote write:** Prometheus scrapes locally as usual, and also streams a copy of every sample to a central store over HTTP.

```
 ┌──── monitoring VM (edge) ─────────────┐          ┌──── central store ────────────┐
 │ scrape → WAL → TSDB (15d, local)      │          │ Prometheus receiver (lab)     │
 │           │                           │  HTTP    │ Mimir / Thanos / VictoriaM.   │
 │           └─► remote_write queue ─────┼────────► │ Amazon Managed Prometheus     │
 │               (shards, retries)       │  POST    │ Grafana Cloud                 │
 └───────────────────────────────────────┘          └───────────────────────────────┘
```

**Branch office and head office**
- Each branch (Prometheus) keeps its own day book (local TSDB)
- A courier carries a copy to head office (remote write)
- Head office keeps the records for years and sees all branches together
- If the courier can't reach head office, papers wait in a tray (the **WAL**). The tray only holds ~2 hours.

**Key points**
- Remote write reads from the **WAL**, which is why it can catch up after a short outage
- **`external_labels`** say who sent the data (`cluster`, `env`). Without them, two clusters' series collide in the central store.
- Every series sent costs storage, and in SaaS, money. **`write_relabel_configs`** decides what gets sent.

**Remote write vs federation**

| | Federation | Remote write |
|---|---|---|
| Direction | Central **pulls** `/federate` | Edge **pushes** |
| Typical use | A few aggregated series | All or most raw data |
| During an outage | Missed scrapes = gaps | WAL buffers, then catches up |
| Used for | Small setups | Long-term storage (Mimir, Thanos, AMP) |

---

## Start a central Prometheus (receiver)

In production this would be Mimir, Thanos or AMP. In the lab we run a **second Prometheus on the same VM, port 9095**, with the receiver turned on.

```bash
systemctl cat prometheus | grep -E 'User|ExecStart'   # confirm the service user and binary path

sudo mkdir -p /etc/prometheus-central /var/lib/prometheus-central
sudo chown prometheus:prometheus /var/lib/prometheus-central

sudo tee /etc/prometheus-central/prometheus.yml > /dev/null <<'YAML'
global:
  scrape_interval: 15s
scrape_configs:
  - job_name: prometheus-central
    static_configs:
      - targets: ['localhost:9095']
YAML

sudo tee /etc/systemd/system/prometheus-central.service > /dev/null <<'UNIT'
[Unit]
Description=Prometheus central (remote write receiver, lab)
After=network-online.target

[Service]
User=prometheus
ExecStart=/opt/prometheus/prometheus \
  --config.file=/etc/prometheus-central/prometheus.yml \
  --storage.tsdb.path=/var/lib/prometheus-central \
  --storage.tsdb.retention.time=90d \
  --web.listen-address=:9095 \
  --web.enable-remote-write-receiver \
  --web.enable-lifecycle
Restart=on-failure

[Install]
WantedBy=multi-user.target
UNIT

sudo systemctl daemon-reload
sudo systemctl enable --now prometheus-central
sudo systemctl status prometheus-central --no-pager
curl -s localhost:9095/-/ready
```

Open the UI: allow port 9095 from your IP in the monitoring VM security group, or use a tunnel:
```bash
ssh -L 9095:localhost:9095 ec2-user@<monitoring-vm-public-ip>
```

Run `up` on central (`:9095`). What do you see?

---

## Turn on remote write

Edit `/etc/prometheus/prometheus.yml`. Add `external_labels` **inside your existing `global:` block** (don't create a second one), and add `remote_write:` at the top level:

```yaml
global:
  scrape_interval: 15s
  external_labels:
    cluster: expense-vm
    env: lab

remote_write:
  - name: central
    url: http://localhost:9095/api/v1/write
    queue_config:
      capacity: 10000
      max_shards: 10
      max_samples_per_send: 2000
      batch_send_deadline: 5s
    write_relabel_configs:
      - source_labels: [__name__]
        regex: 'go_.*|expense_api_requests_by_user_total'
        action: drop
```

```bash
sudo /opt/prometheus/promtool check config /etc/prometheus/prometheus.yml
curl -X POST localhost:9090/-/reload
```

Run on **central** (`:9095`):
```promql
up
count by (job) ({__name__=~".+"})
count({__name__=~"go_.*"})
sli:availability:ratio_rate30d
ALERTS
```

**Compare:** run `up` on `:9090` and on `:9095`. Which one has the `cluster` label? Why?

| Setting | Decides |
|---|---|
| `metric_relabel_configs` (in a scrape job) | What is **stored locally** |
| `write_relabel_configs` (in remote_write) | What is **sent** to central |

---

## Is remote write healthy?

List the remote-write metrics your Prometheus actually exposes:
```bash
curl -s localhost:9090/metrics | grep '^prometheus_remote_storage' | cut -d'{' -f1 | sort -u
```

Run on the **main** Prometheus (`:9090`):

```promql
# Samples per second sent
rate(prometheus_remote_storage_samples_total{remote_name="central"}[1m])

# Problems
rate(prometheus_remote_storage_samples_failed_total[1m])
rate(prometheus_remote_storage_samples_retried_total[1m])
rate(prometheus_remote_storage_samples_dropped_total[1m])

# Backlog and parallel senders
prometheus_remote_storage_samples_pending
prometheus_remote_storage_shards

# Lag in seconds: newest sample in the WAL minus newest sample sent
prometheus_remote_storage_highest_timestamp_in_seconds
  - ignoring(remote_name, url) group_right
prometheus_remote_storage_queue_highest_sent_timestamp_seconds
```

**Healthy looks like:** lag of a few seconds, failed = 0, shards 1–2.

---

## Drill 3: central goes down

Graph **lag**, **pending**, **failed** and **retried** (range 30m). Then:

```bash
sudo systemctl stop prometheus-central
```

Wait 5–10 minutes. Meanwhile:
```bash
journalctl -u prometheus -f
```
Read the error message. What does it tell you?

**Observe:**
- How does the lag graph move?
- Do local queries, alerts and Grafana still work?

Start it again:
```bash
sudo systemctl start prometheus-central
```

**Observe:**
- What happens to `prometheus_remote_storage_shards`?
- How long does the lag take to return to normal?
- On central, graph `up{job="node"}` over the last 30 minutes. Is there a gap during the outage?

**Discuss:** what if central stays down for 6 hours?

Add alerts:
```yaml
  - name: remote_write_rules
    rules:
      - alert: RemoteWriteBehind
        expr: |
          (prometheus_remote_storage_highest_timestamp_in_seconds
            - ignoring(remote_name, url) group_right
           prometheus_remote_storage_queue_highest_sent_timestamp_seconds) > 120
        for: 5m
        labels:
          severity: warning
        annotations:
          summary: "Remote write to {{ $labels.remote_name }} is {{ $value | humanizeDuration }} behind"

      - alert: RemoteWriteFailing
        expr: rate(prometheus_remote_storage_samples_failed_total[5m]) > 0
        for: 5m
        labels:
          severity: warning
```

---

## Drill 4: the bomb meets remote write

1. Remove the bomb from `write_relabel_configs` (keep `go_.*`), and remove the bomb's `drop` rule and `sample_limit` from its scrape job. Reload.
2. `echo 10000 | sudo tee /etc/cardinality-bomb/users`
3. On main: watch `rate(prometheus_remote_storage_samples_total[1m])` and `prometheus_remote_storage_shards`.
4. On central: watch `prometheus_tsdb_head_series`.
5. Put the bomb back into `write_relabel_configs` and reload. What happens on central? What about local?

**Discuss:** Grafana Cloud and Amazon Managed Prometheus charge for what you send. What would step 4 look like on the monthly bill?

Clean up:
```bash
echo 10 | sudo tee /etc/cardinality-bomb/users
# remove completely:
# sudo systemctl disable --now cardinality-bomb   (then remove the scrape job and reload)
```

---

## Remote write in production

| Option | What it is | Where it fits |
|---|---|---|
| Prometheus receiver (this lab) | `--web.enable-remote-write-receiver` | Learning, small setups |
| Prometheus Agent mode (`--agent`) | Scrape + remote write only, small footprint | The edge, in each cluster or account |
| Grafana Mimir / Thanos / VictoriaMetrics | Scalable, long-term storage on S3 | Self-hosted central store |
| Amazon Managed Prometheus (AMP) | AWS-managed, Mimir-compatible | AWS environments |

AMP example (coming in the EKS module):
```yaml
remote_write:
  - url: https://aps-workspaces.<region>.amazonaws.com/workspaces/<ws-id>/api/v1/remote_write
    sigv4:
      region: <region>
```

Prometheus 3.x also supports **Remote Write 2.0** (`protobuf_message: io.prometheus.write.v2.Request`): smaller payloads, and it carries metadata. Use it only when the receiver supports it.

**The big picture:** many accounts × many clusters → a Prometheus agent in each → one long-term store on S3.

---
