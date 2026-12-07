# Pushgateway — Monitoring Batch Jobs (Hands-on Lab)

**Setup:** Expense app on VMs (ALB → frontend → backend → MySQL) + monitoring VM (Prometheus `:9090`, Grafana `:3000`, Alertmanager `:9093`)
**New today:** Pushgateway on the monitoring VM, a real batch job (MySQL backup) on the MySQL VM, and the node_exporter textfile collector for comparison

**By the end of this lab you will be able to:**
1. Explain why Prometheus's pull model can't see batch jobs
2. Install Pushgateway and scrape it correctly (`honor_labels`)
3. Push, update and delete metrics with `curl` (grouping key, POST / PUT / DELETE)
4. Monitor a real backup job with success, duration, size and last-success time
5. Alert on a job that **failed** and on a job that **stopped running**
6. Choose between Pushgateway, the textfile collector and a normal exporter

---

## The problem: pull doesn't see short jobs

Prometheus **pulls**: every 15 s it scrapes `/metrics` from things that are **always running**.

```
nightly MySQL backup:  starts 02:00:00 ── runs 40 s ── exits 02:00:40
Prometheus scrapes:    02:00:00 … 02:00:15 … 02:00:30 … 02:00:45
                                      ↑ might catch it once, might never
```

And the result we care about ("did it succeed? how long? how big?") only exists **at the very end**, when the process is already gone.

---

## How Pushgateway works

```
backup job ──push (HTTP)──► Pushgateway :9091 ◄──scrape every 15 s── Prometheus
 (runs, pushes, exits)      (keeps the LAST values pushed)
```

1. The job finishes and **pushes** its metrics over HTTP.
2. Pushgateway **keeps them** (in memory, and on disk with `--persistence.file`).
3. Prometheus **scrapes** Pushgateway like any exporter.
4. The values stay **until they are replaced or deleted**.

**The parcel locker:** the courier (job) drops the parcel (metrics) in a locker and leaves. You (Prometheus) collect it whenever you come by. The locker keeps showing the **last** parcel until a new one replaces it.

---

## Step 1 — Install Pushgateway on the monitoring VM

```bash
sudo -i
PGW_VERSION=1.11.3

cd /opt
curl -fLO https://github.com/prometheus/pushgateway/releases/download/v${PGW_VERSION}/pushgateway-${PGW_VERSION}.linux-amd64.tar.gz
tar xzf pushgateway-${PGW_VERSION}.linux-amd64.tar.gz
ln -sfn /opt/pushgateway-${PGW_VERSION}.linux-amd64 /opt/pushgateway
/opt/pushgateway/pushgateway --version

mkdir -p /var/lib/pushgateway
chown prometheus:prometheus /var/lib/pushgateway

cat > /etc/systemd/system/pushgateway.service <<'UNIT'
[Unit]
Description=Prometheus Pushgateway
After=network-online.target
Wants=network-online.target

[Service]
User=prometheus
Group=prometheus
WorkingDirectory=/var/lib/pushgateway
ExecStart=/opt/pushgateway/pushgateway \
  --web.listen-address=:9091 \
  --persistence.file=/var/lib/pushgateway/metrics \
  --persistence.interval=1m
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload
systemctl enable --now pushgateway
curl -v localhost:9091/-/ready
```

`--persistence.file` saves pushed metrics to disk every minute, so they survive a Pushgateway restart.

**Security group:** on the monitoring VM's security group, allow **TCP 9091** from the **MySQL VM's security group** (the backup job pushes from there). Optionally from your IP, to open the UI at `http://<monitoring-public-ip>:9091`.

Check from the MySQL VM:
```bash
curl -v http://<monitoring-private-ip>:9091/-/ready
```

---

## Step 2 — Scrape it, with `honor_labels: true`

Under `scrape_configs:` in `/etc/prometheus/prometheus.yml`:
```yaml
  - job_name: pushgateway
    honor_labels: true
    static_configs:
      - targets: ['localhost:9091']
        labels:
          tier: monitoring
```
```bash
sudo /opt/prometheus/promtool check config /etc/prometheus/prometheus.yml
curl -X POST localhost:9090/-/reload
```
```promql
up{job="pushgateway"}        # 1
```

**Why `honor_labels: true`?** Pushed metrics carry their own `job` and `instance` (e.g. `job="mysql_backup"`). By default Prometheus overwrites them with the scrape target's labels (`job="pushgateway"`, `instance="localhost:9091"`) and keeps the pushed values as **`exported_job`** and **`exported_instance`**. It's the same clash that produced `exported_name` earlier. `honor_labels: true` says: **trust the labels in the pushed data**.

