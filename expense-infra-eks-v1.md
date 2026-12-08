# EKS Monitoring Session: App + kube-prometheus-stack (v1.2)

2026-12-08 · Sivakumar Reddy

## What we build today

The expense app runs on EKS behind an ALB, and Prometheus, Alertmanager and Grafana watch it, all installed from files in Git. We do it in phases so every piece is seen before the next one depends on it.

```text
  Browser ──► ALB ──────────► frontend x2 ──► backend x2 ──► mysql-0
  (laptop)    target groups   + exporter      metrics        + exporter
                              :9113           :9101          :9104
                                 ┆               ┆               ┆
                                 ┆   scrape /metrics (pull)      ┆
                                 ▼               ▼               ▼
  Your forms ──► Operator ──► ┌──────────────────────────────────────┐
  ServiceMonitors  forms to   │ Prometheus                           │
  PrometheusRules  config +   │ scrapes every 15s, runs the rules    │
                   reloads    │ keeps 15 days on a gp3 disk          │
                              └──────────────────────────────────────┘
                                 │ alerts                ▲ queries
                                 ▼                       │
  Slack, email  ◄──────────── Alertmanager            Grafana
  (you get paged)             (routes alerts)         (dashboards)
```

The top row is phase 2 (the app behind the ALB, each tier exposing `/metrics`); everything below it is phase 3. Prometheus never touches the app's code: it pulls `/metrics`, the Operator turns your forms into its config, Alertmanager pages you, Grafana reads Prometheus.

| Phase | Where | What | You see at the end |
| --- | --- | --- | --- |
| 1 | laptop | Terraform: VPC, EKS, ALB, 4 target groups, LB controller, EBS CSI, workstation | `https://expense.<your-domain>` answers 503 |
| 2 | workstation | The app with exporter sidecars (plain YAML) | The app works; three `/metrics` endpoints are live, nobody collects them |
| 3 | workstation | kube-prometheus-stack and blackbox (Helm), our monitoring objects (plain YAML) | Targets up, rules loaded, dashboards, an alert in Slack |

Phase 1 is already done before the session. Today we run phases 2 and 3.

**The one rule:** every deploy command only points at a file (`kubectl apply -f`, `helm upgrade --install -f`, or the kustomize pipe in 3.3). To change the cluster, change a file. Checks (`get`, `describe`, `logs`, `curl`) are free.

**The one exception: your settings.** Each student has their own domain and alert email addresses, set once in `deploy/settings.env`. Files that need them say `${DOMAIN}`, `${ALERT_EMAIL_FROM}`, `${ALERT_EMAIL_TO}`, and `deploy/render.sh` fills them in on the way to the cluster: `... | deploy/render.sh | kubectl apply -f -` or `deploy/render.sh <file> | helm ... -f -`.

The repo `aiops-v2/expense-infra-eks-v1.2`:

```text
deploy/
  settings.env                     DOMAIN, ALERT_EMAIL_FROM, ALERT_EMAIL_TO: the ONLY place
  render.sh                        fills the ${...} settings in (file or stdin -> stdout)
  namespaces.yaml                  expense, monitoring
  secrets.example/                 4 Secret YAMLs with placeholders (in Git)
  secrets/                         your filled copies (NOT in Git)
  app/                             PHASE 2  kubectl apply -f   (no settings inside)
    mysql.yaml                     StatefulSet: mysql + mysqld-exporter sidecar, 5Gi gp3 disk
    exporter-user-job.yaml         creates the MySQL 'exporter' user
    backend.yaml                   Deployment x2, metrics on 9101
    frontend.yaml                  nginx config + Deployment x2: nginx + nginx-exporter sidecar
    pdb.yaml                       keep 1 pod of each during node drains
    targetgroupbinding.yaml        frontend pods -> ALB target group
  monitoring/
    kps-values.yaml                PHASE 3a  helm (URLs and alert emails use ${...})
    blackbox-values.yaml           PHASE 3a  helm: probe modules
    objects/                       PHASE 3b  kustomize | render.sh | kubectl apply
      servicemonitors.yaml         what to scrape
      rules/expense-rules.yaml     recording rules, SLOs, alerts
      scrapeconfigs.yaml           blackbox probe jobs (targets say ${DOMAIN})
      targetgroupbindings.yaml     Grafana, Prometheus, Alertmanager -> ALB
      dashboards/*.json            4 dashboards
      kustomization.yaml           the list + dashboards -> ConfigMaps
  loadtest/k6-<profile>.yaml       smoke, steady, spike, mixed (BASE_URL says ${DOMAIN})
  deploy.sh                        app | monitoring | all | loadtest <profile>
```

