# Grafana Mimir on the LTS VM — Installation (v1.5)

**Before you start:** `expense-infra-vm-v1.5` is applied. Terraform has created:
- the monitoring VM (edge Prometheus, 15-day retention, `cluster="expense-vm"` external label)
- an **empty LTS VM** `expense-lts` (t3.medium, expense VPC, node_exporter only)
- the security group rules: 9009 and 9100 from the monitoring VM to the LTS VM, 9093 from the LTS VM to Alertmanager

This document does the rest **by hand**: S3 bucket, IAM role, Mimir, remote write, the 30-day SLO rules and the 30-day dashboard.

Get the values you need:
```bash
terraform output lts_private_ip
terraform output lts_public_ip
terraform output mimir_push_url
terraform output mimir_query_url
```

Placeholders used below:

| Placeholder | Value |
| --- | --- |
| `<bucket>` | your bucket name, e.g. `expense-mimir-<your-name>` |
| `<region>` | `us-east-1` |
| `<lts-ip>` | `lts_private_ip` |
| `<monitoring-ip>` | monitoring VM **private** IP |
| `<grafana-password>` | Grafana admin password |
| Tenant ID | **`expense-vm`** (sent as the `X-Scope-OrgID` header) |

### Tenant: `expense-vm`

Mimir is **multi-tenant**: every write and every query belongs to a tenant, named by the HTTP header **`X-Scope-OrgID`**. This lab uses one tenant, **`expense-vm`**, set in every place that talks to Mimir:

| Who talks to Mimir | How the tenant is sent |
| --- | --- |
| Prometheus `remote_write` | `headers: { X-Scope-OrgID: expense-vm }` (Step 6) |
| Grafana datasource | Custom HTTP header `X-Scope-OrgID: expense-vm` (Step 7) |
| `curl` to `/prometheus/api/...` | `-H 'X-Scope-OrgID: expense-vm'` |
| `mimirtool` | `--id=expense-vm` |

A request **without** the header is rejected with `401 no org id`. Endpoints that are about Mimir itself, not tenant data (`/ready`, `/services`, `/config`, `/metrics`, `/ingester/ring`, `/distributor/all_user_stats`), need no header.

To avoid typing it every time on the VMs:
```bash
echo "export MIMIR_TENANT=expense-vm" >> ~/.bashrc && source ~/.bashrc
```

---

## What we are building

```
 Monitoring VM (edge)                          LTS VM (expense-lts)                      S3
 ┌──────────────────────────────┐   push     ┌────────────────────────────┐  2h blocks ┌──────────┐
 │ Prometheus  15d              │──────────► │ Mimir :9009                │──────────► │ <bucket> │
 │   burn-rate alerts (5m..6h)  │  :9009     │  distributor → ingester    │            │ blocks/  │
 │   15d SLI / budget-spent     │            │  querier, store-gateway    │ ◄───────── │ ruler/   │
 │ Alertmanager :9093  ◄────────┼────────────│  compactor (retention 400d)│            └──────────┘
 │ Grafana :3000 ──── queries ──┼──────────► │  ruler: 30d SLO, SLA rules │   IAM role, no keys
 └──────────────────────────────┘            └────────────────────────────┘
```

| Question | Answered by |
| --- | --- |
| Are we burning budget **right now**? (5m+1h, 30m+6h) | Edge Prometheus |
| How did the **last 15 days** go? | Edge Prometheus |
| **30-day** SLO, error budget, **SLA**, last month vs this month | **Mimir** |

---

## Step 1 — S3 bucket

Console: **S3 → Create bucket**
- Name: `<bucket>` (globally unique)
- Region: `<region>`
- Block all public access: **on**
- Versioning: off

Or the CLI (from your laptop):
```bash
aws s3api create-bucket --bucket <bucket> --region us-east-1
aws s3api put-public-access-block --bucket <bucket> \
  --public-access-block-configuration BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
```
(For any region other than `us-east-1`, add `--create-bucket-configuration LocationConstraint=<region>`.)

---

## Step 2 — IAM policy, role, and attach it to the LTS VM

**Policy** `expense-mimir-s3` (IAM → Policies → Create → JSON):
```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": ["s3:ListBucket"],
      "Resource": "arn:aws:s3:::<bucket>"
    },
    {
      "Effect": "Allow",
      "Action": ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"],
      "Resource": "arn:aws:s3:::<bucket>/*"
    }
  ]
}
```

**Role** `expense-mimir-role` (IAM → Roles → Create): trusted entity **AWS service → EC2**, attach `expense-mimir-s3`. The console also creates an instance profile with the same name.

**Attach it to the VM:** EC2 → Instances → `expense-lts` → **Actions → Security → Modify IAM role** → `expense-mimir-role` → Update.

Terraform ignores this attribute on the LTS VM, so a later `terraform apply` won't remove it.

**Check from the LTS VM** (`ssh ec2-user@<lts public ip>`):
```bash
hostname -I                              # must be 10.0.x.x (expense VPC), never 172.31.x.x
aws sts get-caller-identity              # Arn shows assumed-role/expense-mimir-role/...
aws s3 ls s3://<bucket>                  # empty output, no error
```

---

## Step 3 — Install Mimir

On the **LTS VM**, become root first, as a **separate** command (skip it if your prompt already says `root@`; running `sudo -i` inside a pasted block opens a new shell that swallows the lines after it):
```bash
sudo -i
```
Then:
```bash
MIMIR_VERSION=3.2.4

getent group mimir >/dev/null || groupadd --system mimir
id mimir >/dev/null 2>&1 || useradd --system --no-create-home --shell /sbin/nologin -g mimir mimir
usermod -g mimir mimir                     # make sure the primary group is mimir
id mimir                                   # uid=… gid=…(mimir) groups=…(mimir)
mkdir -p /opt/mimir-${MIMIR_VERSION} /etc/mimir /var/lib/mimir
curl -fL -o /opt/mimir-${MIMIR_VERSION}/mimir \
  https://github.com/grafana/mimir/releases/download/mimir-${MIMIR_VERSION}/mimir-linux-amd64
curl -fL -o /opt/mimir-${MIMIR_VERSION}/mimirtool \
  https://github.com/grafana/mimir/releases/download/mimir-${MIMIR_VERSION}/mimirtool-linux-amd64
chmod +x /opt/mimir-${MIMIR_VERSION}/mimir /opt/mimir-${MIMIR_VERSION}/mimirtool
ln -sfn /opt/mimir-${MIMIR_VERSION} /opt/mimir
ln -sfn /opt/mimir/mimirtool /usr/local/bin/mimirtool
chown -R mimir:mimir /var/lib/mimir

/opt/mimir/mimir --version
file /opt/mimir/mimir            # must say: ELF 64-bit LSB executable, x86-64
```

