# Tiffin Center — Distributed Tracing Lab: Installation and Drills

Repo: `https://github.com/aiops-02/tiffin-traces-demo.git`

In this lab you build one EC2 server (RHEL 9 with Docker) and run three containers on it: the Tiffin Center order app (Node.js with the OpenTelemetry SDK), MySQL, and Jaeger. Terraform builds only the server. Everything on the server you do by hand, so you see each piece come up.

```text
 your browser ──► :8080  tiffin-app (Node.js + OTel SDK) ──► tiffin-mysql :3306
        │                    │  spans over OTLP/HTTP :4318
        │                    ▼
        └──────► :16686 tiffin-jaeger (stores spans, shows them)

 EC2 (RHEL 9, Docker) · security group: 22, 8080, 16686 from your IP only
 4318 and 3306 stay inside the Docker network
```

| Part | What you do | Time |
| --- | --- | --- |
| 1 | Create the server with Terraform | ~2 min + ~4 min setup |
| 2 | Log in and check the server | 3 min |
| 3 | Get the code | 1 min |
| 4 | Read the code (companion document: *OpenTelemetry and the Tiffin Center code*) | 30–40 min |
| 5 | Start the app | 3 min |
| 6 | First order, first trace | 5 min |
| 7 | Drills | 30 min |
| 8 | Clean up | 2 min |

---

## Part 1 — Create the server (from your laptop)

### 1.1 Prerequisites

```bash
aws sts get-caller-identity     # AWS CLI works, right account
terraform -version              # >= 1.6
```

To log in with SSM you also need the Session Manager plugin for the AWS CLI. Without it, use SSH.

### 1.2 Apply

```bash
git clone https://github.com/aiops-02/tiffin-traces-demo.git
cd tiffin-traces-demo/terraform
terraform init
terraform plan        # 1 instance, 1 security group, 1 IAM role + instance profile
terraform apply
```

There is nothing to edit: every setting has a default, and the security group opens only to your own public IP. To change a setting (region, instance type, disk size), copy `terraform.tfvars.example` to `terraform.tfvars` and uncomment the line.

Keep these outputs:

| Output | Use |
| --- | --- |
| `app_url` | Order page, `http://<ip>:8080` |
| `jaeger_url` | Jaeger UI, `http://<ip>:16686` |
| `ssm_command` / `ssh_command` | Log in |
| `setup_log_hint` | Follow the server setup |

### 1.3 What Terraform created

| Resource | Why |
| --- | --- |
| EC2 `t3.medium`, JoinDevOps RHEL 9 AMI | 4 GB RAM: Node + MySQL + Jaeger together |
| 50 GB gp3 root disk | The AMI has 20 GB, with only 2 GB for `/var`. Docker keeps all images, containers and volumes in `/var/lib/docker` |
| Security group | 22, 8080, 16686 from your IP only. OTLP (4318) and MySQL (3306) are never opened to the internet |
| IAM role with `AmazonSSMManagedInstanceCore` | Optional login through SSM: no SSH keys, and it still works when your IP changes. SSH with the AMI password works too |
| Userdata script | Grows the disk and installs Docker. It does **not** download or start the app |

---

## Part 2 — Log in and check the server

### 2.1 Log in

```bash
# SSM
aws ssm start-session --target <instance_id> --region us-east-1
sudo su - ec2-user
# or SSH (AMI password)
ssh ec2-user@<public_ip>
```

### 2.2 Wait for the setup

```bash
sudo tail -f /var/log/tiffin-setup.log
```

Every step prints `OK` or `SKIPPED`. Wait for `==== setup complete`, then **log out and log in again** so `ec2-user` picks up the `docker` group.

| # | Step | What it does |
| --- | --- | --- |
| 1 | Hostname | Sets `tiffin-traces` |
| 2 | Grow disk | Partition → LVM physical volume → `/` to 10 GB → all remaining space to `/var` |
| 3 | Remove podman, buildah, runc | RHEL ships podman; it conflicts with Docker CE |
| 4–5 | Docker CE repo, Docker CE + Compose + Buildx | From Docker's own RHEL repo |
| 6 | Start Docker | `systemctl enable --now docker` |
| 7 | `ec2-user` in group `docker` | Run `docker` without `sudo` (after a new login) |
| 8 | Docker data root check | `/var/lib/docker` must sit on the big `/var` |
| 9 | git, jq, tree | Tools for this lab |
| 10 | Summary | `df`, `lsblk`, `docker info` |