## Concepts in 5 minutes

A CRD is a form template, an object is a filled form, and an Operator is the clerk who reads the forms and makes reality match them.

| Fruit shop | Kubernetes | Today |
| --- | --- | --- |
| Form template: "Fruit: color, count" | **CRD** (adds a new kind to the API) | `Prometheus`, `ServiceMonitor`, `PrometheusRule`, `ScrapeConfig`, `TargetGroupBinding` |
| Filled form: "mango, yellow, 3" | **Object** (custom resource) | `kps-prometheus`, `backend` ServiceMonitor, `expense-rules` |
| Counter clerk checks the form and files it | **API server** validates against the CRD, stores it | a wrong field is rejected at `kubectl apply` |
| The operator reads filed forms and sets up the stalls | **Operator** creates normal objects | `kps-operator` builds the Prometheus StatefulSet and writes its config |
| Someone removes a stall; the operator puts it back | **Reconcile**: reality follows the form | edit the StatefulSet by hand, it is reverted |
| No operator in the office: forms are filed, nothing happens | CRD + object, no Operator = only data | |

**Values vs objects.** Values configure the tools; objects tell the tools what to do.

| On the VM you edited | On EKS you edit | Apply with |
| --- | --- | --- |
| `prometheus.yml` global, retention flags, `remote_write` | `kps-values.yaml` -> `prometheus.prometheusSpec` | `helm upgrade kps` (3.1) |
| `alertmanager.yml` | `kps-values.yaml` -> `alertmanager.config` | `helm upgrade kps` (3.1) |
| `prometheus.yml` `scrape_configs` | `servicemonitors.yaml`, `scrapeconfigs.yaml` | the kustomize pipe (3.3) |
| `/etc/prometheus/rules/*.yml` | `rules/expense-rules.yaml` | the kustomize pipe (3.3) |
| `curl -X POST /-/reload` | nothing | the config-reloader sidecar does it |