If a download fails, open https://github.com/grafana/mimir/releases and check the release tag and asset names.

Don't add `2>/dev/null || true` to these commands. If `useradd` fails (for example because a `mimir` group already exists and `-g` is missing), you want to see the error now, not when the service refuses to start. `id mimir` must print a user before you continue.

---

## Step 4 — Configure Mimir

`/etc/mimir/mimir.yml`: replace `<bucket>`, `<region>` and `<monitoring-ip>`.

Paste the `cat > … <<'YAML'` block **on its own**, from `cat` down to the closing `YAML` line, and press Enter. Then check the file with `cat /etc/mimir/mimir.yml` **before** running the next commands. A heredoc pasted together with the commands after it can get mixed up.

```bash
cat > /etc/mimir/mimir.yml <<'YAML'
# Multi-tenancy ON: every request must carry X-Scope-OrgID. Our tenant: expense-vm
multitenancy_enabled: true

server:
  http_listen_port: 9009
  log_level: info

# Default would be ./metrics-activity.log (relative to the working directory)
activity_tracker:
  filepath: /var/lib/mimir/metrics-activity.log

# Optional: don't send anonymous usage statistics to Grafana Labs
usage_stats:
  enabled: false

# One S3 bucket, separated by prefixes
common:
  storage:
    backend: s3
    s3:
      endpoint: s3.<region>.amazonaws.com
      region: <region>
      bucket_name: <bucket>

blocks_storage:
  storage_prefix: blocks
  tsdb:
    dir: /var/lib/mimir/tsdb               # ingester head + WAL (local disk)
  bucket_store:
    sync_dir: /var/lib/mimir/tsdb-sync     # store-gateway index cache (local disk)

ruler_storage:
  storage_prefix: ruler

alertmanager_storage:
  storage_prefix: alertmanager

compactor:
  data_dir: /var/lib/mimir/compactor
  sharding_ring:
    kvstore:
      store: memberlist

distributor:
  ring:
    instance_addr: 127.0.0.1
    kvstore:
      store: memberlist

ingester:
  ring:
    instance_addr: 127.0.0.1
    kvstore:
      store: memberlist
    replication_factor: 1                  # one ingester in the lab, 3 in production

store_gateway:
  sharding_ring:
    replication_factor: 1

ruler:
  rule_path: /var/lib/mimir/rules
  alertmanager_url: http://<monitoring-ip>:9093

limits:
  compactor_blocks_retention_period: 400d  # 13 months + margin: compare a month with the same month last year
YAML
chown root:mimir /etc/mimir/mimir.yml
chmod 0640 /etc/mimir/mimir.yml
```

systemd unit (`WorkingDirectory` matters: without it Mimir tries to write files into `/`):
```bash
cat > /etc/systemd/system/mimir.service <<'UNIT'
[Unit]
Description=Grafana Mimir (monolithic)
After=network-online.target
Wants=network-online.target

[Service]
User=mimir
Group=mimir
WorkingDirectory=/var/lib/mimir
ExecStart=/opt/mimir/mimir --config.file=/etc/mimir/mimir.yml
Restart=on-failure
RestartSec=5
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload
systemctl enable --now mimir
journalctl -u mimir -f          # Ctrl+C once it settles
```

---

## Step 5 — Check Mimir

```bash
curl -v localhost:9009/ready          # "ready" (can take 30–60 s)
curl localhost:9009/services          # every module Running: distributor, ingester, querier,
                                      # query-frontend, store-gateway, compactor, ruler ...
curl localhost:9009/config | grep -E 'bucket_name|retention_period|alertmanager_url'
```

From the **monitoring VM**:
```bash
curl -v http://<lts-ip>:9009/ready
```

| Error in `journalctl -u mimir` | Cause | Fix |
| --- | --- | --- |
| `open ./metrics-activity.log: permission denied` | No working directory | `WorkingDirectory=/var/lib/mimir` + `activity_tracker.filepath` (both above) |
| `Start request repeated too quickly` | systemd restart limit after fast crashes | Fix the real error, then `systemctl reset-failed mimir && systemctl restart mimir` |
| `AccessDenied` / `NoCredentialProviders` | Role not attached, or wrong bucket in the policy | Step 2 checks |
| `yaml: line N` | Indentation | Fix line N. Never paste YAML into vim with auto-indent on |
| Monitoring VM gets `timeout` on 9009 | VM in the wrong VPC, or the SG rule is missing | `hostname -I` on the LTS VM; check `expense-lts-sg` |

---

## Step 6 — Turn on remote write

### 6a. By hand first (to see what changes)

On the **monitoring VM**, `/etc/prometheus/prometheus.yml` already has (v1.5):
```yaml
global:
  external_labels:
    cluster: expense-vm
    env: lab
```

Add at the top level:
```yaml
remote_write:
  - name: mimir
    url: http://<lts-ip>:9009/api/v1/push
    headers:
      X-Scope-OrgID: expense-vm
    queue_config:
      capacity: 10000
      max_shards: 10
      max_samples_per_send: 2000
    write_relabel_configs:
      - source_labels: [__name__]
        regex: 'go_.*'
        action: drop
```
```bash
sudo /opt/prometheus/promtool check config /etc/prometheus/prometheus.yml
curl -X POST localhost:9090/-/reload
journalctl -u prometheus --since "2 min ago" | grep -iE "remote|error"
```