### 2.3 Check

```bash
docker --version
docker compose version
docker run --rm hello-world          # works without sudo
df -h / /var
docker info -f '{{.DockerRootDir}}'  # /var/lib/docker
sudo vgs                             # VFree ~0: nothing left unused
```

| Mount | Size | Why |
| --- | --- | --- |
| `/` | ~10 GB | Grown from 6 GB |
| `/var` | ~28 GB | Grown from 2 GB: all the remaining space, for Docker |

If the setup log shows `FAILED`, the line before it has the error. Fix it, then re-run the whole script (it is safe to re-run): `sudo bash /var/lib/cloud/instance/scripts/part-001`.

---

## Part 3 — Get the code

```bash
cd ~
git clone https://github.com/aiops-02/tiffin-traces-demo.git
cd tiffin-traces-demo
./scripts/disk-check.sh          # last line: disk-check: all PASS
tree -a -I '.git|terraform'
```

```text
.
├── app
│   ├── Dockerfile          how the app image is built (and where tracing is switched on)
│   ├── package.json        libraries: express, mysql2, pino, @opentelemetry/*
│   ├── tracing.js          OpenTelemetry SDK setup
│   ├── server.js           the order API, with the manual spans
│   └── public/index.html   the order page with the drill buttons
├── docker-compose.yml      3 containers + all OTEL_* settings
├── mysql/init.sql          menu and orders tables
└── scripts/                load.sh (traffic), disk-check.sh
```

---

## Part 4 — Read the code

Before starting anything, go through *OpenTelemetry and the Tiffin Center code*. Order: `docker-compose.yml` → `Dockerfile` → `package.json` → `tracing.js` → `server.js` → `init.sql`.

---

## Part 5 — Start the app

```bash
cd ~/tiffin-traces-demo
docker compose up -d --build
```

What happens, in order:

1. **Pull** `mysql:8.4` and `jaegertracing/jaeger`.
2. **Build** the app image from `app/Dockerfile`: `npm ci` installs Express, mysql2, pino and the OpenTelemetry packages.
3. **Start MySQL**. On the first start it runs `mysql/init.sql`: tables, and the menu with its stock.
4. **Start Jaeger**: it receives spans on 4318 (inside the Docker network) and serves its UI on 16686.
5. **Start the app**, only once MySQL is healthy (`depends_on: condition: service_healthy`).

```bash
docker compose ps
```

```text
NAME            STATUS
tiffin-app      Up (healthy)
tiffin-jaeger   Up
tiffin-mysql    Up (healthy)
```

```bash
docker compose logs app
```

```text
{"msg":"otel sdk","enabled":true,"exporter":"otlp","endpoint":"http://jaeger:4318"}
{"level":"info","time":"...","port":8080,"manual_spans":true,"msg":"tiffin-api listening"}
```

The first line comes from `tracing.js`. It proves the SDK started **before** the app.

Where the disk space went:

```bash
docker images
docker system df
```

---

## Part 6 — First order, first trace

### 6.1 From the browser

1. Open `app_url`. Pick **dosa**, qty **2**, click **Place order**.
2. The page shows the JSON answer, including a `trace_id`.
3. Click **Open this trace in Jaeger →**.

### 6.2 From the command line

```bash
curl -s -X POST "localhost:8080/order?item=dosa&qty=2" | jq
```

```json
{
  "item": "dosa",
  "qty": 2,
  "ok": true,
  "order_id": 1,
  "total": 126,
  "notify_mode": "sequential",
  "sms": "sent",
  "trace_id": "42fb7f40...",
  "jaeger_url": "/trace/42fb7f40..."
}
```

In Jaeger: Service **tiffin-api** → **Find Traces** → open the trace.

```text
POST /order
├─ check-stock
│  └─ SELECT
├─ calculate-bill
├─ save-order
│  ├─ START TRANSACTION
│  ├─ INSERT
│  ├─ UPDATE
│  └─ COMMIT
└─ notify
   ├─ send-sms
   └─ send-email        (starts after send-sms ends: a staircase)
```