**The five Kubernetes metric sources kps scrapes for free:** node-exporter (the machine), kubelet/cAdvisor (each container's CPU and memory), kube-state-metrics (are the objects as desired: replicas, restarts, OOMKilled), CoreDNS (can services find each other), API server (can the cluster be managed). etcd, scheduler, controller-manager and kube-proxy are switched off: AWS runs the control plane and we cannot scrape it.

## Before you start

You need a working workstation, the repo, your settings, and four filled Secret files; nothing is deployed yet.

**1. Workstation and cluster**

```bash
ssh ec2-user@<workstation_public_ip>
ws-check                                       # identity expense-ws-role, 2 nodes Ready
kubectl get crd targetgroupbindings.elbv2.k8s.aws
kubectl get sc                                 # gp3 (default)
curl -I https://expense.<your-domain>          # 503: ALB, cert and DNS work, no targets yet
```

**2. The repo**

```bash
cd ~ && git clone https://github.com/aiops-v2/expense-infra-eks-v1.2.git && cd expense-infra-eks-v1.2
cat deploy/versions.yaml                       # kube-prometheus-stack 94.5.0, blackbox 12.1.0
```

**Your settings** in `deploy/settings.env`, three lines:

| Setting | Value | Used for |
| --- | --- | --- |
| `DOMAIN` | the same as `domain_name` in your `terraform.tfvars`, lower case | Prometheus/Alertmanager/Grafana URLs, blackbox targets, k6 |
| `ALERT_EMAIL_FROM` | the Gmail account your app password belongs to (also the SMTP login) | critical-alert email sender |
| `ALERT_EMAIL_TO` | who receives critical alerts | critical-alert email recipient |

```bash
vi deploy/settings.env                                   # DOMAIN=..., ALERT_EMAIL_FROM=..., ALERT_EMAIL_TO=...
deploy/render.sh deploy/monitoring/kps-values.yaml | grep -n -E 'https://|to:|from:|auth_username'
#   your domain in the URLs, your addresses in the email receiver
```

`deploy/deploy.sh` prints these settings before it applies anything, so a wrong address shows up straight away.

**3. Secrets** (stay on the workstation, never in Git)

```bash
cp deploy/secrets.example/*.yaml deploy/secrets/
sed -i '1{/CHANGE_ME/d}' deploy/secrets/*.yaml   # drop the comment line that contains the placeholder word
grep -n CHANGE_ME deploy/secrets/*.yaml          # every value you must fill
```

| File | Fill in |
| --- | --- |
| `expense-mysql-credentials.yaml` | `MYSQL_ROOT_PASSWORD`, `DB_PASSWORD`, `JWT_SECRET` (at least 32 characters: `openssl rand -hex 32`), `EXPORTER_PASSWORD` |
| `expense-mysql-exporter-cnf.yaml` | `password=` exactly the same as `EXPORTER_PASSWORD` |
| `monitoring-grafana-admin.yaml` | Grafana admin password |
| `monitoring-alertmanager-secrets.yaml` | Slack incoming webhook URL, Gmail app password |

```bash
grep -c CHANGE_ME deploy/secrets/*.yaml          # 0 for every file
git status --short                               # nothing under deploy/secrets/
kubectl apply --dry-run=client -f deploy/app/    # every object "(dry run)"
```

Never paste filled secret files into chats or screenshots.

## Phase 2: the app with exporter sidecars

Phase 2 ends with the app answering 200 through the ALB and three `/metrics` endpoints live, but no Prometheus yet. For each step: read the file, apply it, check it. Keep a second session open with `kubectl get pods -A -w`.

**2.1 Namespaces and secrets**

```bash
cat deploy/namespaces.yaml
kubectl apply -f deploy/namespaces.yaml
kubectl apply -f deploy/secrets/
kubectl get secrets -n expense; kubectl get secrets -n monitoring
```

A Secret is stored data. Nothing runs yet.

**2.2 MySQL**

Read `deploy/app/mysql.yaml` and find: `clusterIP: None` (headless: the DNS name `mysql` points straight at the pod), the StatefulSet's `volumeClaimTemplates` (stable name `mysql-0`, its own gp3 disk), and the second container `mysqld-exporter` with a port named `metrics` (9104) that connects to `127.0.0.1` inside the same pod.

```bash
kubectl apply -f deploy/app/mysql.yaml
kubectl -n expense get pod,pvc -w            # PVC Pending -> Bound, mysql-0 -> 2/2
```

**2.3 The exporter user**

Read `deploy/app/exporter-user-job.yaml`: it waits for MySQL, then runs idempotent SQL that creates the `exporter` user with the password from the Secret. It deletes itself 5 minutes after finishing.

```bash
kubectl apply -f deploy/app/exporter-user-job.yaml
kubectl -n expense wait --for=condition=complete job/mysql-exporter-user --timeout=5m
kubectl -n expense logs job/mysql-exporter-user
```

**2.4 Backend**

Read `deploy/app/backend.yaml`: Service ports `http` 8080 and `metrics` 9101 (the backend exposes its own metrics, no sidecar), `DB_HOST: mysql` (the Service name), credentials from the Secret, readiness `/api/health/ready`.

```bash
kubectl apply -f deploy/app/backend.yaml
kubectl -n expense rollout status deploy/backend
kubectl -n expense get endpointslices -l kubernetes.io/service-name=backend    # 2 pod IPs
```

**2.5 Frontend**

Read `deploy/app/frontend.yaml`: the nginx ConfigMap has two servers, `:80` (the React app, `/api/` proxied to `backend:8080`) and `127.0.0.1:8081` (`stub_status`, visible only inside the pod); the sidecar `nginx-exporter` reads it and serves `metrics` on 9113.

```bash
kubectl apply -f deploy/app/frontend.yaml -f deploy/app/pdb.yaml
kubectl -n expense rollout status deploy/frontend
```

**2.6 Connect the ALB**

Read `deploy/app/targetgroupbinding.yaml`: Service `frontend` port 80 goes to the target group named `expense-frontend`. No ARN, so the file never changes between classes. The AWS Load Balancer Controller is the operator for this form.

```bash
kubectl apply -f deploy/app/targetgroupbinding.yaml
aws elbv2 describe-target-health \
  --target-group-arn $(aws elbv2 describe-target-groups --names expense-frontend --query 'TargetGroups[0].TargetGroupArn' --output text) \
  --query 'TargetHealthDescriptions[].[Target.Id,TargetHealth.State]' --output text     # 2 pod IPs -> healthy
curl -I https://expense.<your-domain>            # 200
```

**2.7 Check phase 2**

```bash
kubectl -n expense get pods        # mysql-0 2/2, backend 1/1 x2, frontend 2/2 x2
kubectl -n expense run curl --rm -it --image=curlimages/curl --restart=Never -- sh -c '
  curl -s mysql:9104/metrics    | grep "^mysql_up";
  curl -s frontend:9113/metrics | grep "^nginx_up";
  curl -s backend:9101/metrics  | grep -m3 http_requests_total'
```

Expected `mysql_up 1` and `nginx_up 1`. Log in to the app and add an expense; the backend counters then appear.

**Teaching point:** three exporters are live and nobody collects them. Exposing metrics and collecting them are different jobs; nothing is stored until phase 3.

## Phase 3: monitoring

Phase 3 installs the tools with Helm, then adds our objects, and Prometheus finds the app with no app pod restarted.

**3.1 kube-prometheus-stack (Helm)**

Read `deploy/monitoring/kps-values.yaml` and find these blocks:

| Block | Controls |
| --- | --- |
| `fullnameOverride: kps` | Names `kps-prometheus`, `kps-alertmanager` |
| `kubeEtcd`, `kubeScheduler`, `kubeControllerManager`, `kubeProxy`: `enabled: false` | Skip what AWS runs |
| `prometheus.prometheusSpec` | Intervals 15s, retention 15d, 10Gi gp3 disk, `cluster: expense-eks`, external URL, only objects labelled `release: kps` |
| `alertmanager.config` | Routes and receivers: warning to Slack, critical to Slack and email |
| `grafana` | Admin from Secret `grafana-admin`, datasource uid `prometheus`, sidecar that loads dashboards |

Components you don't mention keep the chart's default (on). Helm turns these values into about 100 objects, including the `Prometheus` and `Alertmanager` forms; the Operator builds the servers from those forms.

```bash
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm repo update

deploy/render.sh deploy/monitoring/kps-values.yaml | grep -n https://   # preview: URLs with your domain

deploy/render.sh deploy/monitoring/kps-values.yaml \
  | helm upgrade --install kps prometheus-community/kube-prometheus-stack -n monitoring \
      --version 94.5.0 -f - --wait --timeout 10m
```

`-f -` makes Helm read the values from the pipe, after `render.sh` filled in your settings.

It takes 3 to 6 minutes. Then check the forms and what the Operator built:

```bash
kubectl get crd | grep monitoring.coreos.com                # the new form templates
kubectl -n monitoring get prometheus,alertmanager           # the filled forms
kubectl -n monitoring get statefulset,svc,pvc               # what the Operator created
kubectl -n monitoring get pods                              # 7 pods Running
```

**3.2 Blackbox exporter (Helm)**

Read `deploy/monitoring/blackbox-values.yaml`, `config.modules`: a module says how to probe (`https_2xx`, `http_redirects_to_https`, `http_2xx_internal`, `tcp_connect`). What to probe comes in 3.3.

```bash
helm upgrade --install blackbox prometheus-community/prometheus-blackbox-exporter -n monitoring \
  --version 12.1.0 -f deploy/monitoring/blackbox-values.yaml --wait
```

**3.3 Our monitoring objects (plain YAML)**

Read the files in `deploy/monitoring/objects/`:

| File | What to notice |
| --- | --- |
| `servicemonitors.yaml` | `labels.release: kps`; `selector` matches the Service; `port: metrics` is the port NAME |
| `rules/expense-rules.yaml` | the 8 rule groups from the VM course; annotations written `{{ $labels.pod }}` exactly like on the VM |
| `scrapeconfigs.yaml` | the hand-written blackbox jobs: targets, module, and the four relabelings, now as YAML |
| `targetgroupbindings.yaml` | Grafana, Prometheus, Alertmanager Services -> their target groups by name |
| `kustomization.yaml` | lists the files; turns each dashboard JSON into a ConfigMap with label `grafana_dashboard: "1"` |

Open Prometheus -> Status -> Targets in the laptop browser once the tools are reachable, then:

```bash
# preview: what will be applied, with your domain filled in
kubectl kustomize deploy/monitoring/objects/ | deploy/render.sh | grep -E '^kind:|^  name:|https?://'

# apply: build -> fill ${DOMAIN} -> apply
kubectl kustomize deploy/monitoring/objects/ | deploy/render.sh | kubectl apply -f -

kubectl -n expense get servicemonitors,prometheusrules
kubectl -n monitoring get scrapeconfig,targetgroupbinding
kubectl -n monitoring get configmap -l grafana_dashboard=1
```

Don't use `kubectl apply -k deploy/monitoring/objects/` directly: it skips `render.sh`, and the blackbox targets would contain the literal text `${DOMAIN}`. `kubectl delete -k` is fine (it goes by name).

From the laptop browser (the tools only answer your admin IP; from the workstation they return 404):

- `https://grafana.<your-domain>`, `https://prometheus.<your-domain>`, `https://alertmanager.<your-domain>` open.
- Prometheus -> Targets: `serviceMonitor/expense/backend/0` (2), `frontend/0` (2), `mysql/0` (1), `scrapeConfig/monitoring/blackbox-public` (3), `blackbox-internal` (2), all up.
- Status -> Rules: 8 groups OK.
- Grafana -> Dashboards -> Expense App: 4 dashboards (plus about 25 built-in Kubernetes dashboards from kps).

**The Operator moment:** no app pod restarted and nobody edited Prometheus. We added forms; the Operator turned them into scrape jobs and rules, and the config-reloader reloaded Prometheus.

**3.4 End-to-end check** (Prometheus -> Graph)

```promql
up{namespace="expense"}          # 5 series
mysql_up                         # 1
slo:availability:objective       # 0.995
probe_success                    # 1 per probe
```

## Explore and drills

Each drill breaks one link on purpose and shows how to find it; restore before the next.

**See the filled form and what the Operator built from it**

```bash
kubectl explain prometheus.spec.retention                            # the template's field
kubectl -n monitoring get prometheus kps-prometheus -o yaml | less   # the filled form: spec (yours) + status (the Operator's stamp)
kubectl -n monitoring get statefulset prometheus-kps-prometheus     # built by the Operator, not by you
```

The same value (retention 15d) is in `kps-values.yaml`, in the `Prometheus` object and in the running server: values -> form -> reality.

**See the generated prometheus.yml**

```bash
kubectl -n monitoring get secret prometheus-kps-prometheus \
  -o jsonpath='{.data.prometheus\.yaml\.gz}' | base64 -d | gunzip | grep job_name
```

This is the file you wrote by hand on the VM, now generated from objects.

| # | Break | What you see | Restore |
| --- | --- | --- | --- |
| 1 | Reconcile: `kubectl -n monitoring scale statefulset prometheus-kps-prometheus --replicas=0` | Back to 1 within seconds: the form says 1 | nothing to do |
| 2 | Silent label: `kubectl -n expense label servicemonitor backend release-` | The backend target disappears, no error anywhere | `kubectl kustomize deploy/monitoring/objects/ \| deploy/render.sh \| kubectl apply -f -` |
| 3 | Bad rule: apply a PrometheusRule whose `expr` is `sum(rate(http_requests_total[5m])` (missing bracket) | Rejected at `kubectl apply` by the admission webhook | nothing to do |
| 4 | Alert to Slack: `kubectl -n expense scale deploy/backend --replicas=0` | `BackendDown` Pending -> Firing after 2 minutes; Slack message (critical also emails) | `kubectl apply -f deploy/app/backend.yaml` (the file says 2) -> RESOLVED |
| 5 | Not collected without Prometheus: compare `up{namespace="expense"}` history with phase 2 time | No data before phase 3 | nothing to do |

Drill 2 is the lesson people remember: a ServiceMonitor without `release: kps` is ignored silently. Walk the chain: Prometheus object selector -> ServiceMonitor labels -> Service -> EndpointSlice.

**Load**

```bash
deploy/deploy.sh loadtest smoke                      # deletes the previous run, applies k6-smoke with your domain
kubectl -n expense logs -f job/k6-smoke
deploy/deploy.sh loadtest steady                     # watch expense-panels and slo-eks fill
```

By hand it is `deploy/render.sh deploy/loadtest/k6-smoke.yaml | kubectl apply -f -`; run `kubectl -n expense delete job k6-smoke` first if it ran before.

## How to change things

Every change is: edit the file, check it offline, apply that file, verify, commit. Never `kubectl edit`: the next apply or the Operator undoes it.

| You want to | Edit | Apply with |
| --- | --- | --- |
| A recording rule, an alert, an SLO target | `deploy/monitoring/objects/rules/expense-rules.yaml` | `kubectl kustomize deploy/monitoring/objects/ \| deploy/render.sh \| kubectl apply -f -` |
| Scrape a new Service | add a ServiceMonitor to `servicemonitors.yaml` (`release: kps`, port name) | same as above |
| Scrape a VM or IP outside the cluster | add a ScrapeConfig with `staticConfigs` | same as above |
| A dashboard | JSON into `objects/dashboards/` + one entry in `kustomization.yaml` | same as above |
| Retention, intervals, disk, external labels, remote write | `kps-values.yaml` -> `prometheus.prometheusSpec` | the kps command from 3.1 (`render.sh ... \| helm upgrade ... -f -`) |
| Alertmanager routes and receivers | `kps-values.yaml` -> `alertmanager.config` | the kps command from 3.1 |
| The domain or the alert email addresses | `deploy/settings.env` (and `domain_name` in `terraform.tfvars`) | `deploy/deploy.sh monitoring` |
| The app (replicas, image, env) | `deploy/app/<tier>.yaml` | `kubectl apply -f deploy/app/<tier>.yaml` |
| nginx config | `deploy/app/frontend.yaml` | apply + `kubectl -n expense rollout restart deploy/frontend` |
| A password or webhook | `deploy/secrets/*.yaml` | `kubectl apply -f deploy/secrets/` + restart the pod that reads it |

If you're unsure which command applies, `deploy/deploy.sh monitoring` runs all of the monitoring ones in order.

**Example: a new alert** in `rules/expense-rules.yaml`, group `expense_k8s_extra`:

```yaml
        - alert: BackendRestartingOften
          expr: increase(kube_pod_container_status_restarts_total{namespace="expense", container="backend"}[30m]) > 3
          for: 5m
          labels:
            severity: warning          # warning -> Slack, critical -> Slack + email
          annotations:
            summary: "Backend pod {{ $labels.pod }} restarted {{ $value }} times in 30m"
```

Check it offline, then apply:

```bash
yq '.spec' deploy/monitoring/objects/rules/expense-rules.yaml > /tmp/rules.yaml
promtool check rules /tmp/rules.yaml
kubectl kustomize deploy/monitoring/objects/ | deploy/render.sh | kubectl apply -f -
```

Prometheus -> Alerts shows it `Inactive`. To prove it fires, lower the threshold to `> 0` and delete a backend pod; then put it back.

**Example: a new dashboard.** Build it in Grafana, export the JSON model, set a fixed `uid` and datasource `{"type":"prometheus","uid":"prometheus"}`, save it as `objects/dashboards/<name>.json`, copy one `configMapGenerator` entry in `kustomization.yaml` for it, and apply with the kustomize pipe above. A dashboard saved only in the Grafana UI is lost when the cluster is rebuilt.

**Removing something:** `kubectl apply` does not delete objects you removed from a file. Run `kubectl delete -f <file>` (or delete by name) first, then remove it from Git.

Finish every change with `git commit` and `git push`: the file in Git is what runs.

## Clean up and troubleshooting

At the end of class, empty the cluster in this order, then destroy the stage from the laptop.

```bash
# workstation
kubectl delete -k deploy/monitoring/objects/          # tool target groups deregister first
helm uninstall blackbox kps -n monitoring
kubectl delete -f deploy/app/                         # app + frontend target group binding
kubectl delete namespace expense monitoring           # PVCs -> EBS volumes deleted
kubectl get pv                                        # wait until empty

# laptop
cd expense-infra-eks-v1.2/terraform && terraform destroy
```

Next class from zero: `terraform apply` on the laptop, then on the workstation clone, set `deploy/settings.env`, fill `deploy/secrets/`, and run `deploy/deploy.sh all` (phases 2 and 3 in one go).

| Error | Cause | Fix |
| --- | --- | --- |
| `render.sh`: `DOMAIN='...' is not a domain` (or an email error) | A `settings.env` value is malformed: domain with upper case, quotes, spaces or no dot, or an email that isn't an address | One line each: `DOMAIN=yourdomain.com`, `ALERT_EMAIL_FROM=you@gmail.com`, `ALERT_EMAIL_TO=you@example.com` |
| Blackbox targets show `${DOMAIN}` literally, probes fail | Objects applied with `kubectl apply -k` (skipped render.sh) | Re-apply with `kubectl kustomize deploy/monitoring/objects/ \| deploy/render.sh \| kubectl apply -f -` |
| Alert links or Grafana redirects point at the wrong domain | `settings.env` differs from `domain_name` in `terraform.tfvars` | Make them equal, rerun the kps command |
| `grep -c CHANGE_ME` never reaches 0 | Line 1 comment of each example contains the word | `sed -i '1{/CHANGE_ME/d}' deploy/secrets/*.yaml` |
| Backend log `JWT_SECRET must be at least 32 characters` | Secret too short | `openssl rand -hex 32` -> file -> `kubectl apply -f deploy/secrets/` -> `kubectl -n expense rollout restart deploy/backend` |
| `mysql_up 0` | `.my.cnf` password differs from `EXPORTER_PASSWORD`, or the Job failed | Make them equal, apply secrets, re-apply the Job, `kubectl -n expense delete pod mysql-0` |
| `CreateContainerConfigError` | A Secret or key missing | `kubectl -n expense describe pod <pod>` |
| `ImagePullBackOff` | Wrong image tag or Docker Hub rate limit | `kubectl -n expense describe pod <pod>` |
| Targets unhealthy in the target group, "Request timed out" | Node security group misses the port from the ALB | Terraform `alb.tf` node SG rules |
| `no matches for kind "ServiceMonitor"` | Phase 3b before kps (CRDs missing) | Run 3.1 first |
| `helm install kps` times out | A pod Pending (CPU, memory) or PVC not bound | `kubectl -n monitoring get pods,pvc`, then `describe` |
| ServiceMonitor applied, no target | `release: kps` missing, port name not `metrics`, selector mismatch | Walk the chain: Prometheus -> ServiceMonitor -> Service -> EndpointSlice |
| PrometheusRule rejected | PromQL syntax | Read the error; `promtool check rules` |
| Grafana/Prometheus 404 | Your IP is not in the admin list (or you are on the workstation) | Open them from the laptop |
| Changed nginx config not live | subPath mount does not reload | `kubectl -n expense rollout restart deploy/frontend` |
| Removed a file, object still there | `kubectl apply` does not prune | `kubectl delete -f <file>` |