Also scrape the LTS VM itself. First check whether EC2 service discovery already picks up its node_exporter:
```promql
up{instance="<lts-ip>:9100"}
```
- **1** → the `node` job already scrapes it (v1.5 tags it like the other VMs). Add only the `mimir` job below.
- **No result** → add both jobs.

Under `scrape_configs:`:
```yaml
  # Mimir's own metrics (cortex_*, ingester series, push latency …)
  - job_name: mimir
    static_configs:
      - targets: ['<lts-ip>:9009']
        labels:
          tier: lts
          component: mimir
          project: expense
          name: expense-lts

  # Only if EC2 SD doesn't already scrape the LTS VM's node_exporter
  - job_name: node-lts
    static_configs:
      - targets: ['<lts-ip>:9100']
        labels:
          tier: lts
          component: mimir
          project: expense
          name: expense-lts
```
```bash
sudo /opt/prometheus/promtool check config /etc/prometheus/prometheus.yml
curl -X POST localhost:9090/-/reload
```
```promql
up{tier="lts"}                     # every LTS target = 1
cortex_ingester_memory_series      # series in Mimir's ingester
```

This edit is **temporary**: the next `terraform apply` that touches the monitoring config replaces `prometheus.yml`.

### 6b. Make it permanent (Terraform)