What to look at in the span details:

- **Attributes** on `POST /order`: `http.route=/order`, `http.response.status_code`, `order.item`, `order.qty`.
- **Resource** (same on every span): `service.name=tiffin-api`, `service.version`, `deployment.environment=lab` (from `docker-compose.yml`), `host.name` (the container ID), `telemetry.sdk.*` (the OpenTelemetry Node SDK), `process.command_args` (shows `--require ./tracing.js`). The resource answers *who* sent the span.
- **Events**: a `drill` event when the order was a drill.

### 6.3 Log ↔ trace

```bash
docker compose logs app | grep '"msg":"order placed"' | tail -1
```

The log line carries `trace_id` and `span_id`. The app code never writes them: the pino instrumentation adds them. Paste the `trace_id` into Jaeger's search box and you get the same request.

---

## Part 7 — Drills

Use the buttons on the order page, or query parameters. No restart needed.

```bash
curl -s -X POST "localhost:8080/order?item=idli&qty=1&slow=db"         | jq .trace_id
curl -s -X POST "localhost:8080/order?item=vada&qty=1&slow=sms"        | jq .trace_id
curl -s -X POST "localhost:8080/order?item=idli&qty=1&slow=bill"       | jq .trace_id
curl -s -X POST "localhost:8080/order?item=pongal&qty=1&fail=stock"    | jq .trace_id
curl -s -X POST "localhost:8080/order?item=coffee&qty=1&fail=db"       | jq .trace_id
curl -s -X POST "localhost:8080/order?item=dosa&qty=1&fail=sms"        | jq .trace_id
curl -s -X POST "localhost:8080/order?item=dosa&qty=1&notify=parallel" | jq .trace_id
./scripts/load.sh 50
```

### 7.1 The three questions for every trace

1. **Is the root red?** → Did the request fail?
2. **Which bar is the longest?** → Where did the time go?
3. **Does that bar have children?** → Yes: look at the children. No: the time is in that step's own code.

### 7.2 What each drill shows

**0. Normal order (baseline)**
- Look at: the whole waterfall.
- You see: root `POST /order` ~250 ms; four steps; `send-sms` is the longest bar.
- Takeaway: know what "normal" looks like. You can't spot slow without it.

**1. `slow=db`**
- Look at: root duration, then the longest bar.
- You see: root ~2.2 s; `SELECT SLEEP(2)` under `check-stock` takes almost all of it; other steps normal.
- Takeaway: the **database** is slow, not our code. Click the span → `db.query.text`: the trace shows the exact query.

**2. `slow=sms`**
- You see: root ~1.7 s; all DB spans fast; `send-sms` (`peer.service=sms-gateway`) takes 1.5 s.
- Takeaway: an **outside service** is slow. Same symptom as drill 1 (a slow order), different cause. Only the trace tells you which.

**3. `slow=bill`**
- You see: `calculate-bill` ~800 ms with **no children**.
- Takeaway: a long span with no children means the time went into **our own code**. No database or outside call to blame.

**4. `fail=stock` (or an unknown item, `item=pizza`)**
- You see: HTTP 409 (or 404) but **nothing red**. `check-stock` → Events: `order rejected` (or `unknown item`); attribute `order.rejected=true`.
- Takeaway: red means *our system failed*. A customer getting a "no" is a normal business answer: recorded as an event, not as an error.

**5. `fail=db`**
- You see: red on `SELECT` → `check-stock` → `POST /order`. The `exception` event on `SELECT` says the table doesn't exist.
- Takeaway: follow the red **down to the lowest red span**. That's where the error started; the spans above only passed it up.

**6. `fail=sms`**
- You see: only `send-sms` is red. `notify` and the root are not; HTTP 200; the response says `"sms":"failed"`.
- Takeaway: a red child doesn't always mean the request failed. The order was saved; only the SMS failed. Always check the root's status.

**7. `notify=parallel`**
- You see: `send-sms` and `send-email` start together; `notify` lasts as long as `send-sms` (the slower one).
- Takeaway: stacked bars = parallel, staircase = sequential. In parallel, making `send-email` faster changes nothing: only the slowest child matters.

