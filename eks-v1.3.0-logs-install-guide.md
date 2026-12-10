# EKS logs with Alloy and Loki — install and how it really works (session guide)

2026-12-10 · Sivakumar Reddy

Last session we monitored the cluster with **metrics** (Prometheus) and routed **alerts** by owner. This session adds **logs**: every container's output, searchable in Grafana, kept for 7 days in S3, with log-based alerts going to the same channels. We don't stop at the picture: for every step we look at the real thing on the cluster (the files on the node, the line formats, the watch connection, the batches, the chunks in S3, the limits).

Repo: the course repo, updated with logging: **https://github.com/aiops-02/expense-infra-eks-v1.2.git**

---

## 0. The picture

```text
every node                                    monitoring namespace
┌──────────────────────────────┐             ┌───────────────────────────────────┐
│ containers write to stdout    │             │ Loki (single binary, 1 pod)        │
│   → kubelet saves files in    │   push      │   memory + WAL: the last minutes   │──► S3 bucket: compressed
│     /var/log/pods/…           │────────────►│   ruler: LogQL alerts ─────────────┼──► Alertmanager      chunks + index
│ Alloy (1 pod per node)        │  batches    └───────────────▲───────────────────┘    (same routes,
│   watch API → who is this pod │  + labels                   │ LogQL                     same channels)
│   read files → labels →       │                           Grafana: Explore, dashboards
│   drop noise → batch → push   │
└──────────────────────────────┘
```

| Piece | Role | Analogy |
| --- | --- | --- |
| **Alloy** | collection agent, one per node (DaemonSet) | the postman of each street: picks up every letter on his street |
| **Loki** | log server: receives, indexes labels, stores, answers queries, runs log alerts | the post office |
| **S3** | where the logs actually live (7 days) | the archive room |
| **Grafana** | search and dashboards | the counter where you ask for your letters |

Decisions for our cluster: Alloy (Promtail is end of life since March 2026), Loki in single-binary mode with S3, **one tenant** (ownership by labels, like Prometheus), 7 days retention, **JSON logs** wherever we control the format.

Prometheus **pulls** numbers from targets. Logs are **pushed**: the agent next to the logs sends them to Loki.

**No OpenTelemetry is needed for logs**: the apps just print to stdout. (OTel is needed for traces, next session.)

---

## Part A — Install

### A1. Apply (laptop)

Same as last session: clone, fill `terraform/terraform.tfvars` (no new variables), apply.

```bash
git clone https://github.com/aiops-02/expense-infra-eks-v1.2.git && cd expense-infra-eks-v1.2/terraform
cp terraform.tfvars.example terraform.tfvars     # domain, admin, 2 Slack webhooks, Gmail app password, repo_url
terraform init
terraform apply                                  # ≈ 30 min
terraform plan                                   # must say "No changes"
terraform output                                 # URLs, workstation IP, Grafana login, loki_bucket
```

New in this apply:

| # | What | Why |
| --- | --- | --- |
| 1 | **Backend image `eks-1.1.0`**: writes JSON logs (the app team's code change) | fields you can query (Part B2) |
| 2 | **Frontend nginx writes JSON access logs** (ConfigMap change only, same image) | fields you can query (Part B2) |
| 3 | S3 bucket `<project>-loki-<account>-<region>` (private, encrypted, objects expire after 30 days) | where Loki keeps chunks and index |
| 4 | IAM role + **Pod Identity** association for Loki's service account | Loki gets S3 permissions without any access key |
| 5 | Loki (Helm, community chart), single binary, PVC 10Gi gp3 | the log server; the PVC holds only its write-ahead log and local cache |
| 6 | Alloy (Helm), DaemonSet, with our pipeline file `k8s/platform/alloy/config.alloy` | one collector per node |
| 7 | Loki datasource in Grafana; ServiceMonitors for Loki and Alloy; platform rules `logging-pipeline`; dashboards | see and alert on logs and on the pipeline itself |
| 8 | The expense team's log alerts: ConfigMap `expense-loki-rules` in namespace `expense` | log alerts owned by the app team |

### A2. Check (workstation)

```bash
ssh ec2-user@<workstation_public_ip>
git clone https://github.com/aiops-02/expense-infra-eks-v1.2.git && cd expense-infra-eks-v1.2

kubectl -n monitoring get pods -l app.kubernetes.io/name=loki          # loki-0 Running
kubectl -n monitoring get ds,pods -l app.kubernetes.io/name=alloy      # DESIRED = READY = number of nodes
kubectl get nodes                                                      # compare

kubectl -n expense logs deploy/frontend -c frontend --tail=3           # JSON lines
kubectl -n expense logs deploy/backend --tail=20 \
  | jq -c '{level, msg, request_id, route}'                            # every line parses
scripts/check.sh --live                                                # rules, routes, nginx -t
```

Grafana → **Explore** → datasource **Loki** → `{namespace="expense"}` → lines from the containers `frontend`, `nginx-exporter`, `backend`, `mysql`, `mysqld-exporter`. Open one line: labels `cluster, namespace, pod, container, app, node, team`, and on backend lines the structured metadata `level`.

Grafana → folder **Platform** → **Platform / Logging pipeline**; folder **Expense App** → **Expense / Logs**.

---

## Part B — Where logs come from: files on the node

**Question: "Is there one file per pod? 100 pods = 100 files?"** One file **per container**. A pod with a sidecar has two. The kubelet writes everything a container prints to stdout/stderr here:

```text
/var/log/pods/<namespace>_<pod>_<pod-uid>/<container>/<restart-count>.log

/var/log/pods/expense_frontend-6c9d…_8f2a…/frontend/0.log
/var/log/pods/expense_frontend-6c9d…_8f2a…/nginx-exporter/0.log     ← the sidecar: a second file
```

- **The number is the restart count:** after the container restarts, the kubelet writes `1.log`, then `2.log`. It keeps the previous one, which is where `kubectl logs --previous` reads from.
- **Rotation:** when a file reaches the kubelet's size limit (10 MiB by default) it is rotated and a new one starts; only a few old files are kept.
- **Format on disk:** each line is `2026-12-10T10:01:02.123Z stdout F {"level":"info",…}`: time, stream (stdout/stderr), a flag, then the app's own line.

**Question: "Container restart: does Kubernetes restart the same pod? Does the UID stay?"**

| | Container restart (same pod) | Pod replaced (new pod) |
| --- | --- | --- |
| Caused by | crash, `exit 1`, OOMKilled, liveness probe failed | pod deleted, node died, rollout, eviction |
| Done by | the **kubelet**, on the same node | the **ReplicaSet / StatefulSet** creates a new pod |
| Name / **UID** | same / **same** | new suffix (StatefulSet keeps `mysql-0`) / **new** |
| IP / node | same | new IP, maybe another node |
| `RESTARTS` | +1 | 0 |
| Log files | same folder, next file `1.log`, `2.log` | **new folder** (the UID is in the path) |
| `kubectl logs --previous` | ✅ last crash | ❌ the old pod and its files are gone |

CrashLoopBackOff = the first column repeating, with growing waits (10s, 20s, 40s… 5 min).

**Hands-on (drill L2): look at the files yourself**

```bash
NODE=$(kubectl -n expense get pod -l app.kubernetes.io/name=frontend -o jsonpath='{.items[0].spec.nodeName}')
kubectl debug node/$NODE -it --image=busybox:1.36             # a shell on the node; its disk is under /host
ls /host/var/log/pods/ | grep expense
ls /host/var/log/pods/expense_frontend-*/                     # frontend  nginx-exporter → 2 containers, 2 folders
tail -3 /host/var/log/pods/expense_frontend-*/frontend/0.log  # the on-disk format, with nginx's JSON inside
```

Second terminal: `kubectl apply -f drills/01-crashloop.yaml`, wait 2 minutes, then on the node: `ls /host/var/log/pods/expense_drill-01-*/*/` shows `0.log 1.log 2.log…` and `kubectl -n expense get pod -l drill=true -o jsonpath='{.items[0].metadata.uid}'` matches the folder name. Clean up: `kubectl delete -f drills/01-crashloop.yaml`, `exit` the debug shell, `kubectl get pods -A | grep node-debugger` and delete that pod.

---

## Part B2 — What is inside each line: log formats

**Question: "Do we need structured logs to query?"** Not strictly: Loki stores any text and you can always search text. But **structured logs give you fields instead of guesses**.

| Format | Example | How you query a field |
| --- | --- | --- |
| **JSON** | `{"status":502,"uri":"/api/expenses","request_time":0.012}` | `\| json \| status >= 500`: every field available |
| logfmt | `status=502 uri=/api/expenses` | `\| logfmt \| status >= 500` |
| **Plain text** | `10.0.1.5 - - [10/Dec/2026:10:01:02 +0000] "GET /api/x HTTP/1.1" 502 157 …` | text filters only (`\|= " 502 "`), or describe the layout with `\| pattern` |

With plain text, `|= "502"` also matches a line whose **size** or **URL** contains 502. `| json | status >= 500` can't make that mistake.

### Our four sources, three real-world cases

| Source | Format | How it got that way |
| --- | --- | --- |
| **frontend** (nginx) | JSON | **configuration**: nginx writes JSON itself (`log_format`), same image |
| **backend** (Node.js) | JSON since image `eks-1.1.0` | **code change** by the app team (pino logger), new image |
| **mysql** | plain text | **can't change it**: we parse at query time with `\| pattern` |
| ALB | AWS text files in S3 every ~5 min | not in the cluster (not a pod): Alloy can't read it; not shipped in our lab |

**Rule: JSON at the source where you own the code or config. Parse at query time where you don't.** The format is the **app team's** responsibility (their code, their nginx config); the platform only runs the pipeline.

### Frontend: nginx writes JSON (config only, same image)

The frontend's nginx config is not in the image: it comes from the ConfigMap `frontend-nginx` in `k8s/expense/app/frontend.yaml`. The image's main `nginx.conf` includes our file inside its `http {}` block, so we can define a log format at the top of our file:

```nginx
log_format json_access escape=json
  '{'
    '"time":"$time_iso8601",'
    '"remote_addr":"$remote_addr",'
    '"x_forwarded_for":"$http_x_forwarded_for",'
    '"request_id":"$request_id",'
    '"method":"$request_method",'
    '"uri":"$request_uri",'
    '"status":$status,'
    '"body_bytes_sent":$body_bytes_sent,'
    '"request_time":$request_time,'
    '"upstream_addr":"$upstream_addr",'
    '"upstream_status":"$upstream_status",'
    '"upstream_response_time":"$upstream_response_time",'
    '"user_agent":"$http_user_agent"'
  '}';

map $http_user_agent $loggable {        # don't log probes at all
  ~*kube-probe          0;              # the kubelet's readiness probe
  ~*ELB-HealthChecker   0;              # the ALB's health check
  default               1;
}

server {
  listen 80;
  access_log /dev/stdout json_access if=$loggable;
  …
  location /api/ {
    …
    proxy_set_header X-Request-ID $request_id;    # the same id goes to the backend
  }
}

server {                                # stub_status for the exporter sidecar
  listen 127.0.0.1:8081;
  access_log off;                       # scraped every 15 s: pure noise
  …
}
```

Read it line by line:

- `escape=json`: nginx escapes quotes and special characters so every line is valid JSON.
- `"status":$status` **without quotes**: a number, so `status >= 500` compares numbers. `upstream_status` and `upstream_response_time` stay strings: after a retry they can hold two values (`"502, 200"`).
- `remote_addr` is the **ALB's** address; the real user is in `x_forwarded_for`.
- `if=$loggable`: the probe lines are **never written** (drop at the source).
- `access_log off` on the stub_status server: the exporter's scrapes are never written either.
- `request_id`: nginx creates one per request and forwards it to the backend as `X-Request-ID`; the backend logs the same id (next section).

**How the change reaches the running pods.** The ConfigMap is mounted with **`subPath`** (it replaces one file, `default.conf`, and keeps the rest of the folder). A subPath mount **never updates** in a running pod: a reload would still read the old file. The Deployment carries a `config-hash` annotation: Terraform puts a hash of the config there, a new config = a new hash = a new pod template = a normal **rolling update** (2 replicas + PDB: no downtime). No manual restart.

Before applying a config change, test it (`scripts/check.sh` does it for you), with the **same nginx version as the image** (1.30):

```bash
kubectl -n expense run nginx-test --rm -i --restart=Never --image=nginx:1.30-alpine \
  --overrides='{"spec":{"containers":[{"name":"t","image":"nginx:1.30-alpine","command":["nginx","-t"],"volumeMounts":[{"name":"c","mountPath":"/etc/nginx/conf.d"}]}],"volumes":[{"name":"c","configMap":{"name":"frontend-nginx"}}]}}'
#   nginx: configuration file /etc/nginx/nginx.conf test is successful
```

### Backend: JSON from the code (image `eks-1.1.0`)

The old backend printed plain text with `console.log` (`error: POST /api/auth/signin failed: …`). The app team changed the code to use the **pino** logger and built a new image, `joindevops/expense-backend:eks-1.1.0`. Same routes, same metrics, same health endpoints: only the log lines changed. One line per request; a failed request carries its error **on the same line**:

```json
{"level":"error","time":"2026-12-10T12:46:30.897Z","service":"expense-backend","version":"eks-1.1.0",
 "req":{"method":"POST","url":"/api/auth/signin"},"request_id":"9b1e4d7c2a5f48e3b6d0c8a1f2e3d4c5",
 "res":{"statusCode":500},"err":{"type":"Error","message":"getaddrinfo ENOTFOUND mysql","code":"ENOTFOUND","stack":"Error: getaddrinfo ENOTFOUND mysql …"},
 "responseTime":46,"route":"/api/auth/signin","db_host":"mysql","msg":"POST /api/auth/signin failed: ENOTFOUND"}
```

(shown on several lines here; in the log it is one line)

| Field | Example | After `\| json` in LogQL |
| --- | --- | --- |
| `level` | `info` / `warn` / `error` / `fatal` (text) | use the structured metadata `level` (see D4) |
| `msg` | `POST /api/auth/signin failed: ENOTFOUND` | `msg` |
| `service`, `version` | `expense-backend`, `eks-1.1.0` | `service`, `version` |
| `req.method`, `req.url` | `POST`, `/api/auth/signin` | `req_method`, `req_url` (nested fields are flattened with `_`) |
| `route` | `/api/auth/signin`, `unmatched` for 404 | `route`: **the same value as the Prometheus `route` label** |
| `res.statusCode` | `500` | `res_statusCode` |
| `responseTime` | `46` (ms) | `responseTime` |
| `request_id` | from nginx's `X-Request-ID` | `request_id` |
| `err.type`, `err.message`, `err.code` | `Error`, `getaddrinfo ENOTFOUND mysql`, `ENOTFOUND` | `err_type`, `err_message`, `err_code` |
| `db_host` | `mysql` (on database errors) | `db_host` |

What the app team decided on purpose:
- **Probes and `/metrics` are never logged** (dropped at the source, like nginx).
- **Passwords, tokens, cookies are `[REDACTED]`**; SQL query text is never logged (it can contain a user's e-mail).
- **The whole stack trace is inside one line**: a multi-line stack trace in plain text becomes many unrelated log lines.
- **One line per failed request**, not two: error counts stay honest.

The app team built and pushed the image themselves (the image change is theirs; `k8s/expense/app/backend.yaml` points at `eks-1.1.0`).

### Two formats in one stream (frontend)

nginx's **error log** can't be JSON (nginx doesn't support it) and goes to stderr, into **the same container log file** as the JSON access lines. So one stream holds both. `| json` fails on an error line and LogQL marks it with `__error__`:

```logql
{namespace="expense", container="frontend"} | json | __error__=""        # only the JSON access lines
{namespace="expense", container="frontend"} | json | __error__!=""       # only what wasn't JSON (nginx errors)
```

### Text you can't change: parse when you query (MySQL)

```logql
{namespace="expense", container="mysql"}
  | pattern `<ts> <thread> [<severity>] [<code>] [<subsystem>] <msg>`
  | severity="ERROR"
```

**Hands-on (drill L8): plain text vs JSON.** In Explore, ask "which requests failed with 502?" both ways: `{container="frontend"} |= "502"` (text: also catches sizes and URLs containing 502) vs `{container="frontend"} | json | __error__="" | status = 502` (exact).

---

## Part C — How Alloy knows which pod a file belongs to: list + watch

Alloy doesn't find files and then ask about them. It works the other way round:

```text
API server ──"pod backend-abc in expense, container backend, uid 8f2a…, labels …"──► Alloy
Alloy builds the path /var/log/pods/expense_backend-abc_8f2a…/backend/*.log ──► starts reading it,
      with the labels it already has
```

**Question: "Open watch: what is it exactly? Where does the API server push, where does Alloy listen?"** Alloy doesn't listen anywhere. **Alloy opens an ordinary HTTPS request to the API server** and the API server never finishes the answer:

```text
Alloy ── GET /api/v1/pods?watch=true&fieldSelector=spec.nodeName=ip-10-0-1-23 ──► API server
      ◄──────────────────────────── response stays open ─────────────────────────────
      ◄── {"type":"ADDED",    "object":{…pod backend-abc…}}
      ◄── {"type":"MODIFIED", "object":{…pod backend-abc…}}    (e.g. it became Ready)
      ◄── {"type":"DELETED",  "object":{…pod backend-abc…}}
```

**Question: "HTTP requests complete: request, response, done?"** Usually. But HTTP can also send a response **in pieces and not end it** (`Transfer-Encoding: chunked` in HTTP/1.1, an open stream in HTTP/2). A watch is such a response: one JSON event per change, the connection stays open in between.

**Question: "Does it refresh every second?"** No. Nobody asks again. Polling = asking "anything new?" every second. A watch = being told when something happens. No change for 3 minutes = nothing sent for 3 minutes. (The API server closes a watch after some minutes on purpose; the client reopens it from the last version it saw. You never notice.)

The full pattern is **list + watch + cache** (the "informer"):

1. **List** once: all pods on my node, with a version number (`resourceVersion`).
2. **Watch** from that version: only changes from now on.
3. Keep them in a local **cache**: pod → namespace, name, container names, labels, UID.

Two consequences:
- **Each Alloy watches only its own node** (`fieldSelector=spec.nodeName=…` in our `config.alloy`). 100 nodes = 100 small watches, each with its own ~30–110 pods, not 100 copies of the whole cluster.
- **API server load grows with pod changes, not with log volume.** 10 lines/s or 10,000 lines/s: the same zero calls.

So: new pod → an `ADDED` event arrives → Alloy builds the path and starts reading. Deleted pod → `DELETED` → Alloy reads the last lines and stops. Alloy is **told**, it doesn't ask per pod or per line.

The same mechanism runs every controller in Kubernetes: the Prometheus Operator, the load balancer controller, kube-state-metrics, and `kubectl get pods -w`.

**Hands-on (drill L1): watch the watch**

```bash
# terminal 1: a local, already-authenticated door to the API server
kubectl proxy --port=8001

# terminal 2: open a watch, leave it running (-N = print each piece as it arrives)
curl -sN 'http://127.0.0.1:8001/api/v1/namespaces/expense/pods?watch=1' \
  | jq -c '{type, pod: .object.metadata.name, phase: .object.status.phase}'
#   first: one ADDED per existing pod (the "list" part) … then silence

# terminal 3: cause a change
kubectl -n expense delete pod -l app.kubernetes.io/name=backend --wait=false
#   terminal 2, instantly:
#   {"type":"MODIFIED","pod":"backend-…-abcde","phase":"Running"}    ← being terminated
#   {"type":"DELETED", "pod":"backend-…-abcde",…}
#   {"type":"ADDED",   "pod":"backend-…-xyz12","phase":"Pending"}    ← the replacement
#   {"type":"MODIFIED","pod":"backend-…-xyz12","phase":"Running"}
```

- `curl -svN '…?watch=1' 2>&1 | head -20` once: the headers show `Transfer-Encoding: chunked` and the command never returns.
- `kubectl get pods -n expense -w -v=8`: kubectl prints the request it sends, with `watch=true`.
- **Platform / Logging pipeline** → row *Kubernetes watch*: Alloy's discovery updates move only when pods are created or deleted.

---

## Part D — From file to stream: labels, processing, batches

Open `k8s/platform/alloy/config.alloy` in the repo. It has five blocks; each answers one question.

### D1. Labels per file, not per line

**Question: "Is the label work done for every line?"** No. When a pod is discovered, Alloy computes the labels **once** per container (`discovery.relabel`):

```alloy
rule { source_labels = ["__meta_kubernetes_namespace"]          target_label = "namespace" }
rule { source_labels = ["__meta_kubernetes_pod_name"]           target_label = "pod" }
rule { source_labels = ["__meta_kubernetes_pod_container_name"] target_label = "container" }
…
rule {   # the file to read, built from the pod's UID and the container name
  source_labels = ["__meta_kubernetes_pod_uid", "__meta_kubernetes_pod_container_name"]
  separator     = "/"
  target_label  = "__path__"
  replacement   = "/var/log/pods/*$1/*.log"
}
```

That label set is bound to the file. Every line read from that file gets the same labels for free. **One label set = one stream** in Loki (D4).

### D2. Processing: what is done per line (and the noise we drop)

Processing is **optional work you choose** per line (`loki.process`). Ours, in short:

```alloy
loki.process "pods" {
  stage.cri {}                       // split the kubelet format: time | stream | message

  stage.drop {                       // 1. probe / health-check noise from apps we can't fix at the source
    expression          = ".*(GET /api/health|kube-probe/|/stub_status).*"
    drop_counter_reason = "health_checks"
  }

  stage.json { expressions = { level = "level" } }      // read the text level from JSON lines
  stage.drop {                       // 2. debug lines never leave the node
    source              = "level"
    value               = "debug"
    drop_counter_reason = "debug_level"
  }

  stage.structured_metadata { values = { level = "" } } // keep level WITH the line, not as a label (D4)
  forward_to = [loki.write.default.receiver]
}
```

Lines that aren't JSON (MySQL, nginx's error log) pass `stage.json` untouched: it simply finds no `level`.

Two places to drop noise:

| Where | Who | Example | Cost |
| --- | --- | --- | --- |
| **At the source** | app team | nginx `if=$loggable`, `access_log off`; backend doesn't log probes or `/metrics` | cheapest: the line is never written |
| **In the pipeline** | platform | Alloy `stage.drop` | the line is written and read, but never leaves the node; counted by reason |

Other common stages (not needed in our lab): mask secrets (`stage.replace`), fix timestamps, glue multi-line stack traces together (`stage.multiline`), sample very chatty logs.

To add a drop rule later: add a `stage.drop` with its own `drop_counter_reason`, `terraform apply`, check the dropped counter on the Logging pipeline dashboard.

### D3. Batch and compression

**Question: "Add it to a batch? Can we see the batch? Compression like chunks in metrics?"**

```alloy
loki.write "default" {
  endpoint {
    url        = "http://loki.monitoring.svc:3100/loki/api/v1/push"
    batch_size = "1MiB"        // send when the buffer reaches 1 MiB…
    batch_wait = "1s"          // …or after 1 second, whichever comes first
  }
  external_labels = { cluster = "expense-eks" }
}
```

- **Batch** = an in-memory buffer in Alloy. Hundreds of lines a second become **one push request per second**.
- **On the wire** each push is encoded (protobuf) and compressed (snappy): a big batch travels as a small request.
- **In Loki** the lines are compressed again into **chunks** per stream (Part E): yes, like Prometheus chunks, but for text.

You can't open a batch, but you can watch the flow:

- **Alloy UI**: `kubectl -n monitoring port-forward ds/alloy 12345:12345` → `http://localhost:12345`. The graph shows our five components and what connects to what. Click `loki.process.pods` → **Live debugging**: lines passing through in real time, before and after processing.
- **Alloy's own metrics** (dashboard **Platform / Logging pipeline**, row *Alloy*): lines read/s, **dropped/s by reason** (`health_checks`, `debug_level`), bytes sent/s, send failures.

If Loki is slow or down, Alloy doesn't lose logs immediately: it remembers **how far it has read in each file** and retries. It loses lines only if the kubelet rotates and deletes a file before Alloy could read it.

### D4. Labels vs structured metadata vs fields

A **stream** = one unique label set. With our labels that is one container's log. Every label you add **multiplies** streams:

| Make `level` a label | → one container = up to 5 streams (`debug, info, warn, error, fatal`) |
| --- | --- |
| Make `request_id` or `route` a label | → thousands of streams: Loki slows down and rejects pushes (the same cardinality lesson as Prometheus) |

Three places for information:

| Where | What | How you filter |
| --- | --- | --- |
| **Labels** (the index) | where it came from: `namespace, pod, container, app, node, team` | `{container="backend"}` (fast) |
| **Structured metadata** | a few values stored next to each line, not part of the stream: `level` | `\| level=~"error\|fatal"`: no parsing needed |
| **Inside the line** | everything else: `route, err_code, request_id, status, responseTime`… | `\| json \| err_code="ENOTFOUND"` (parsed when you query) |

**One surprise you will see:** after `| json`, the line's own `level` field shows up as **`level_extracted`**. Loki already has a `level` (the structured metadata Alloy attached), so the copy parsed from the JSON gets renamed. Use `| level=...` **without** `| json` (reads the metadata, fast), and don't expect two `level`s after `| json`.

Rule: **labels = where it came from** (few values). **Everything else stays in the line.**

**Hands-on (drill L5): drop at the source and in the pipeline**

```bash
kubectl -n expense logs deploy/backend --tail=200 | grep -c '/api/health'           # 0: the backend never logs probes
kubectl -n expense logs deploy/frontend -c frontend --tail=200 | grep -c kube-probe  # 0: nginx never writes them
kubectl apply -f drills/logs/L5-noisy-probes.yaml                                    # a small pod that prints fake probe lines
kubectl -n expense logs -l drill=true --tail=5                                       # its probe lines on disk
```

Grafana → Explore → `{namespace="expense", pod=~"drill-l5.*"} |= "/api/health"` → **no lines** (Alloy dropped them). Dashboard **Platform / Logging pipeline** → *Alloy dropped/s by reason* → `health_checks` keeps rising. Teaching point: **the pipeline drop rule exists for apps you can't fix at the source.** Undo: `kubectl delete -f drills/logs/L5-noisy-probes.yaml`.

---

## Part E — Inside Loki: memory, chunks, S3, retention

**Question: "After a pod is replaced, Loki still has its logs. How long? Is it keeping them in memory? Doesn't it delete them after they streamed?"** Memory is only a waiting room. S3 is where logs live.

```text
Alloy pushes a batch
  → Loki: lines appended to the open CHUNK of their stream, in memory
          + written to a WAL (write-ahead log) on Loki's disk: a Loki restart doesn't lose them
  → a chunk is closed when it is
        full (~1.5 MB compressed)  or  idle (stream quiet 30 min)  or  old (2 h)
  → closed chunk: compressed, uploaded to S3; the index records {labels} + time → this chunk
  → removed from memory
  → stays in S3 until the retention period (7 days) ends; the compactor deletes it
```

| | Prometheus | Loki |
| --- | --- | --- |
| In memory | head block per series | open chunk per stream |
| Compressed | samples (time, number) | log lines (text compresses very well) |
| Written out | every 2 h, blocks on local disk | when full / idle / old, **to S3** |
| Index | labels → series | labels → chunks (the text is **never** indexed) |

These flush rules are written out in `loki-values.yaml.tftpl` (`chunk_target_size`, `chunk_idle_period`, `max_chunk_age`) so you can read them.

Answers:
- **In memory?** Only the last minutes to hours, until the chunk is flushed. Then memory is freed.
- **How long can I query?** For the **retention period**: `retention_period: 168h` = 7 days (the compactor deletes older chunks; the bucket also expires objects after 30 days as a safety net).
- **The pod is gone, how?** To Loki a pod is just a **label value**. `{pod="backend-…-abcde"}` works days later: the index still points to its chunks in S3.

One query reads both places: recent lines from memory, older ones from S3.

| | Old logs are on | Gone when |
| --- | --- | --- |
| `kubectl logs` | the node, in the pod's folder | the pod is deleted or the node dies |
| `kubectl logs --previous` | the previous container's file | the pod is replaced |
| **Loki** | **S3** | retention ends (7 days) |

**Hands-on: see the chunks in S3** (laptop)

```bash
BUCKET=$(terraform -chdir=terraform output -raw loki_bucket)
aws s3 ls s3://$BUCKET/ --recursive | head                         # chunk objects + index files
aws s3 ls s3://$BUCKET/ --recursive --summarize | tail -2          # how many, how big
```

Right after the install the bucket may still be empty: chunks are flushed after ~30 min idle or 2 h. That *is* the lesson.

**Hands-on (drill L3): logs outlive pods**

```bash
POD=$(kubectl -n expense get pod -l app.kubernetes.io/name=backend -o jsonpath='{.items[0].metadata.name}')
kubectl -n expense get pod $POD -o jsonpath='{.metadata.uid}{"\n"}'      # note the UID
kubectl -n expense delete pod $POD
kubectl -n expense logs $POD                                             # Error: pods "…" not found
```

Grafana → Explore → `{namespace="expense", pod="<that old name>"} | json | line_format "{{.level_extracted}} {{.msg}}"` → all its lines, still there. The new backend pod has a new name and a new UID.

---

## Part F — Streams, tenants and limits

### F1. Per stream and per tenant limits

Loki protects itself with limits (in `loki-values.yaml.tftpl` → `limits_config`):

```yaml
ingestion_rate_mb: 8              # per TENANT: MB/s accepted across all its streams (ours: the whole cluster)
ingestion_burst_size_mb: 16
per_stream_rate_limit: 1MB        # per STREAM (one container's log): MB/s (lab value: low on purpose)
per_stream_rate_limit_burst: 2MB
max_label_names_per_series: 15    # guard against label explosion
retention_period: 168h            # 7 days
```

Too much → Loki answers **`429 Too Many Requests`**. Alloy retries; if it keeps failing, those lines are dropped and counted.

- **Per stream** = per container's log. Stops one noisy container from using everything.
- **Per tenant** = the total for one tenant (F2). Stops one tenant from using the whole Loki.

Analogy: the **tenant** is one flat's water connection with its own meter and maximum flow; a **stream** is one tap in it with its own maximum. One dripping tap can't flood the flat; one flat can't drain the building.

### F2. What a tenant is (and why we have one)

A **tenant** is a separate account inside Loki. Every push and every query carries a header saying which tenant (`X-Scope-OrgID`). Each tenant's data is separate and has its own limits; a query in one tenant can't see another's logs.

**Question: "Expense is one project with components inside: what is the tenant?"** Components are **not** tenants. Frontend, backend and MySQL are **streams** inside a tenant, told apart by labels:

```text
Tenant (one flat)           → who may see it / how much it may send
 └─ streams (taps)          → {namespace="expense", container="frontend"}
                              {namespace="expense", container="backend"}
                              {namespace="expense", container="mysql"}
```

**Question: "In real clusters, is each namespace a tenant?"** Usually not: too fine-grained.

| Pattern | Tenant = | When | Downside |
| --- | --- | --- | --- |
| **Single tenant + labels** (most common inside one company; **ours**) | the cluster | teams trust each other; ownership by `team` / `namespace` labels | anyone with Loki access can query everything |
| Per team / business unit | `expense`, `payments`… | customer data, compliance; each team its own budget. A team often owns several namespaces | cluster-wide investigations need multi-tenant queries; one Grafana datasource per tenant |
| Per environment | `dev`, `prod` | keep noisy dev away from prod limits | no separation between teams in prod |
| Per namespace | every namespace | hosting platforms where each namespace is a customer | 200 tenants, 200 datasources |

**Tenants are for hard walls** (data separation, budgets); **labels are for organising.** Use the coarsest tenant that meets your security needs. Ours: `auth_enabled: false` → Loki puts everything in one tenant (named `fake`), and the `team` / `namespace` labels say who owns what.

### F3. Hands-on (drill L4): hit the per-stream limit

```bash
kubectl apply -f drills/logs/L4-noisy-stream.yaml     # one pod printing ~2–3 MB/s
```

- **Platform / Logging pipeline** → *Loki discarded/s by reason*: `per_stream_rate_limit` appears.
- Alloy pod logs on that node: `429` responses.
- `#platform-alerts`: `[platform] LokiRejectingLogs`. The platform owns limits.
- Other containers' logs keep flowing: the limit hit **one stream**, not the tenant.

Undo: `kubectl delete -f drills/logs/L4-noisy-stream.yaml`.

---

## Part G — LogQL you should know

```logql
# selectors and text
{namespace="expense"}                                                         # selector: always first, labels only
{namespace="expense", container="backend"} |= "ENOTFOUND"                     # line contains
{namespace="expense", container="backend"} |~ "ENOTFOUND|ECONNREFUSED"        # regex

# structured metadata (no parsing)
{namespace="expense", container="backend"} | level=~"error|fatal"             # backend errors

# JSON fields
{namespace="expense", container="backend"} | json | err_code=~"ENOTFOUND|ECONNREFUSED|ETIMEDOUT|PROTOCOL_CONNECTION_LOST"
{namespace="expense", container="backend"} | json | res_statusCode >= 500
{namespace="expense", container="backend"} | json | responseTime > 300 | line_format "{{.route}} {{.responseTime}}ms {{.request_id}}"
{namespace="expense", container="frontend"} | json | __error__="" | status >= 500
{namespace="expense", container="frontend"} | json | __error__="" | request_time > 0.5

# numbers from logs
sum by (route) (count_over_time({namespace="expense", container="backend"} | level=~"error|fatal" | json [5m]))      # errors by route
sum by (err_code) (count_over_time({namespace="expense", container="backend"} | json | err_code != "" [5m]))        # errors by code
sum by (status) (count_over_time({namespace="expense", container="frontend"} | json | __error__="" [1m]))         # requests by status
topk(10, sum by (pod, container) (bytes_over_time({namespace=~".+"}[5m])))                                         # noisiest streams

# one request across services
{namespace="expense"} |= "9b1e4d7c2a5f48e3b6d0c8a1f2e3d4c5"                                                       # a request_id

# a pod that no longer exists
{pod=~"drill-01.*"}
```

Selector = labels, from the index (fast). Everything after `|` scans the chunks (cost grows with the time range).

---

## Part H — Log alerts and who owns them

Loki's **ruler** evaluates LogQL rules every minute and sends firing alerts to **the same Alertmanager**, so they follow the **same route tree** and land in the **same channels** as metric alerts.

### H1. The expense team's log alerts

In the team's own namespace: `k8s/expense/monitoring/loki-rules.yaml` (ConfigMap labelled `loki_rule: "1"`):

| Alert | Fires when | Sev | Channel |
| --- | --- | --- | --- |
| `BackendErrorLogsHigh` | more than 10 backend `error` / `fatal` lines in 5 min | warning | `#expense-alerts` |
| `BackendCannotReachMySQL` | any backend line with `err_code` = `ENOTFOUND`, `ECONNREFUSED`, `ETIMEDOUT` or `PROTOCOL_CONNECTION_LOST` in 2 min | critical (+ e-mail) | `#expense-alerts` |
| `FrontendServing5xx` | more than 20 frontend JSON lines with `status >= 500` in 5 min | warning | `#expense-alerts` |

**Important:** the namespace stamping we saw for PrometheusRules is done by the Prometheus Operator, and **Loki's rules don't go through it**. So every LogQL alert carries its own `team: expense` and `namespace: expense` labels. Without them the alert can't be routed and ends in `#platform-alerts` via the catch-all. Each alert also carries a `logql` annotation: the Slack message shows the query to paste into Explore.

### H2. The platform's pipeline alerts

`k8s/platform/rules/logging-pipeline.yaml` (PrometheusRule, `team: platform`), built on Loki's and Alloy's own metrics:

| Alert | Means | Channel |
| --- | --- | --- |
| `LokiDown` | the log server is gone: nobody can search, Alloy is buffering | `#platform-alerts` + e-mail |
| `AlloyNotOnEveryNode` | some node's logs aren't collected | `#platform-alerts` |
| `LokiRejectingLogs` | a limit is hit (by reason) | `#platform-alerts` |
| `AlloyCannotSendLogs` | pushes failing | `#platform-alerts` |
| `LokiS3Errors` | Loki can't write to / read from S3 | `#platform-alerts` + e-mail |

### H3. Ownership, updated

| Platform team | Expense team |
| --- | --- |
| Alloy (DaemonSet) and **its pipeline file**: labels, drop rules, batching | its **log format**: nginx `log_format`, the backend's pino logger; dropping its own noise at the source |
| Loki: storage, S3, retention, **limits**, tenancy decision | its **log alert rules** (`loki-rules.yaml` in `expense`) |
| Pipeline alerts and **Platform / Logging pipeline** dashboard | its log panels (**Expense / Logs**) |
| A logging standard (JSON, one line per event, field names like `level`, `msg`, `request_id`, no secrets) | following it; building and pushing its own images |

The pipeline file is the platform's because it is one shared pipe for every namespace: one team's change could break everyone's logs.

### H4. Hands-on (drill L6): one cause, metric and log alerts together

```bash
kubectl -n expense scale statefulset/mysql --replicas=0
bash drills/logs/L6-signin-loop.sh            # keeps sending sign-in requests through the ALB for 3 minutes
```

Why the loop: once MySQL is gone, readiness takes the backend pods out of the Service within ~30 s, and then **no request reaches the backend, so nothing is logged**. "No logs" can mean "no traffic", not "no problem". The loop keeps requests coming so there are errors to see.

- `#expense-alerts`: `MySQLDown` (metric) and `BackendCannotReachMySQL` (log) within the same minute.
- Explore: `{namespace="expense", container="backend"} | json | err_code != "" | line_format "{{.err_code}} {{.req_method}} {{.route}} {{.request_id}}"` → `ENOTFOUND POST /api/auth/signin …`
- Explore: `{namespace="expense", container="frontend"} | json | __error__="" | status >= 500`: the users' failed requests, at the same moment.
- **Expense / Logs** → *MySQL errors by err_code* jumps.

**Read the error before you guess:** the code is `ENOTFOUND` (the **name** doesn't exist), not `ECONNREFUSED` (the server refused). MySQL sits behind a **headless** Service: with 0 pods, the DNS name `mysql` has no address at all.

Restore: `kubectl -n expense scale statefulset/mysql --replicas=1`. Correlating these by hand is the job of the AIOps agent in a later session.

### H5. Hands-on (drill L7): Loki down, nothing lost

```bash
kubectl -n monitoring scale statefulset loki --replicas=0      # Helm made it, not the Operator: it stays at 0
# wait 3 minutes; generate some app traffic (log in, add an expense)
kubectl -n monitoring scale statefulset loki --replicas=1
```

- `#platform-alerts`: `[platform] LokiDown`, then resolved.
- Alloy logs during the outage: push failures and retries.
- After Loki is back: Explore over the outage window shows the lines **from those 3 minutes**: Alloy kept its position in each file and sent them late.

(If something was changed by hand, `terraform plan` shows the drift; `terraform apply` puts everything back.)

### H6. Hands-on (drill L9): follow one request

1. Open the app, add an expense.
2. Explore: `{namespace="expense", container="frontend"} | json | __error__="" | method="POST"` → open the newest line → copy its `request_id`.
3. Explore: `{namespace="expense"} |= "<that request_id>"` → **two lines**: nginx's and the backend's, the same request seen by two services.
4. Or use **Expense / Logs** → *Follow one request* → paste the id in the `request_id` box.

This is the first step towards tracing: one id across services. Next session, traces show the same request as a timeline, with the time spent in each service and in MySQL.

---

## Part I — Where to look

| Dashboard (folder) | For |
| --- | --- |
| **Platform / Logging pipeline** (Platform) | Is the pipe healthy? Alloy read / dropped by reason / sent / failures; Loki received / discarded by reason / streams; chunks flushed; S3 errors; watch updates |
| **Expense / Logs** (Expense App) | Our logs: live view, errors by route, MySQL errors by `err_code`, slowest backend and frontend requests, frontend requests by status, noisiest streams, *Follow one request* (`request_id` box) |
| **Platform / Pod health** (Platform) | Each pod row now has a **Logs** link: opens Explore with that pod's lines |
| Explore → Loki | Ad-hoc LogQL (Part G) |
| Alloy UI (`port-forward ds/alloy 12345`) | The pipeline graph; live debugging per component |

### All drills at a glance

| Drill | Shows | Part |
| --- | --- | --- |
| L1 watch | list + watch, chunked HTTP, events only on change | C |
| L2 files on the node | one file per container, restart count, UID in the path | B |
| L3 pod replaced | logs outlive pods | E |
| L4 noisy stream | per-stream limit, `429`, `LokiRejectingLogs` → `#platform-alerts` | F |
| L5 drop rules | drop at the source vs in the pipeline, counted by reason | D |
| L6 MySQL down | metric + log alerts together, `ENOTFOUND`, "no logs ≠ no problem" | H |
| L7 Loki down | Alloy resends after an outage | H |
| L8 formats | plain text vs JSON; two formats in one stream; `\| pattern` | B2 |
| L9 follow one request | one `request_id` in frontend and backend | H |

Cleanup after drills: `kubectl -n expense delete deploy,job,pod,pvc -l drill=true`, scale MySQL back to 1 and Loki back to 1 if left at 0.

---

## Part J — Day to day and end of class

| You want to… | Edit | Then |
| --- | --- | --- |
| Change the frontend's log format | `k8s/expense/app/frontend.yaml` (ConfigMap) | `scripts/check.sh` (nginx -t), `terraform apply`: the pods roll by themselves |
| Change the backend's logs | the backend's code (app repo) → new image tag → `k8s/expense/app/backend.yaml` | `terraform apply` |
| Drop another kind of noise in the pipeline | `k8s/platform/alloy/config.alloy` → new `stage.drop` with its own reason | `terraform apply`; watch *dropped by reason* |
| Change retention or limits | `k8s/platform/loki-values.yaml.tftpl` → `limits_config` | `terraform apply` |
| Add a team log alert | `k8s/expense/monitoring/loki-rules.yaml` (keep `team` and `namespace` labels) | `terraform apply`; check Loki's ruler loaded it |
| Add a log panel | export JSON → `k8s/expense/dashboards/` | `terraform apply` |

**End of class (two steps, until the destroy fix is confirmed):**

```bash
# workstation: remove the target group bindings while the load balancer controller is healthy
kubectl delete targetgroupbindings --all -A --timeout=120s
kubectl get targetgroupbindings -A                      # must be empty
# laptop
cd expense-infra-eks-v1.2/terraform && terraform destroy
aws ec2 describe-volumes --filters Name=status,Values=available --query 'Volumes[].VolumeId'   # empty
aws s3 ls | grep loki                                                                            # gone
```

If the TGBs don't go within 2 minutes (save the load balancer controller's logs first: `kubectl -n kube-system logs deploy/aws-load-balancer-controller --tail=100`):

```bash
for t in monitoring/grafana monitoring/prometheus monitoring/alertmanager expense/frontend; do
  kubectl -n ${t%/*} patch targetgroupbinding ${t#*/} --type=merge -p '{"metadata":{"finalizers":[]}}'
done
```

## Errors you may meet

| Error | Cause | Fix |
| --- | --- | --- |
| `terraform apply` waits on the backend rollout and fails | backend image `eks-1.1.0` not found on Docker Hub | the app team pushes the image first; `docker manifest inspect joindevops/expense-backend:eks-1.1.0` |
| Explore → Loki: "no data" for `{namespace="expense"}` | Alloy not running on that node, or can't reach Loki | `kubectl -n monitoring get pods -l app.kubernetes.io/name=alloy -o wide`; Alloy logs; Logging pipeline → send failures |
| `{container="nginx"}` returns nothing | the container is called `frontend` | `{namespace="expense", container="frontend"}` |
| Frontend logs still plain text | the pods weren't rolled (subPath never reloads) | check the `config-hash` annotation changed; `kubectl -n expense rollout status deploy/frontend` |
| New frontend pods crash after a config change | nginx config error | `kubectl -n expense logs deploy/frontend -c frontend`; run the `nginx -t` check (B2); the old pods keep serving meanwhile |
| Backend logs plain text | old image still running | `kubectl -n expense get deploy backend -o jsonpath='{..image}'` must be `eks-1.1.0` |
| `\| json` shows `__error__="JSONParserErr"` | that line isn't JSON (nginx error log, MySQL) | add `\| __error__=""` to keep only JSON lines, or query that line as text |
| `\| json \| level="error"` returns nothing | after `\| json` the line's level is `level_extracted` | use `\| level="error"` **before** `\| json` (structured metadata), or `level_extracted` |
| Loki logs: `NoCredentialProviders` / `AccessDenied` (S3) | Pod Identity association or IAM policy missing | `aws eks list-pod-identity-associations --cluster-name <cluster>`; check the role's S3 policy |
| S3 bucket empty after install | chunks not flushed yet (idle 30 min / max 2 h) | wait, or generate traffic; it's normal |
| Alloy logs: `429` | a Loki limit (Part F) | Logging pipeline → discarded by reason; drop noise or raise the limit |
| Log alert fires but lands in `#platform-alerts` | the LogQL rule has no `team` / `namespace` labels | add them in `loki-rules.yaml` (H1) |
| Log alert never fires | rule not loaded (missing `loki_rule: "1"` label) or LogQL error | Loki ruler API / Loki logs; test the query in Explore first |
| Drill L6 shows no backend errors | no traffic reaches the backend once readiness fails | run the sign-in loop (H4) |
| `kubectl debug node/…` pod left behind | debug pods aren't removed on exit | `kubectl get pods -A \| grep node-debugger` → delete |
| Destroy hangs on TargetGroupBindings | load balancer controller can't release them | Part J |