> If the monitoring Prometheus is managed by Terraform (v1.4 / v1.5), a later `terraform apply` of the monitoring config replaces `prometheus.yml`. Re-add the job after an apply, or add it to the repo's template.

---

## Step 3 — First pushes by hand

### Push

From the monitoring VM:
```bash
echo "lab_hello 42" | curl --data-binary @- http://localhost:9091/metrics/job/hello/instance/manual
```

Open `http://<monitoring-vm>:9091`: there's a group `job="hello", instance="manual"`.

```promql
lab_hello
push_time_seconds{job="hello"}
```

### The URL is the grouping key

```
http://<pgw>:9091/metrics/job/hello/instance/manual
                          └──── grouping key ────┘
```

Each grouping key is **one group** (one locker). Pushes to the same URL update the same group. Pushes to a different URL create a new group.

### POST vs PUT vs DELETE

Push two metrics:
```bash
cat <<'EOF' | curl --data-binary @- http://localhost:9091/metrics/job/hello/instance/manual
lab_hello 1
lab_world 2
EOF
```

**POST** (curl's default with `--data-binary`) replaces only metrics **with the same name**:
```bash
echo "lab_hello 100" | curl --data-binary @- http://localhost:9091/metrics/job/hello/instance/manual
```
→ `lab_hello` = 100, `lab_world` still = 2.

**PUT** replaces **the whole group**:
```bash
echo "lab_hello 7" | curl -X PUT --data-binary @- http://localhost:9091/metrics/job/hello/instance/manual
```
→ `lab_hello` = 7, `lab_world` is **gone**.

**DELETE** removes the group:
```bash
curl -X DELETE http://localhost:9091/metrics/job/hello/instance/manual
```

| Method | Effect |
|---|---|
| POST | Replace metrics with the same name in the group, keep the rest |
| PUT | Replace everything in the group |
| DELETE | Remove the group |

### Metrics Pushgateway adds by itself

For every group:
```promql
push_time_seconds                # time of the last successful push
push_failure_time_seconds        # time of the last failed push
```

---

## Step 4 — A real batch job: MySQL backup

On the **MySQL VM**, a credentials file for the backup (use your MySQL root password):
```bash
sudo tee /root/.backup.my.cnf > /dev/null <<'CNF'
[client]
user=root
password=<mysql-root-password>
host=127.0.0.1
CNF
sudo chmod 600 /root/.backup.my.cnf
sudo mkdir -p /var/backups/mysql
```

The script (replace `<monitoring-private-ip>`). Paste the `sudo tee … <<'SH'` block **on its own**, down to the closing `SH` line, then check it before running anything else:
```bash
sudo bash -n /usr/local/bin/expense-backup.sh && echo 'syntax OK'
tail -3 /usr/local/bin/expense-backup.sh      # must end with: exit $((1 - SUCCESS))
```
`--max-time 10` on every `curl`: if the Pushgateway can't be reached, the job fails in 10 seconds instead of hanging for minutes.

Script:
```bash
sudo tee /usr/local/bin/expense-backup.sh > /dev/null <<'SH'
#!/bin/bash
# MySQL backup that reports its result to the Pushgateway.
PGW="http://<monitoring-private-ip>:9091"
JOB="mysql_backup"
INSTANCE="$(hostname -s)"
FILE="/var/backups/mysql/expense-$(date +%F-%H%M).sql.gz"

START=$(date +%s)
mysqldump --defaults-extra-file=/root/.backup.my.cnf --single-transaction --all-databases 2>/tmp/backup.err | gzip > "$FILE"
if [ "${PIPESTATUS[0]}" -eq 0 ]; then
  SUCCESS=1
else
  SUCCESS=0
  rm -f "$FILE"
fi
END=$(date +%s)
SIZE=$(stat -c %s "$FILE" 2>/dev/null || echo 0)

# Result of THIS run: always pushed
cat <<EOF | curl -sS --max-time 10 --data-binary @- "$PGW/metrics/job/$JOB/instance/$INSTANCE"
# TYPE expense_backup_success gauge
expense_backup_success $SUCCESS
# TYPE expense_backup_duration_seconds gauge
expense_backup_duration_seconds $((END - START))
# TYPE expense_backup_size_bytes gauge
expense_backup_size_bytes $SIZE
# TYPE expense_backup_last_run_timestamp_seconds gauge
expense_backup_last_run_timestamp_seconds $END
EOF

# Only updated when the backup worked
if [ "$SUCCESS" -eq 1 ]; then
  cat <<EOF | curl -sS --max-time 10 --data-binary @- "$PGW/metrics/job/$JOB/instance/$INSTANCE"
# TYPE expense_backup_last_success_timestamp_seconds gauge
expense_backup_last_success_timestamp_seconds $END
EOF
fi

# Keep the last 10 backups
ls -1t /var/backups/mysql/*.sql.gz 2>/dev/null | tail -n +11 | xargs -r rm -f
exit $((1 - SUCCESS))
SH
sudo chmod 755 /usr/local/bin/expense-backup.sh
```

Check the path to the Pushgateway first (security group 9091 from the MySQL VM):
```bash
curl -sS --max-time 5 http://<monitoring-private-ip>:9091/-/ready
```

Run it once by hand (`bash -x` prints each line as it runs, so you see exactly where it stops):
```bash
sudo bash -x /usr/local/bin/expense-backup.sh; echo "exit code: $?"
ls -lh /var/backups/mysql/
```

Schedule it every 2 minutes for the lab (nightly in real life, e.g. `0 2 * * *`):
```bash
echo '*/2 * * * * root /usr/local/bin/expense-backup.sh' | sudo tee /etc/cron.d/expense-backup
```

In Prometheus:
```promql
expense_backup_success
expense_backup_duration_seconds
expense_backup_size_bytes / 1024 / 1024
time() - expense_backup_last_success_timestamp_seconds     # seconds since the last good backup
time() - push_time_seconds{job="mysql_backup"}              # seconds since the job last reported anything
```

**Discuss:**
- Why are there two pushes, with `last_success` pushed only on success?
- The second push is a POST with one metric. Why doesn't it wipe out the first four?
- Why are all these metrics **gauges**, not counters?

---

## Step 5 — Alerts for the backup

Add to the Prometheus rules (e.g. `/etc/prometheus/rules/backup.yml`):
```yaml
groups:
  - name: backup_rules
    rules:
      - alert: BackupFailed
        expr: expense_backup_success == 0
        labels:
          severity: warning
        annotations:
          summary: "Last MySQL backup on {{ $labels.instance }} failed"
          description: "Check /tmp/backup.err on the MySQL VM."

      - alert: BackupTooOld
        expr: time() - expense_backup_last_success_timestamp_seconds > 300     # lab: 5 min. Nightly job: 26h
        labels:
          severity: critical
        annotations:
          summary: "No successful MySQL backup for {{ $value | humanizeDuration }}"
          description: "The backup is failing, or not running at all."

      - alert: PushgatewayDown
        expr: up{job="pushgateway"} == 0
        for: 2m
        labels:
          severity: warning
        annotations:
          summary: "Pushgateway is down: batch job results are not being collected"
```
```bash
sudo /opt/prometheus/promtool check rules /etc/prometheus/rules/backup.yml
curl -X POST localhost:9090/-/reload
```

---

## Step 6 — Drill: the backup fails

On the MySQL VM, put a wrong password in `/root/.backup.my.cnf`.

**Observe** over the next 5–10 minutes:
- `expense_backup_success`
- `time() - expense_backup_last_success_timestamp_seconds`
- `BackupFailed` and `BackupTooOld` on the Alerts page: Inactive → Pending → Firing
- `cat /tmp/backup.err` on the MySQL VM: read the error first

Fix the password. Watch both alerts resolve.

---

## Step 7 — Drill: the job stops running completely

Remove the cron file:
```bash
sudo rm /etc/cron.d/expense-backup
```

Wait 5–10 minutes.

**Observe:**
- `expense_backup_success` still shows **1**. Why?
- Which alert fires? Which doesn't?
- What does `time() - push_time_seconds{job="mysql_backup"}` show?

**Pushed metrics never expire.** Pushgateway keeps showing the last values forever. A "success" metric alone can't tell you the job stopped running. Only a **timestamp** can.

Put the cron file back:
```bash
echo '*/2 * * * * root /usr/local/bin/expense-backup.sh' | sudo tee /etc/cron.d/expense-backup
```

---

## Step 8 — Drill: Pushgateway restarts

On the monitoring VM:
```bash
sudo systemctl restart pushgateway
```
Do the backup metrics survive? Now check `ls -l /var/lib/pushgateway/`.

**Discuss:** what would happen without `--persistence.file`?

---

## Step 9 — The same job with the textfile collector

Another way to report a batch job: the job writes a `.prom` file, and **node_exporter** on the same VM exposes it. No Pushgateway needed.

### Enable the textfile collector on the MySQL VM

```bash
sudo mkdir -p /var/lib/node_exporter/textfile
systemctl cat node_exporter | grep ExecStart
```

Add `--collector.textfile.directory=/var/lib/node_exporter/textfile` to node_exporter's `ExecStart` line (edit with `sudo systemctl edit --full node_exporter`), then:
```bash
sudo systemctl daemon-reload
sudo systemctl restart node_exporter
curl -s localhost:9100/metrics | grep node_textfile_scrape_error     # 0
```

### Write the result as a file

Add to the end of `expense-backup.sh`, just before `exit`:
```bash
TEXTFILE_DIR=/var/lib/node_exporter/textfile
cat > "$TEXTFILE_DIR/expense_backup.prom.$$" <<EOF
# TYPE expense_backup_tf_success gauge
expense_backup_tf_success $SUCCESS
# TYPE expense_backup_tf_last_run_timestamp_seconds gauge
expense_backup_tf_last_run_timestamp_seconds $END
EOF
mv "$TEXTFILE_DIR/expense_backup.prom.$$" "$TEXTFILE_DIR/expense_backup.prom"
```

Write to a temporary file and then `mv` it: node_exporter must never read a half-written file.

```promql
expense_backup_tf_success{job="node"}
node_textfile_mtime_seconds{file=~".*expense_backup.prom"}
```

These metrics come with the **node** job's labels (`instance`, `tier="db"` …), because node_exporter on the MySQL VM exposes them.

### Compare the two

Stop the MySQL VM's node_exporter for a minute (`sudo systemctl stop node_exporter`), then start it again.

| | Pushgateway | Textfile collector |
|---|---|---|
| Extra service | Yes (Pushgateway) | No (node_exporter is already there) |
| Network | Job → monitoring VM :9091 | None, a local file |
| Labels | From the push URL (`job`, `instance`) | From the node job (`instance`, `tier`, …) |
| VM dies | Last values stay forever | Metrics disappear (`up{job="node"} = 0`) |
| Best for | **Service-level** jobs not tied to one machine (reports, imports, CI pipelines) | **Machine-level** jobs on one VM (backups, log rotation, cleanup) |

**Discuss:** for this backup job, which is the better fit, and why?

---

## When to use what

| Situation | Tool |
|---|---|
| Long-running service (backend, nginx, MySQL) | Exporter or `/metrics`, **pulled** |
| Service-level batch job (not tied to one machine) | **Pushgateway** |
| Machine-level cron job on one VM | **node_exporter textfile collector** |
| Thousands of short-lived functions or pods | Aggregate in the app, or push via OTLP / remote write to the metrics backend |

### Pushgateway pitfalls

| Pitfall | What goes wrong | Do this instead |
|---|---|---|
| Metrics never expire | A dead job looks healthy forever | Alert on a last-success **timestamp** |
| `up` measures the wrong thing | `up{job="pushgateway"}` is about Pushgateway, not the job | Alert on the job's own metrics |
| Pushing service metrics | Stale data, no per-instance health, one bottleneck | Exporters for services |
| A run ID in the grouping key (`/job/backup/run/20261207-0200`) | A new group every run, never deleted: a **cardinality** leak | Fixed keys: `job` + `instance` |
| No persistence | Restart = all results lost | `--persistence.file` |

---

## Summary

| Concept | In one line |
|---|---|
| Pushgateway | A cache: batch jobs push, Prometheus scrapes |
| Grouping key | The push URL (`/metrics/job/<job>/instance/<instance>`): one group per key |
| POST / PUT / DELETE | Replace same-named metrics / replace the group / remove the group |
| `honor_labels: true` | Keep the pushed `job` and `instance` |
| `push_time_seconds` | When the group was last pushed |
| Last-success timestamp | The only way to catch a job that stopped running |
| Persistence | `--persistence.file` keeps results across restarts |
| Textfile collector | Machine-level alternative through node_exporter |

---

## Exercises

1. A nightly job runs at 02:00 and takes up to 30 minutes. Write the `BackupTooOld` expression for production, with a sensible margin.
2. A teammate deletes the backup cron job. Which of `expense_backup_success`, `expense_backup_last_run_timestamp_seconds` and `push_time_seconds` change? Which alert fires?
3. Without `honor_labels: true`, what would `job` and `instance` be on `expense_backup_success`? Where would `mysql_backup` go?
4. The script uses POST. What would break if it used PUT for the second push?
5. Someone pushes to `/metrics/job/backup/run/$(date +%s)` on every run. What happens over a month?
6. A report-generation job runs on whichever of 5 worker VMs is free. Pushgateway or textfile collector? Why?
7. Write a query showing the average backup duration over the last 24 hours. Is that meaningful with a gauge that's overwritten on every run? What would be better?
8. The monitoring VM is replaced. What happens to the pushed metrics, with and without persistence on its disk?