**8. Load: `./scripts/load.sh 50`**
- Look at: Jaeger search → Tags `error=true` (only failed traces), then Min Duration `1s` (only slow ones).
- Takeaway: in production you don't open every trace. You **search** for the bad ones first, then read them.

**9. Log ↔ trace**
- `docker compose logs app | grep '"status":500'` → copy the `trace_id` → paste it into Jaeger → same request.
- Takeaway: the log says *what* happened; the trace shows *where* and *how long*.

### 7.3 Span kind and status, exactly

This Jaeger version lists **Attributes** and **Resource** in the span details. Span kind and status are fields of the span itself, not attributes, so they are not in those lists. What you see in the UI:

- **Kind, indirectly:** CLIENT spans show who they called next to their name (`mysql`, `sms-gateway`, `email-gateway`). INTERNAL spans (`check-stock`, `notify`) show nothing extra.
- **Status:** an error span has a red error icon, and an `exception` event with the message and stack.

To print both fields exactly, run this on the server:

```bash
TRACE=<paste trace_id>
curl -s localhost:16686/api/traces/$TRACE | jq -r '
  .data[0].spans[] |
  [ .operationName,
    ((.tags[] | select(.key=="span.kind") | .value) // "-"),
    ((.tags[] | select(.key=="otel.status_code") | .value) // "UNSET") ] | @tsv'
```

| Run it on | Expect |
| --- | --- |
| A normal order | `server` for `POST /order`, `client` for SQL and `send-*`, `internal` for the steps; everything `UNSET` |
| `fail=stock` | Everything still `UNSET`: no error |
| `fail=db` | `ERROR` on `SELECT`, `check-stock`, `POST /order` |

### 7.4 SDK switches

Edit `docker-compose.yml` (`app` → `environment`), then `docker compose up -d app`. Put the value back afterwards.

| Change | What happens | Takeaway |
| --- | --- | --- |
| `OTEL_SDK_DISABLED: "true"` | App works; `trace_id` is `null`; nothing new in Jaeger | Tracing is added to the app, not built into it |
| `MANUAL_SPANS: "false"` | Only `POST /order` + SQL spans, flat | Auto tells you *which query*; manual tells you *which business step* |
| `EXPRESS_SPANS: "true"` | ~10 extra middleware spans per request | More spans ≠ more insight |
| `OTEL_TRACES_EXPORTER: console` | Spans printed in `docker compose logs app` | A span is just a small record; Jaeger only draws it |
| `OTEL_SERVICE_NAME: tiffin-api-v2` | New entry in Jaeger's Service list | The resource identifies who sent the span |
| `OTEL_TRACES_SAMPLER: parentbased_traceidratio` + `OTEL_TRACES_SAMPLER_ARG: "0.1"` | `./scripts/load.sh 50` → about 5 traces in Jaeger | Sampling keeps a fraction; the app doesn't change |

---

## Part 8 — Clean up

```bash
# on the server
cd ~/tiffin-traces-demo && docker compose down -v     # -v also deletes the MySQL data
# on your laptop
cd tiffin-traces-demo/terraform && terraform destroy
```

Stock ran out? `docker compose down -v && docker compose up -d` resets the menu.

## Troubleshooting

| Symptom | Check |
| --- | --- |
| `permission denied ... docker.sock` | Log out and in again (new group), or use `sudo docker` |
| `tiffin-app` keeps printing `waiting for MySQL` | `docker compose ps` (mysql healthy?), `docker compose logs mysql`; the first start takes 20–40 s |
| Page or Jaeger doesn't open | Your IP changed? Run `terraform apply` again. Check `docker compose ps` on the server |
| No `tiffin-api` in Jaeger | Place an order first; check the first app log line (`enabled`, `endpoint`) |
| `trace_id` present, trace not in Jaeger | Wait 5 s (spans are sent in batches); `docker compose logs app` for export errors |
| Every order returns 409 | Stock ran out: `docker compose down -v && docker compose up -d` |
| Jaeger empty after a restart | This Jaeger keeps traces in memory only |
| `no space left on device` | `./scripts/disk-check.sh`, `docker system df`, `docker system prune -a` |