In your v1.5 repo, `terraform.tfvars`:
```hcl
enable_remote_write = true
```
```bash
terraform apply
```
Terraform renders the same `remote_write` block, adds a `mimir` scrape job (Mimir's own metrics) and provisions a Grafana datasource **`Mimir`** (uid `mimir`). Only the monitoring config steps change; no VM is replaced.

---

## Step 7 — Grafana datasource with uid `mimir`

The 30-day dashboard (Step 10) looks for a datasource with **uid `mimir`**. If that uid doesn't exist, Grafana **silently uses the default datasource (the edge Prometheus)** instead, with no error.

If you did 6b, Terraform already created it: just run the check below.

**First, list what exists** (monitoring VM):
```bash
curl -s -u admin:<grafana-password> http://localhost:3000/api/datasources | jq '.[] | {name, uid, url}'
```
- `uid: "mimir"` pointing at `http://<lts-ip>:9009/prometheus` → done, go to Step 8.
- A Mimir datasource with a **random uid** (e.g. `prometheus-1`, created in the UI) → delete it first:
  ```bash
  curl -u admin:<grafana-password> -X DELETE http://localhost:3000/api/datasources/uid/<random-uid>
  ```
- Nothing for Mimir → create it.

**Create it with the fixed uid** (don't create it from the UI: the UI can't set the uid):
```bash
curl -f -u admin:<grafana-password> -H 'Content-Type: application/json' \
  -X POST http://localhost:3000/api/datasources -d '{
    "name": "Mimir",
    "uid": "mimir",
    "type": "prometheus",
    "access": "proxy",
    "url": "http://<lts-ip>:9009/prometheus",
    "jsonData": {"httpMethod": "POST", "timeInterval": "15s", "httpHeaderName1": "X-Scope-OrgID"},
    "secureJsonData": {"httpHeaderValue1": "expense-vm"}
  }'
```
Without the `X-Scope-OrgID` header, every panel on this datasource fails with `no org id`. In the UI the same setting is under the datasource → **HTTP headers** → Header `X-Scope-OrgID`, Value `expense-vm`.

If you already created the datasource **without** the header, update it rather than recreate it:
```bash
curl -f -u admin:<grafana-password> -H 'Content-Type: application/json' \
  -X PUT http://localhost:3000/api/datasources/uid/mimir -d '{
    "name": "Mimir", "uid": "mimir", "type": "prometheus", "access": "proxy",
    "url": "http://<lts-ip>:9009/prometheus",
    "jsonData": {"httpMethod": "POST", "timeInterval": "15s", "httpHeaderName1": "X-Scope-OrgID"},
    "secureJsonData": {"httpHeaderValue1": "expense-vm"}
  }'
```
Note the URL: Mimir serves the Prometheus query API under **`/prometheus`**. Pushes go to `/api/v1/push`.

---

### Switching to the tenant (if Mimir already ran with `multitenancy_enabled: false`)

With multi-tenancy off, everything went to the tenant **`anonymous`**. Tenants are fully separate: turning it on does **not** move old data to `expense-vm`. Do these in order:

1. **LTS VM:** set `multitenancy_enabled: true` in `/etc/mimir/mimir.yml`, then `systemctl restart mimir`.
2. **Monitoring VM:** add `headers: { X-Scope-OrgID: expense-vm }` to `remote_write` (Step 6a, or `terraform apply` with v1.5), reload Prometheus. Until then the edge log shows `401 no org id` and `samples_failed` rises.
3. **Grafana:** update the `Mimir` datasource with the header (the `PUT` above).
4. **Rules:** load them under the new tenant and remove the old copies:
   ```bash
   mimirtool rules load --address=http://localhost:9009 --id=expense-vm /etc/mimir/rules-src/*.yml
   mimirtool rules delete --address=http://localhost:9009 --id=anonymous expense-slo slo_30d
   mimirtool rules delete --address=http://localhost:9009 --id=anonymous expense-slo monthly_comparison
   mimirtool rules list --address=http://localhost:9009 --id=anonymous      # empty
   mimirtool rules list --address=http://localhost:9009 --id=expense-vm     # expense-slo groups
   ```
5. **Old data** stays in S3 under `blocks/anonymous/` until retention removes it. You can still read it with `-H 'X-Scope-OrgID: anonymous'`. New data goes to `blocks/expense-vm/`.

---

## Step 8 — Check that data is arriving

On the edge (`:9090`):
```promql
rate(prometheus_remote_storage_samples_total{remote_name="mimir"}[1m])     # > 0
rate(prometheus_remote_storage_samples_failed_total{remote_name="mimir"}[1m])   # 0

prometheus_remote_storage_highest_timestamp_in_seconds
  - ignoring(remote_name, url) group_right
prometheus_remote_storage_queue_highest_sent_timestamp_seconds            # a few seconds
```

In Mimir (from the monitoring VM):
```bash
curl http://<lts-ip>:9009/distributor/all_user_stats      # tenant "expense-vm", series and ingest rate
curl -G -H 'X-Scope-OrgID: expense-vm' http://<lts-ip>:9009/prometheus/api/v1/query \
  --data-urlencode 'query=count by (cluster) (up)'
curl -G http://<lts-ip>:9009/prometheus/api/v1/query \
  --data-urlencode 'query=up'                              # no header → 401 "no org id"  (expected)
```

In Grafana → Explore → datasource **Mimir**, time range **Last 15 minutes** (Mimir only has data from now on):
```promql
up{cluster="expense-vm"}
cortex_ingester_memory_series
```
Use **Table view** to see every label, including `cluster`. The legend doesn't always show every label; if `up{cluster="expense-vm"}` returns data, the label is there.

**"No data" on a long time range?** On "Last 30 days" Grafana evaluates the query only once per hour (step = 1h), each time looking back 5 minutes. If Mimir has only a few minutes of data, no evaluation point falls inside it. Use a short range until Mimir has more history, or check with the API (`curl -G -H 'X-Scope-OrgID: expense-vm' …/prometheus/api/v1/query`) before blaming the setup.

---

## Step 9 — 30-day SLO rules in the Mimir ruler

The edge has no 30-day rules (it only keeps 15 days). They run in Mimir, where 30 days and more will exist.

Use the **same counter and selectors** as the edge's `/etc/prometheus/rules/slo-recording.yml` (if v1.4/v1.5 switched `http_requests_total` to `http_request_duration_seconds_count`, do the same here). The targets are written as numbers (0.995, 0.99) on purpose: the edge's `slo:*:objective` series also arrive in Mimir (with a `cluster` label), and mixing the two would give duplicate matches.

On the **LTS VM**, create a folder for rule **source files** and write the file there:
```bash
mkdir -p /etc/mimir/rules-src
```

`/etc/mimir/rules-src/slo-30d-rules.yml`:
```yaml
namespace: expense-slo
groups:
  - name: slo_30d
    interval: 1m
    rules:
      # ---- Availability: 99.5% of valid API requests are not 5xx
      - record: sli:availability:requests:increase30d
        expr: sum by (cluster) (increase(http_requests_total{job="backend", route!~"unmatched|/api/health.*"}[30d]))
      - record: sli:availability:errors:increase30d
        expr: |
          sum by (cluster) (increase(http_requests_total{job="backend", route!~"unmatched|/api/health.*", status_code=~"5.."}[30d]))
          or (sli:availability:requests:increase30d * 0)
      - record: sli:availability:ratio_rate30d
        expr: 1 - (sli:availability:errors:increase30d / sli:availability:requests:increase30d)
      - record: slo:availability:error_budget_remaining:ratio30d
        expr: 1 - ((1 - sli:availability:ratio_rate30d) / (1 - 0.995))

      # ---- Latency: 99% of valid API requests in <= 500 ms
      - record: sli:latency:requests:increase30d
        expr: sum by (cluster) (increase(http_request_duration_seconds_count{job="backend", route!~"unmatched|/api/health.*"}[30d]))
      - record: sli:latency:fast:increase30d
        expr: sum by (cluster) (increase(http_request_duration_seconds_bucket{job="backend", route!~"unmatched|/api/health.*", le="0.5"}[30d]))
      - record: sli:latency:ratio_rate30d
        expr: sli:latency:fast:increase30d / sli:latency:requests:increase30d
      - record: slo:latency:error_budget_remaining:ratio30d
        expr: 1 - ((1 - sli:latency:ratio_rate30d) / (1 - 0.99))

      - alert: AvailabilityErrorBudgetExhausted
        expr: slo:availability:error_budget_remaining:ratio30d < 0
        for: 5m
        labels:
          severity: warning
          slo: availability
        annotations:
          summary: "Availability error budget for the last 30 days is used up ({{ $labels.cluster }})"
          description: "Error budget policy applies: freeze feature releases, only reliability fixes ship."

  # Hourly totals: cheap to keep for 13 months, used for month-to-month comparison
  - name: monthly_comparison
    interval: 1h
    rules:
      - record: cluster:http_requests_valid:increase1h
        expr: sum by (cluster) (increase(http_requests_total{job="backend", route!~"unmatched|/api/health.*"}[1h]))
      - record: cluster:http_requests_5xx:increase1h
        expr: sum by (cluster) (increase(http_requests_total{job="backend", route!~"unmatched|/api/health.*", status_code=~"5.."}[1h]))
      - record: cluster:http_requests_slow:increase1h
        expr: |
          sum by (cluster) (increase(http_request_duration_seconds_count{job="backend", route!~"unmatched|/api/health.*"}[1h]))
          - sum by (cluster) (increase(http_request_duration_seconds_bucket{job="backend", route!~"unmatched|/api/health.*", le="0.5"}[1h]))
```

`sum by (cluster)` keeps the `cluster` label on every result, so the same rules work for any number of Prometheus servers writing to Mimir.

Load and check. `mimirtool` takes **file names**, not a folder (`'rules-src' is a directory` means you passed the folder):
```bash
mimirtool rules check /etc/mimir/rules-src/slo-30d-rules.yml
mimirtool rules load --address=http://localhost:9009 --id=expense-vm /etc/mimir/rules-src/*.yml
mimirtool rules list --address=http://localhost:9009 --id=expense-vm
```
`rules list` must show `expense-slo | slo_30d` and `expense-slo | monthly_comparison`. Only the header means nothing was loaded.

**Where the rules really live:** unlike Prometheus, Mimir doesn't read this file. `mimirtool` uploads it through the ruler API, Mimir stores it in **S3** (`ruler/expense-vm/expense-slo/…`) and the ruler keeps a working copy in `/var/lib/mimir/rules/`. The file in `rules-src` is only the source: editing it changes nothing until you load it again.
```bash
aws s3 ls s3://<bucket>/ruler/ --recursive
mimirtool rules print --address=http://localhost:9009 --id=expense-vm
journalctl -u mimir --since "5 min ago" | grep -i ruler
```

In Grafana (datasource **Mimir**), after a minute or two:
```promql
sli:availability:ratio_rate30d
slo:availability:error_budget_remaining:ratio30d
```

**Read this before trusting the number:** `[30d]` covers only the data Mimir actually has. On day 1 the "30-day" SLI is really "since remote write started". It becomes a true 30-day figure 30 days after Step 6.

**Alerts:** the ruler sends `AvailabilityErrorBudgetExhausted` to the Alertmanager on the monitoring VM (port 9093, opened for the LTS VM by v1.5). It uses the existing routing: warning → Slack. Check that Mimir can reach it:
```bash
curl -v http://<monitoring-ip>:9093/-/healthy
```

---

## Step 10 — 30-day SLO and SLA dashboard (Mimir)

**Before importing**, confirm Step 7: a datasource with uid `mimir` exists. Otherwise every panel quietly queries the edge Prometheus.

Grafana → **Dashboards → New → Import** → paste this JSON → Import. It uses datasource uid `mimir`. If panels show the Prometheus datasource after import, fix the uid (Step 7) and re-import with **Overwrite**.

```json
{
  "uid": "slo-30d-mimir",
  "title": "Expense SLO 30d & SLA (Mimir)",
  "tags": ["expense", "slo", "mimir"],
  "timezone": "browser",
  "schemaVersion": 39,
  "refresh": "1m",
  "time": {"from": "now-30d", "to": "now"},
  "panels": [
    {
      "type": "stat", "id": 1, "title": "Availability SLI (30d)",
      "description": "Share of valid API requests in the last 30 days that were not 5xx. SLO 99.5%.",
      "gridPos": {"x": 0, "y": 0, "w": 6, "h": 5},
      "datasource": {"type": "prometheus", "uid": "mimir"},
      "targets": [{"refId": "A", "datasource": {"type": "prometheus", "uid": "mimir"},
                   "expr": "sli:availability:ratio_rate30d{cluster=\"expense-vm\"}"}],
      "fieldConfig": {"defaults": {"unit": "percentunit", "decimals": 3,
        "thresholds": {"mode": "absolute", "steps": [{"color": "red", "value": null}, {"color": "orange", "value": 0.99}, {"color": "green", "value": 0.995}]}}, "overrides": []},
      "options": {"reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": false}, "colorMode": "background", "graphMode": "none"}
    },
    {
      "type": "gauge", "id": 2, "title": "Error budget remaining (30d)",
      "description": "How much of the 0.5% allowed failure is still unspent. Negative = SLO broken.",
      "gridPos": {"x": 6, "y": 0, "w": 6, "h": 5},
      "datasource": {"type": "prometheus", "uid": "mimir"},
      "targets": [{"refId": "A", "datasource": {"type": "prometheus", "uid": "mimir"},
                   "expr": "slo:availability:error_budget_remaining:ratio30d{cluster=\"expense-vm\"}"}],
      "fieldConfig": {"defaults": {"unit": "percentunit", "decimals": 1, "min": 0, "max": 1,
        "thresholds": {"mode": "absolute", "steps": [{"color": "red", "value": null}, {"color": "orange", "value": 0.25}, {"color": "green", "value": 0.5}]}}, "overrides": []},
      "options": {"reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": false}}
    },
    {
      "type": "stat", "id": 3, "title": "SLA 99.0% (rolling 30d preview)",
      "description": "The contract is judged per calendar month. This rolling view is an early warning.",
      "gridPos": {"x": 12, "y": 0, "w": 6, "h": 5},
      "datasource": {"type": "prometheus", "uid": "mimir"},
      "targets": [{"refId": "A", "datasource": {"type": "prometheus", "uid": "mimir"},
                   "expr": "sli:availability:ratio_rate30d{cluster=\"expense-vm\"}"}],
      "fieldConfig": {"defaults": {"unit": "percentunit", "decimals": 3,
        "thresholds": {"mode": "absolute", "steps": [{"color": "red", "value": null}, {"color": "green", "value": 0.99}]},
        "mappings": [
          {"type": "range", "options": {"from": 0, "to": 0.98999999, "result": {"text": "SLA BREACHED", "color": "red"}}},
          {"type": "range", "options": {"from": 0.99, "to": 1, "result": {"text": "SLA MET", "color": "green"}}}]}, "overrides": []},
      "options": {"reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": false}, "colorMode": "background", "graphMode": "none"}
    },
    {
      "type": "stat", "id": 4, "title": "This calendar month so far",
      "description": "What this month's SLA report will say so far (month starts at 00:00 in the dashboard time zone).",
      "gridPos": {"x": 18, "y": 0, "w": 6, "h": 5},
      "timeFrom": "now/M",
      "datasource": {"type": "prometheus", "uid": "mimir"},
      "targets": [{"refId": "A", "datasource": {"type": "prometheus", "uid": "mimir"}, "instant": true, "range": false,
                   "expr": "1 - ((sum(increase(http_requests_total{cluster=\"expense-vm\", job=\"backend\", route!~\"unmatched|/api/health.*\", status_code=~\"5..\"}[$__range])) or vector(0)) / sum(increase(http_requests_total{cluster=\"expense-vm\", job=\"backend\", route!~\"unmatched|/api/health.*\"}[$__range])))"}],
      "fieldConfig": {"defaults": {"unit": "percentunit", "decimals": 3,
        "thresholds": {"mode": "absolute", "steps": [{"color": "red", "value": null}, {"color": "orange", "value": 0.99}, {"color": "green", "value": 0.995}]}}, "overrides": []},
      "options": {"reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": false}, "colorMode": "background", "graphMode": "none"}
    },
    {
      "type": "timeseries", "id": 5, "title": "Error budget remaining over time (30d)",
      "description": "Every incident takes a bite; old errors leaving the 30-day window give budget back.",
      "gridPos": {"x": 0, "y": 5, "w": 12, "h": 8},
      "datasource": {"type": "prometheus", "uid": "mimir"},
      "targets": [{"refId": "A", "datasource": {"type": "prometheus", "uid": "mimir"},
                   "expr": "slo:availability:error_budget_remaining:ratio30d{cluster=\"expense-vm\"}", "legendFormat": "availability"},
                  {"refId": "B", "datasource": {"type": "prometheus", "uid": "mimir"},
                   "expr": "slo:latency:error_budget_remaining:ratio30d{cluster=\"expense-vm\"}", "legendFormat": "latency"}],
      "fieldConfig": {"defaults": {"unit": "percentunit", "max": 1,
        "custom": {"lineWidth": 2, "fillOpacity": 0, "spanNulls": true, "thresholdsStyle": {"mode": "dashed"}},
        "thresholds": {"mode": "absolute", "steps": [{"color": "red", "value": null}, {"color": "transparent", "value": 0}]}}, "overrides": []},
      "options": {"legend": {"displayMode": "table", "placement": "bottom", "calcs": ["lastNotNull", "min"]}, "tooltip": {"mode": "multi"}}
    },
    {
      "type": "timeseries", "id": 6, "title": "Daily availability",
      "description": "Which days broke the promise? Lines: SLA 99.0%, SLO 99.5%. Built from the hourly totals.",
      "gridPos": {"x": 12, "y": 5, "w": 12, "h": 8},
      "interval": "1d",
      "datasource": {"type": "prometheus", "uid": "mimir"},
      "targets": [{"refId": "A", "datasource": {"type": "prometheus", "uid": "mimir"}, "legendFormat": "daily availability",
                   "expr": "1 - (sum(sum_over_time(cluster:http_requests_5xx:increase1h{cluster=\"expense-vm\"}[1d])) / sum(sum_over_time(cluster:http_requests_valid:increase1h{cluster=\"expense-vm\"}[1d])))"}],
      "fieldConfig": {"defaults": {"unit": "percentunit", "decimals": 3,
        "custom": {"drawStyle": "bars", "fillOpacity": 60, "thresholdsStyle": {"mode": "dashed"}},
        "thresholds": {"mode": "absolute", "steps": [{"color": "red", "value": null}, {"color": "orange", "value": 0.99}, {"color": "green", "value": 0.995}]}}, "overrides": []},
      "options": {"legend": {"displayMode": "list", "placement": "bottom"}, "tooltip": {"mode": "single"}}
    },
    {
      "type": "stat", "id": 7, "title": "Latency SLI (30d)",
      "description": "Share of valid API requests in the last 30 days answered in 500 ms or less. SLO 99%.",
      "gridPos": {"x": 0, "y": 13, "w": 6, "h": 5},
      "datasource": {"type": "prometheus", "uid": "mimir"},
      "targets": [{"refId": "A", "datasource": {"type": "prometheus", "uid": "mimir"},
                   "expr": "sli:latency:ratio_rate30d{cluster=\"expense-vm\"}"}],
      "fieldConfig": {"defaults": {"unit": "percentunit", "decimals": 2,
        "thresholds": {"mode": "absolute", "steps": [{"color": "red", "value": null}, {"color": "green", "value": 0.99}]}}, "overrides": []},
      "options": {"reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": false}, "colorMode": "background", "graphMode": "none"}
    },
    {
      "type": "timeseries", "id": 8, "title": "Requests per day: this period vs a year earlier",
      "description": "Same days last year (offset 365d). Empty until Mimir holds a year of data.",
      "gridPos": {"x": 6, "y": 13, "w": 18, "h": 8},
      "interval": "1d",
      "datasource": {"type": "prometheus", "uid": "mimir"},
      "targets": [{"refId": "A", "datasource": {"type": "prometheus", "uid": "mimir"}, "legendFormat": "this period",
                   "expr": "sum(sum_over_time(cluster:http_requests_valid:increase1h{cluster=\"expense-vm\"}[1d]))"},
                  {"refId": "B", "datasource": {"type": "prometheus", "uid": "mimir"}, "legendFormat": "a year earlier",
                   "expr": "sum(sum_over_time(cluster:http_requests_valid:increase1h{cluster=\"expense-vm\"}[1d] offset 365d))"}],
      "fieldConfig": {"defaults": {"unit": "short", "custom": {"drawStyle": "bars", "fillOpacity": 50}}, "overrides": []},
      "options": {"legend": {"displayMode": "list", "placement": "bottom"}, "tooltip": {"mode": "multi"}}
    }
  ]
}
```

The panels fill up as Mimir collects data: the 30-day panels are fully meaningful after 30 days, and the year-over-year panel after a year.

---

## Step 11 — Watch blocks reach S3

The ingester cuts **2-hour blocks aligned to UTC** (in IST: 13:30–15:30, 15:30–17:30, …) once its head spans about 3 hours, then uploads them. The first block appears roughly **3 hours after Step 6**.

On the LTS VM:
```bash
ls -l /var/lib/mimir/tsdb/expense-vm/            # local head, WAL and blocks waiting to ship
aws s3 ls s3://<bucket>/ --recursive | head -30
```
```
blocks/__mimir_cluster/mimir_cluster_seed.json    ← written at Mimir start, not metric data
blocks/expense-vm/01J…/meta.json                   ← your first block
blocks/expense-vm/01J…/index
blocks/expense-vm/01J…/chunks/000001
blocks/expense-vm/bucket-index.json.gz             ← the compactor's list of blocks
```
```bash
aws s3 cp s3://<bucket>/blocks/expense-vm/<block-id>/meta.json - | jq '.minTime, .maxTime, .stats'
```

### Storage class (lifecycle)

Mimir reads blocks during queries and the compactor rewrites them, so blocks must be readable **instantly**: S3 Standard or Intelligent-Tiering (automatic tiers only). Never Glacier Flexible / Deep Archive. **Mimir deletes blocks itself** (retention 400 days), so the lifecycle rule has no expiration.

`lifecycle.json`:
```json
{
  "Rules": [
    {
      "ID": "mimir-blocks-tiering",
      "Status": "Enabled",
      "Filter": { "Prefix": "blocks/" },
      "Transitions": [ { "Days": 30, "StorageClass": "INTELLIGENT_TIERING" } ]
    },
    {
      "ID": "abort-incomplete-uploads",
      "Status": "Enabled",
      "Filter": {},
      "AbortIncompleteMultipartUpload": { "DaysAfterInitiation": 7 }
    }
  ]
}
```
```bash
aws s3api put-bucket-lifecycle-configuration --bucket <bucket> --lifecycle-configuration file://lifecycle.json
aws s3api get-bucket-lifecycle-configuration --bucket <bucket>
```
(Run from your laptop; the LTS VM's role is deliberately limited to object access.)

---

## Step 12 — Monthly SLA report (after the month ends)

You never have to query at midnight. `@` evaluates a query as of a fixed moment, as long as Mimir still has the data.

November 2026 (30 days), month in IST, ends 1 Dec 2026 00:00 IST = `1796063400`:
```promql
1 - (
  sum(sum_over_time(cluster:http_requests_5xx:increase1h{cluster="expense-vm"}[30d] @ 1796063400))
  /
  sum(sum_over_time(cluster:http_requests_valid:increase1h{cluster="expense-vm"}[30d] @ 1796063400))
)
```
- 31-day months: `[31d]`. A UTC month: use the UTC midnight epoch (`date -d '2026-12-01T00:00:00Z' +%s`).
- Hourly totals line up with month boundaries, so the result is exact to the hour.
- Write the number into the monthly report once. Don't recompute it later.

Or with the API, e.g. from a cron job on the 1st:
```bash
curl -G -H 'X-Scope-OrgID: expense-vm' http://<lts-ip>:9009/prometheus/api/v1/query \
  --data-urlencode 'query=1 - (sum(sum_over_time(cluster:http_requests_5xx:increase1h{cluster="expense-vm"}[30d])) / sum(sum_over_time(cluster:http_requests_valid:increase1h{cluster="expense-vm"}[30d])))' \
  --data-urlencode 'time=2026-12-01T00:00:00+05:30'
```

---

## Step 13 — Alerts when Mimir or remote write breaks

These rules run on the **edge Prometheus** (monitoring VM), not in Mimir: if Mimir is down, Mimir can't alert about itself.

First check that the metric names exist in your versions (never trust a name you haven't seen):
```bash
curl -s localhost:9090/metrics | grep -oE '^prometheus_remote_storage_[a-z_]+' | sort -u
curl -s http://<lts-ip>:9009/metrics | grep -oE '^(cortex_compactor_last_successful_run_timestamp_seconds|cortex_prometheus_rule_evaluation_failures_total|thanos_objstore_bucket_operation_failures_total|cortex_ingester_memory_series)' | sort -u
```

`/etc/prometheus/rules/mimir-alerts.yml`:
```yaml
groups:
  - name: mimir_remote_write
    rules:
      - alert: MimirDown
        expr: up{job="mimir"} == 0
        for: 2m
        labels:
          severity: critical
        annotations:
          summary: "Mimir on {{ $labels.instance }} is not reachable"
          description: "Long-term storage is not receiving data. The edge keeps about 2 hours in its WAL; after that, Mimir gets a gap."

      - alert: LTSHostDown
        expr: up{tier="lts", job=~"node.*"} == 0
        for: 2m
        labels:
          severity: critical
        annotations:
          summary: "The LTS VM {{ $labels.instance }} is down"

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
          description: "If this reaches about 2 hours, the WAL is truncated and Mimir loses data."

      - alert: RemoteWriteFailing
        expr: rate(prometheus_remote_storage_samples_failed_total[5m]) > 0
        for: 5m
        labels:
          severity: warning
        annotations:
          summary: "Mimir is rejecting samples from {{ $labels.remote_name }}"
          description: "Rejected samples are not retried. Check Mimir limits: journalctl -u mimir | grep -i err-mimir"

      - alert: RemoteWriteShardsMaxed
        expr: |
          prometheus_remote_storage_shards_desired
            > on (remote_name, url) prometheus_remote_storage_shards_max
        for: 15m
        labels:
          severity: warning
        annotations:
          summary: "Remote write to {{ $labels.remote_name }} needs more shards than max_shards"
          description: "Mimir is slow or there is too much data. Raise max_shards or find why pushes are slow."

  - name: mimir_internals
    rules:
      - alert: MimirCompactorNotRunning
        expr: time() - cortex_compactor_last_successful_run_timestamp_seconds > 6 * 3600
        for: 15m
        labels:
          severity: warning
        annotations:
          summary: "Mimir compactor has not completed a run for {{ $value | humanizeDuration }}"
          description: "Blocks are not merged and retention is not applied."

      - alert: MimirObjectStoreErrors
        expr: sum by (component) (rate(thanos_objstore_bucket_operation_failures_total{job="mimir"}[10m])) > 0
        for: 15m
        labels:
          severity: warning
        annotations:
          summary: "Mimir {{ $labels.component }} is failing S3 operations"
          description: "Check the IAM role and the bucket: aws sts get-caller-identity on the LTS VM."

      - alert: MimirRuleEvaluationFailures
        expr: sum(rate(cortex_prometheus_rule_evaluation_failures_total{job="mimir"}[10m])) > 0
        for: 15m
        labels:
          severity: warning
        annotations:
          summary: "Mimir ruler rule evaluations are failing"
          description: "30-day SLO rules may be stale. Check: journalctl -u mimir | grep -i ruler"
```
```bash
sudo /opt/prometheus/promtool check rules /etc/prometheus/rules/mimir-alerts.yml
curl -X POST localhost:9090/-/reload
```

If a name didn't show up in the `grep` above, remove that alert or replace it with the name your version uses.

**Drill:** `sudo systemctl stop mimir` on the LTS VM. Within a few minutes `MimirDown` fires (critical → Slack + email), then `RemoteWriteBehind`. Start Mimir and watch both resolve, with no gap in Mimir.

### Health queries (edge Prometheus)

```promql
# Is data flowing?
rate(prometheus_remote_storage_samples_in_total[1m])                         # samples read from the WAL
rate(prometheus_remote_storage_samples_total{remote_name="mimir"}[1m])       # sent successfully
rate(prometheus_remote_storage_samples_dropped_total{remote_name="mimir"}[1m])   # dropped by write_relabel (expected)
rate(prometheus_remote_storage_samples_failed_total{remote_name="mimir"}[1m])    # rejected (should be 0)
rate(prometheus_remote_storage_samples_retried_total{remote_name="mimir"}[1m])   # temporary errors (0 when healthy)

# Is it keeping up?
prometheus_remote_storage_highest_timestamp_in_seconds
  - ignoring(remote_name, url) group_right
prometheus_remote_storage_queue_highest_sent_timestamp_seconds              # lag in seconds

# Queue
prometheus_remote_storage_samples_pending{remote_name="mimir"}               # waiting now
prometheus_remote_storage_shard_capacity{remote_name="mimir"}
  * on (remote_name, url) prometheus_remote_storage_shards{remote_name="mimir"}   # total queue capacity

# Shards
prometheus_remote_storage_shards{remote_name="mimir"}                        # running
prometheus_remote_storage_shards_desired{remote_name="mimir"}                # wanted
prometheus_remote_storage_shards_max{remote_name="mimir"}                    # limit

# Push speed and volume
histogram_quantile(0.99, sum by (le) (rate(prometheus_remote_storage_sent_batch_duration_seconds_bucket{remote_name="mimir"}[5m])))
rate(prometheus_remote_storage_sent_batch_duration_seconds_count{remote_name="mimir"}[1m])   # pushes per second
rate(prometheus_remote_storage_bytes_total{remote_name="mimir"}[1m])         # bytes per second

# WAL position: writer vs remote-write reader
prometheus_tsdb_wal_segment_current
prometheus_wal_watcher_current_segment
```

Healthy: lag a few seconds; pending below one batch (2,000); failed and retried 0; shards 1–2; `samples_in` ≈ `samples_total` + `dropped`.

### Health queries (Mimir side, from the `mimir` scrape job)

```promql
cortex_ingester_memory_series                                         # series in the ingester's RAM
rate(cortex_distributor_received_samples_total[1m])                   # samples/sec arriving
time() - cortex_compactor_last_successful_run_timestamp_seconds       # seconds since the compactor last succeeded
sum by (component, operation) (rate(thanos_objstore_bucket_operation_failures_total{job="mimir"}[10m]))   # S3 errors
sum(rate(cortex_prometheus_rule_evaluation_failures_total{job="mimir"}[10m]))   # ruler failures
```

From the command line:
```bash
curl http://<lts-ip>:9009/ready
curl http://<lts-ip>:9009/distributor/all_user_stats
curl http://<lts-ip>:9009/ingester/ring
```

Put the lag, pending, shards (running vs desired), failed/retried and p99 push time on one Grafana dashboard: it's the screen to watch during the Mimir-down drill.

---

## Errors we hit while building this, and how to avoid them

| Symptom | Cause | Prevention / fix |
| --- | --- | --- |
| LTS VM hostname `ip-172-31-…` | Launched in the **default VPC** | Launch in the expense VPC; check `hostname -I` (Step 2) |
| `open ./metrics-activity.log: permission denied`, then `Start request repeated too quickly` | No working directory, Mimir writes to `/` | `WorkingDirectory=/var/lib/mimir` + `activity_tracker.filepath` (Step 4); then `systemctl reset-failed mimir` |
| `useradd` silently did nothing, later `chown: invalid group 'root:mimir'` or `user 'mimir' does not exist` | A `mimir` group existed; `useradd` without `-g` refused, and `2>/dev/null \|\| true` hid it | Create the group, then the user with `-g mimir`; `id mimir` must print a user (Step 3) |
| Commands after `sudo -i` didn't run | `sudo -i` in a pasted block opens a new shell | Run `sudo -i` on its own (Step 3) |
| `mimir.yml` ends with pieces of other commands | Heredoc pasted together with the next commands | Paste the heredoc alone, check with `cat`, then continue (Step 4) |
| `curl -s localhost:9009/...` prints nothing | Run on the **monitoring** VM, where nothing listens on 9009, and `-s` hid the error | Run it on the LTS VM, or use `<lts-ip>` from the monitoring VM; drop `-s` while debugging |
| Mimir has no scrape targets on the edge | `mimir` / LTS node jobs not added | Step 6a scrape jobs |
| Grafana "No data" on Last 30 days | 1-hour step over only minutes of data | Short time range, or check with the API (Step 8) |
| `401 no org id` from Mimir (curl, Grafana, Prometheus log) | Request without the tenant header | Add `X-Scope-OrgID: expense-vm` (remote_write `headers`, Grafana HTTP header, `curl -H`, `mimirtool --id`) |
| Data visible with one tenant, not the other | Data was written under another tenant (e.g. `anonymous` before multi-tenancy was turned on) | Tenants are fully separate. Query with the tenant the data was written with (see Switching to the tenant) |
| `'rules-src' is a directory` | Passed a folder to `mimirtool` | Pass files: `/etc/mimir/rules-src/*.yml` (Step 9) |
| 30-day dashboard shows edge Prometheus data | Datasource created in the UI with a random uid, so Grafana fell back to the default | Datasource with uid `mimir` via the API (Step 7), then re-import |

---

## Final checklist

- [ ] `aws sts get-caller-identity` on the LTS VM shows `expense-mimir-role`
- [ ] `id mimir` shows group `mimir`; `curl <lts-ip>:9009/ready` → `ready`; `/services` all Running
- [ ] Edge: `samples_total` rising, `failed` 0, lag a few seconds
- [ ] `all_user_stats` shows tenant **`expense-vm`**; `count by (cluster) (up)` (with the header) shows `cluster="expense-vm"`
- [ ] `up{tier="lts"}` = 1 on the edge (mimir + node targets)
- [ ] Grafana datasource `Mimir` with uid **`mimir`** (checked with the API, Step 7)
- [ ] `mimirtool rules list` shows `expense-slo`; `sli:availability:ratio_rate30d` returns a value
- [ ] Dashboard *Expense SLO 30d & SLA (Mimir)* imported
- [ ] After ~3 h: `blocks/expense-vm/<ULID>/` in S3
- [ ] Lifecycle rule applied

---

## Clean up (end of the course)

`terraform destroy` removes the VMs and security groups, **not** what you created by hand.
```bash
# laptop
aws s3 rm s3://<bucket> --recursive
aws s3api delete-bucket --bucket <bucket>
```
Then in IAM: remove `expense-mimir-s3` from `expense-mimir-role`, delete the role (and its instance profile), delete the policy.