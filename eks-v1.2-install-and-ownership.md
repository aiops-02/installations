# EKS observability lab — install, kube-prometheus-stack, alert ownership, drills (student guide)

2026-12-09 · Sivakumar Reddy

One `terraform apply` builds an EKS cluster, the expense app, the monitoring stack, alerts and dashboards. Then we learn what **kube-prometheus-stack** gives us, **who owns which alert** (platform team vs app team), and break things on purpose to watch each alert reach the right team.

Repo: **https://github.com/aiops-02/expense-infra-eks-v1.2.git**

---

## Part A — Install

### A1. Get the repo (laptop)

```bash
git clone https://github.com/aiops-02/expense-infra-eks-v1.2.git
cd expense-infra-eks-v1.2
```

**Secrets and Git.** `terraform.tfvars` holds your Slack webhooks and Gmail app password. It is listed in `.gitignore`, so Git never picks it up: you can commit and push your own copy of the repo safely. Check before any push:

```bash
git check-ignore -v terraform/terraform.tfvars          # prints the .gitignore line = ignored ✔
git ls-files | grep -E 'tfstate|terraform\.tfvars$'      # must print nothing
grep -n 'hooks.slack' terraform/terraform.tfvars.example # must print nothing (placeholders only)
```

GitHub **push protection** rejects any commit that contains a Slack webhook URL, even in an example file and even a fake one that looks real. If a push is rejected: remove the URL from the file, `git commit --amend --no-edit`, check `git log -p | grep hooks.slack` prints nothing, push again. Never click "allow secret".

### A2. Two Slack channels and their webhooks

In Slack, create `#expense-alerts` and `#platform-alerts`, and one incoming webhook for each (Slack app → Incoming Webhooks → Add New Webhook → pick the channel). Also create a Gmail app password.

### A3. Fill tfvars and apply (laptop)

```bash
cd terraform
cp terraform.tfvars.example terraform.tfvars
vi terraform.tfvars
```

| Variable | Value |
| --- | --- |
| `domain_name` | your Route 53 public hosted zone, e.g. `daws90s.shop` |
| `admin_principal_arn` | `aws sts get-caller-identity --query Arn` |
| `admin_cidrs` | your IP: `curl -s https://checkip.amazonaws.com` + `/32` |
| workstation AMI | as in the example |
| `slack_webhook_expense` | webhook of `#expense-alerts` |
| `slack_webhook_platform` | webhook of `#platform-alerts` |
| `smtp_password` | Gmail app password |
| `alert_email_from` | the Gmail account of that app password |
| `alert_email_expense` / `alert_email_platform` | who gets critical e-mails for each team (can be the same address) |

These are the only edits. Every other password is a lab value in Git (MySQL, JWT, Grafana `admin / ExpenseLab@123`).

```bash
terraform init
terraform apply          # ≈ 25–30 min
terraform output         # URLs, workstation IP, Grafana login
terraform plan           # right after: must say "No changes"
```

What Terraform does, in order:

| # | What | Why in this order |
| --- | --- | --- |
| 1 | VPC, EKS, ALB + 4 target groups, LB controller, EBS CSI + gp3, workstation | the stage (platform team's layer 1) |
| 2 | Namespaces `monitoring` (team=platform), `expense` (team=expense); label `kube-system` team=platform | the owner of everything inside is its namespace label |
| 3 | Secrets: Slack/Gmail (one per team, in the team's namespace), MySQL/JWT, Grafana admin | pods need them at start |
| 4 | kube-prometheus-stack, blackbox exporter (Helm) | brings the CRDs (Part B) |
| 5 | MySQL (+ exporter sidecar) → backend → frontend (+ nginx-exporter) → target group binding | the app; backend waits for MySQL |
| 6 | ServiceMonitors, ScrapeConfigs, PrometheusRules, the expense AlertmanagerConfig, tool target group bindings | need the CRDs from step 4 |
| 7 | Dashboards (ConfigMaps) | Grafana's sidecar loads them |

### A4. Check

**Browser (laptop):**

- `https://expense.<domain>`: log in, add an expense.
- `https://prometheus.<domain>` → Status → **Targets**: backend 2, frontend 2, mysql 1, blackbox all up. → **Rules**: groups `ownership`, `pod_health`, `platform`, the expense groups; **no** `kubernetes-apps` (switched off: ours replace it).
- `https://grafana.<domain>` → Dashboards:
  - folder **Platform** → **Platform / Pod health**: row *Ownership* → table *Namespace owners* shows `monitoring`, `kube-system` → platform, `expense` → expense; row *Now* → table *Firing alerts* is empty.
  - folder **Platform** → **Expense / Nodes (USE)**.
  - folder **Expense App** → **Expense / Panel types**, **Expense SLOs (EKS, edge: short windows + 15d)**, **Expense / Blackbox probes**.
- `https://alertmanager.<domain>` → Status: the config contains the root routes **and** a route with `namespace="expense"` (added by the Operator from the expense team's AlertmanagerConfig).

**Workstation:**

```bash
ssh ec2-user@<workstation_public_ip>
git clone https://github.com/aiops-02/expense-infra-eks-v1.2.git && cd expense-infra-eks-v1.2
kubectl -n expense get pods                                  # mysql-0 2/2, backend 1/1 ×2, frontend 2/2 ×2
kubectl get ns -L team                                       # the owner column
kubectl -n expense get alertmanagerconfig,prometheusrule,servicemonitor
kubectl -n monitoring get prometheusrule pod-health
kubectl apply --dry-run=client -f drills/ -R                 # every drill file is a valid Kubernetes object
```

`--dry-run=client` reads every YAML file and checks it is a valid Kubernetes object (YAML, `apiVersion`, `kind`, `name`, fields), prints `created (dry run)` and **sends nothing** to the cluster. `-R` (recursive) goes into subfolders too; `.md` files are skipped. The drills pass because they are broken only **at runtime** (an image tag that doesn't exist, a missing secret key, 16 CPUs requested), not as files.

**PromQL** (Prometheus → Graph):

```promql
count by (namespace) (kube_pod_info)                       # expense, monitoring, kube-system… not only monitoring
container_memory_working_set_bytes{namespace="expense"}    # has series
mysql_up                                                   # 1
```

**Routing check** (workstation):

```bash
kubectl -n monitoring get secret alertmanager-kps-alertmanager-generated \
  -o jsonpath='{.data.alertmanager\.yaml\.gz}' | base64 -d | gunzip > /tmp/am.yaml
amtool config routes show --config.file=/tmp/am.yaml
amtool config routes test --config.file=/tmp/am.yaml alertname=PodCrashLooping namespace=expense team=expense severity=warning     # expense only
amtool config routes test --config.file=/tmp/am.yaml alertname=BackendDown namespace=expense team=expense severity=critical         # expense critical only
amtool config routes test --config.file=/tmp/am.yaml alertname=PodCrashLooping namespace=sandbox-a severity=warning                # platform
amtool config routes test --config.file=/tmp/am.yaml alertname=NodeNotReady team=platform severity=critical node=x                 # platform-incident
amtool config routes test --config.file=/tmp/am.yaml alertname=KubePersistentVolumeFillingUp team=platform namespace=expense severity=warning   # expense AND platform
```

What the first command does: the Operator writes the **final, merged Alertmanager config** into the Secret `alertmanager-kps-alertmanager-generated`. `jsonpath` prints only the key `alertmanager.yaml.gz` (`\.` because the key name contains dots), `base64 -d` decodes it (Secrets are base64), `gunzip` decompresses it (the Operator gzips it to stay under the 1 MB Secret limit), and `> /tmp/am.yaml` saves readable YAML for `amtool`. If `scripts/check.sh` is in the repo, `scripts/check.sh --live` runs the same tests. Any result different from the comment: stop and ask.

---

## Part B — The building block: kube-prometheus-stack (kps)

kube-prometheus-stack is **one Helm chart that installs a complete monitoring stack for a Kubernetes cluster**. The platform team installs and owns it; every app team uses it through a few small objects in its own namespace.

### B1. What it installs

| Component | Kind | What it does |
| --- | --- | --- |
| **Prometheus Operator** | Deployment | The controller: watches the CRD objects (B2) and creates / configures Prometheus and Alertmanager |
| **Prometheus** | StatefulSet (made by the Operator) | Scrapes metrics, stores them (ours: 15 days), evaluates rules |
| **Alertmanager** | StatefulSet (made by the Operator) | Groups, routes, inhibits, silences alerts; sends them to Slack / e-mail |
| **Grafana** | Deployment (subchart) | Dashboards; a sidecar auto-loads dashboards and datasources from ConfigMaps |
| **kube-state-metrics** | Deployment (subchart) | Turns Kubernetes **object state** into metrics: pod phase, restarts, waiting reasons, replicas, PVC phase, namespace labels… Our pod-health alerts are built on it |
| **node-exporter** | DaemonSet (subchart) | One pod per node: CPU, memory, disk, network of the **machine** |
| **Admission webhooks** | Job + webhook | Reject a broken `PrometheusRule` at `kubectl apply` time |

It also scrapes, without installing anything: the **kubelet** and **cAdvisor** (container CPU/memory, throttling), the **API server**, **CoreDNS**. The control-plane parts AWS hides (etcd, scheduler, controller-manager, kube-proxy) are switched off in our values.

**Subchart vs CRD.** `prometheus-node-exporter`, `kube-state-metrics` and `grafana` are **subcharts**: smaller charts kps pulls in as dependencies. They create ordinary objects (a DaemonSet, a Deployment, a Service, and a ServiceMonitor so Prometheus scrapes them). A top-level key in the values with a subchart's exact name passes settings straight into that subchart:

```yaml
nodeExporter:
  enabled: true                # kps's own switch: install the subchart or not
prometheus-node-exporter:      # settings handed to the subchart
  resources:
    requests: { cpu: 20m, memory: 32Mi }
```

**CRDs are object types the Operator understands. Subcharts are just apps the chart installs; no operator is involved.**

### B2. The CRDs, in three groups

A **CRD** (Custom Resource Definition) is a new kind of form Kubernetes accepts; an **object** (custom resource) is a filled form; the **Operator** reads the forms and does the work. The Prometheus Operator's CRDs live in the API group `monitoring.coreos.com` and fall into three groups:

**Group 1 — RUN: the servers** (the Operator runs a StatefulSet for each)

| Kind | Short name | Who writes it (our model) | What it is |
| --- | --- | --- | --- |
| `Prometheus` | `prom` | Platform (through the kps values) | One Prometheus server: retention, storage, external labels, remote write, **which objects it picks up** (selectors, B3) |
| `Alertmanager` | `am` | Platform | One Alertmanager: replicas, storage, which AlertmanagerConfigs to merge |
| `PrometheusAgent` | `promagent` | (not used yet) | Prometheus in agent mode: scrape + remote-write only (later: many clusters → one central store) |
| `ThanosRuler` | `ruler` | (not used) | Rules evaluated against Thanos / long-term storage |

**Group 2 — COLLECT: what to scrape** (become scrape jobs in `prometheus.yml`)

| Kind | Short name | Who writes it | What it says |
| --- | --- | --- | --- |
| `ServiceMonitor` | `smon` | App team | "Scrape the pods behind this **Service**, on this port" |
| `PodMonitor` | `pmon` | App team | Scrape **pods** directly, no Service |
| `ScrapeConfig` | `scfg` | App team / platform | Any scrape job: static targets outside the cluster, blackbox probes, file / HTTP / DNS discovery |
| `Probe` | `prb` | (not used: we use ScrapeConfig) | Older, simpler way to define blackbox probes |

**Group 3 — ALERT: what is wrong and who is told**

| Kind | Short name | Who writes it | What it is |
| --- | --- | --- | --- |
| `PrometheusRule` | `promrule` | Both (platform: generic rules; app team: app rules) | Recording rules and alert rules, loaded into Prometheus |
| `AlertmanagerConfig` | `amcfg` | App team | The team's own routes and receivers (its Slack channel, e-mail), merged into Alertmanager, **limited to its own namespace** |

`v1` kinds are stable; `ScrapeConfig`, `AlertmanagerConfig`, `PrometheusAgent` are `v1alpha1` (newer, fields can still change between Operator versions: that's why the chart version is pinned).

```bash
kubectl api-resources --api-group=monitoring.coreos.com    # the full list on your cluster
kubectl get smon,promrule,scfg,amcfg -A                    # short names work in kubectl
```

**The Operator's two jobs:**

1. **Run the servers** (group 1): from a `Prometheus` / `Alertmanager` object it creates and keeps the StatefulSets. Scale one to 0 by hand and it comes back: the object says 1.
2. **Write their config** (groups 2 and 3): it watches every ServiceMonitor, ScrapeConfig, PrometheusRule and AlertmanagerConfig and **regenerates** `prometheus.yml`, the rule files and the Alertmanager config each time one changes. On Kubernetes nobody edits `prometheus.yml` by hand: you add an object, the Operator rewrites the file, Prometheus reloads.

Grafana is **not** run by the Operator: it is a plain Deployment from the subchart, and its sidecar loads every ConfigMap labelled `grafana_dashboard: "1"` as a dashboard.

### B3. How Prometheus decides which objects are "its own": the selectors

Anyone can create a ServiceMonitor or PrometheusRule anywhere in the cluster. The `Prometheus` object has **two filters** that decide which ones the Operator feeds into this Prometheus. Analogy: Prometheus is a post office; the **namespace selector** is the list of **streets the postman visits**; the **object selector** is the **stamp the letter must carry**. A letter is collected only if it is on a visited street **and** has the stamp.

**Filter 1 — object selector: "only objects labelled `release: kps`"** (in `kps-values.yaml.tftpl`):

```yaml
serviceMonitorSelectorNilUsesHelmValues: true
podMonitorSelectorNilUsesHelmValues: true
ruleSelectorNilUsesHelmValues: true
probeSelectorNilUsesHelmValues: true
scrapeConfigSelectorNilUsesHelmValues: true
```

Read the name as **serviceMonitorSelector** + **Nil** + **UsesHelmValues**: "if I didn't set `serviceMonitorSelector` myself (nil), build it from the Helm values". The chart then writes `matchLabels: { release: <Helm release name> }`. Our release name is `kps` (the `name` of the Terraform `helm_release`, same as the first argument of `helm install kps …`), so the selector becomes `release: kps`.

| You set the selector yourself? | Flag | Result |
| --- | --- | --- |
| Yes, e.g. `matchLabels: { team-monitored: "true" }` | ignored | your selector |
| No | **`true`** (ours) | only objects labelled `release: kps` |
| No | `false` | `{}` = every object in the cluster |

So every object a team writes carries the label, written **by the team**: the Operator does not add it.

```yaml
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
metadata:
  name: backend
  namespace: expense
  labels:
    release: kps                  # ← the stamp. Without it Prometheus silently ignores this object
spec:
  selector:
    matchLabels: { app.kubernetes.io/name: backend }   # which Service (its labels)
  namespaceSelector:
    matchNames: [expense]         # where that Service is (optional: defaults to this object's namespace)
  endpoints:
    - port: metrics               # the Service port NAME, not the number
```

**Trap:** without `release: kps`, `kubectl apply` succeeds, the object exists, there is **no error anywhere**, and the target simply never appears in Prometheus → Targets. Check with `kubectl get servicemonitors -A -L release` (empty RELEASE column = ignored).

Why `true`: explicit opt-in. Clusters often run more than one Prometheus (platform + team, or a test install), and many third-party Helm charts ship their own ServiceMonitors and rules: only objects meant for *this* Prometheus are used.

**Filter 2 — namespace selector: "in which namespaces to look"**

```yaml
serviceMonitorNamespaceSelector: {}
podMonitorNamespaceSelector: {}
ruleNamespaceSelector: {}
probeNamespaceSelector: {}
scrapeConfigNamespaceSelector: {}
```

| Value | Meaning |
| --- | --- |
| **`{}`** (ours) | **all namespaces** (an empty selector has no conditions, so everything matches) |
| not set (nil) | only Prometheus's own namespace (`monitoring`) |
| `matchLabels: { monitoring: enabled }` | only namespaces with that label (a per-namespace on/off switch, common in production) |

We need `{}` because each team keeps its objects **in its own namespace** (the expense ServiceMonitors, rules and AlertmanagerConfig live in `expense`). With nil, Prometheus would look only in `monitoring` and never see them.

Don't confuse it with `spec.namespaceSelector` **inside** a ServiceMonitor:

| Setting | Question it answers |
| --- | --- |
| `serviceMonitorNamespaceSelector` (on Prometheus, kps values) | where does Prometheus **find ServiceMonitors**? |
| `spec.namespaceSelector` (inside one ServiceMonitor) | where does **this** ServiceMonitor **find the Service** it scrapes? |

**Result in our setup:** the postman visits every street (`{}`) and collects only letters stamped `release: kps`.

```bash
kubectl -n monitoring get prometheus kps-prometheus -o yaml | grep -A2 -E 'Selector'
helm list -n monitoring                                    # NAME column: kps → the label value
```

### B4. Enforced namespace label (and why `monitoring` is excluded)

```yaml
enforcedNamespaceLabel: namespace
excludedFromEnforcement:
  - { namespace: monitoring, resource: servicemonitors }
  - { namespace: monitoring, resource: podmonitors }
  - { namespace: monitoring, resource: probes }
  - { namespace: monitoring, resource: prometheusrules }
  - { namespace: monitoring, resource: scrapeconfigs }
```

**Enforcement:** the Operator forces `namespace=<the object's own namespace>` on everything that comes from an object. For a ServiceMonitor/ScrapeConfig: on every scraped series. For a PrometheusRule: it **rewrites every query** to add `{namespace="<ns>"}` and stamps that namespace on every alert. Good for app teams:

- `BackendDown = absent(up{job="backend"} == 1)` keeps no labels of its own, but still gets `namespace="expense"` and can be routed to the expense team.
- A team can't see or alert on other namespaces' data, even by mistake.

**Exclusion:** the platform's objects in `monitoring` measure and alert on **every** namespace. kube-state-metrics reports `kube_pod_info{namespace="expense"}`; enforced, that would become `namespace="monitoring"` and every pod in the cluster would look like it lived in `monitoring`. Our generic pod-health rules would be rewritten to `{…, namespace="monitoring"}` and a CrashLoop in `expense` would never fire. So everything the platform owns in `monitoring` keeps the **real** namespace labels.

| Objects | Enforced? | Why |
| --- | --- | --- |
| In `expense` (any team namespace) | Yes | a team sees and alerts only on its own namespace |
| In `monitoring` | No (excluded) | cluster-wide by design: must keep the real `namespace` of what it measures |

The A4 check `count by (namespace) (kube_pod_info)` proves the exclusion works (all namespaces, not only `monitoring`).

### B5. What it brings from day one

- **≈ 150 default alerts**, in groups:

| Group | Examples |
| --- | --- |
| `kubernetes-apps` (**switched off**: our `pod-health` rules replace it with faster ones) | pod CrashLooping, deployment mismatch |
| `kubernetes-resources` | CPU / memory overcommit, quota almost full |
| `kubernetes-storage` | PV filling up, PV errors |
| `kubernetes-system` | kubelet down, API errors, version mismatch |
| `node-exporter` | disk filling, clock skew, network errors |
| `prometheus`, `alertmanager`, `prometheus-operator` | the stack watching itself |
| `general` | `Watchdog`, `TargetDown` |

- **Recording rules** that pre-compute common queries (CPU/memory per namespace, pod, workload), used by the dashboards.
- **≈ 25 Grafana dashboards** (folder **General**), e.g. **Kubernetes / Compute Resources / Namespace (Pods)**, **Kubernetes / Compute Resources / Pod**, **Kubernetes / Compute Resources / Node (Pods)**, **Node Exporter / Nodes**, **Kubernetes / Persistent Volumes**, plus API server, CoreDNS, kubelet, Prometheus, Alertmanager.
- **A Grafana datasource** already pointing at Prometheus (uid `prometheus`).

### B6. What the platform tunes in the values (`k8s/platform/kps-values.yaml.tftpl`)

| Area | Examples (ours) |
| --- | --- |
| Prometheus | `scrapeInterval` 15s, `retention` 15d / 8GB, PVC 10Gi gp3, `externalLabels` cluster/env, `remoteWrite` (later: Mimir), resources |
| Which objects it picks up | the selectors (B3), enforcement and its exclusions (B4) |
| Alertmanager | root route, receivers, inhibit rules, mounted Secrets (Slack, SMTP), which AlertmanagerConfigs to merge, `OnNamespace` matcher strategy |
| Default rules / dashboards | groups on/off (`kubernetesApps: false`), extra labels (`team: platform`) |
| Components | on/off (`kubeProxy`, `kubeEtcd`… off on EKS) |
| kube-state-metrics | which object labels to expose (`namespaces=[team]` → `kube_namespace_labels{label_team}`) |
| Grafana | admin Secret, `root_url`, dashboard sidecar (label, folders) |

Change = edit the file → `terraform apply` (Terraform runs the `helm upgrade`).

### B7. What kps does not do

| Need | Tool (not in kps) |
| --- | --- |
| Logs | Loki + Alloy / Promtail |
| Traces | Tempo / Jaeger + OTel Collector |
| Long-term storage, many clusters in one view | Mimir / Thanos (kps only **sends** to them with `remoteWrite`) |
| Probing URLs | blackbox exporter (separate chart, installed next to kps by the platform) |
| App metrics | the app itself (`prom-client`) and its sidecar exporters (mysqld, nginx), owned by the app team |
| Synthetic load | k6 |

### B8. See it on the cluster

```bash
kubectl get crd | grep monitoring.coreos.com                 # the CRDs
kubectl -n monitoring get deploy,sts,ds                       # Operator, Grafana, kube-state-metrics (deploy); Prometheus, Alertmanager (sts); node-exporter (ds)
kubectl -n monitoring get prometheus,alertmanager             # the two server objects ("filled forms")
kubectl -n monitoring get prometheusrules                     # kps defaults + our pod-health
kubectl -n monitoring get servicemonitors -L release          # what kps scrapes on its own, all with release=kps
kubectl -n monitoring get cm -l grafana_dashboard=1 | wc -l   # how many dashboards
kubectl -n monitoring get secret prometheus-kps-prometheus \
  -o jsonpath='{.data.prometheus\.yaml\.gz}' | base64 -d | gunzip | grep job_name   # the prometheus.yml the Operator wrote
```

---

## Part C — Alertmanager in one page

Prometheus only **decides that something is wrong** (a rule's expression is true for longer than `for:`) and sends the alert to Alertmanager. **Alertmanager decides who is told, how, and how often.** It never looks at metrics: a wrong threshold is a Prometheus rule problem; a wrong channel is an Alertmanager problem.

```text
Prometheus (rules fire) ──alerts──► Alertmanager
                                     1. dedupe     same alert from 2 Prometheus replicas → one
                                     2. inhibit    drop alerts caused by a bigger one (node down → pod noise)
                                     3. silence    drop alerts someone muted (planned maintenance)
                                     4. route      walk the route tree → pick receiver(s)
                                     5. group      bundle related alerts into one message
                                     6. notify     Slack / e-mail / webhook / PagerDuty
                                     7. repeat     remind while still firing; send RESOLVED when it clears
```

Analogy: Prometheus is the **smoke detector**; Alertmanager is the **control room** that decides whether to call the fire brigade, the flat owner or nobody, and turns ten detectors in one flat into one phone call.

### C1. The parts of the config

| Part | What it does |
| --- | --- |
| `route` | The routing tree: each alert walks it by its **labels** (`matchers`). First match wins, unless the route has `continue: true` ("deliver, then keep looking") |
| `group_by`, `group_wait`, `group_interval`, `repeat_interval` | Bundle alerts with the same label values into one message (ours: `[alertname, namespace, cluster]`); wait 30s for others to join; 2m between updates (lab); remind every 4h |
| `receivers` | Destinations: Slack, e-mail, webhook (later: our AIOps RCA agent), PagerDuty… One receiver can notify several ways |
| `inhibit_rules` | "If A fires, drop B" (when they share the given labels): one root cause, one page |
| `templates` | How messages look |
| Silences (UI / `amtool silence add`, not in the config) | A **person** muting something for a while; inhibit is a **rule** that always mutes symptoms of a known cause |

**Routing works only on labels.** An alert without its `team` / `namespace` label cannot reach the right team.

### C2. The route tree in our cluster

There is **one** tree. Every alert enters at the **root**: the top `route:` block, written by the platform in the kps values. The root is only the **entrance and the default** (its `receiver: platform` is used only when **no** child matches); nothing is sent at the root. The Operator plugs each team's `AlertmanagerConfig` in as a **child of the root, placed first, with `continue: true`**, and adds `namespace="<team's namespace>"` to it.

```text
route:                                   ← ROOT (platform, kps values). Every alert enters here.
  receiver: platform                      default: only if NO child matches
  routes:                                ← children, checked top to bottom
  ├─ 1. namespace="expense"   → #expense-alerts           continue   ← inserted by the Operator
  │      └─ severity=critical → #expense-alerts + e-mail                 from expense's AlertmanagerConfig
  ├─ 2. Watchdog / InfoInhibitor          → nowhere                      ┐
  ├─ 3. team=~".+", team!="platform"      → nowhere (STOP: the team has it)  │
  ├─ 4. NodeNotReady, ClusterWideImpact, KubeAPIDown… → [INCIDENT] #platform-alerts + e-mail │ platform's routes
  ├─ 5. severity="critical"               → #platform-alerts + e-mail    │ (kps values)
  └─ 6. catch-all                         → #platform-alerts             ┘
```

Why the catch-all (6): Alertmanager uses the root's default only when **no** route matched. An alert that already matched the team's route (1) would otherwise never reach the platform, even when it should (e.g. a platform alert about our volume).

```text
PodCrashLooping {namespace=expense, team=expense}
  root → 1 ✔ #expense-alerts (continue) → 2 ✘ → 3 ✔ STOP              = expense only

PodCrashLooping {namespace=sandbox-a}   (no team)
  root → 1 ✘ → 2 ✘ → 3 ✘ → 4 ✘ → 5 ✘ → 6 ✔ #platform-alerts           = platform only

KubePersistentVolumeFillingUp {namespace=expense, team=platform}
  root → 1 ✔ #expense-alerts (continue) → 3 ✘ → 4 ✘ → 5 ✘ → 6 ✔ #platform-alerts   = both

NodeNotReady {team=platform, node=…}   (no namespace)
  root → 1 ✘ → 2 ✘ → 3 ✘ → 4 ✔ [INCIDENT] #platform-alerts + e-mail, STOP   = platform only
  and its inhibit rule drops Pod*/Container* alerts on that node, in every namespace (before routing)
```

A node alert never reaches `#expense-alerts`: the expense team can't fix a node. The team learns about it by **reading `#platform-alerts`** (the `[INCIDENT]` title says "it's the cluster, not you"), and its **own symptom alerts** (BackendDown, SLO burn) still reach it if the app is really hurt.

**Test routing, don't guess it:** `amtool config routes show` / `routes test` against the generated config (A4).

---

## Part D — Who owns which alert

### D1. Who does what (the standard)

| Platform team | App team (in its own namespace) |
| --- | --- |
| **Layer 1:** EKS, node group, ALB, certificates (ACM), DNS | Deployments / StatefulSets **with their exporter sidecars** |
| Namespaces with the `team` label (+ quotas, RBAC), on request: the app team asks, the platform creates | `ServiceMonitor` per Service (label `release: kps`, port name `metrics`) |
| kps install and values (B6) | `ScrapeConfig` for its probes (blackbox modules are the platform's; *which URL* is the team's) and targets outside the cluster |
| Shared exporters: blackbox, kube-state-metrics, node-exporter | `PrometheusRule`: app alerts, every alert with `team: <name>` |
| kps default rules + the generic `pod-health` rules (CrashLoop, OOM…) for **all** namespaces | `AlertmanagerConfig` + Secret: its own Slack channel and e-mail |
| Root Alertmanager routing, inhibit rules, `#platform-alerts` | Its dashboards (ConfigMaps labelled `grafana_dashboard: "1"`) |
| Grafana + platform dashboards | |

The platform provides the **machine** (the stack, the generic rules, the root routing). The app team provides **its inputs** (what to scrape, what "broken" means for its app, where to send its alerts). The Operator joins them. (Other common model: app teams create their own namespaces and a policy such as Kyverno rejects any namespace without `team`. In the lab, `NamespaceWithoutOwner` plays that role.)

### D2. The rules

1. **The alert goes to the team that can fix it.** Writing a rule and receiving its alert are separate jobs.
2. **Cause alerts go to the owner of the cause; symptom alerts always go to the app team.** If a node dies and the expense backend goes down, the platform is paged for the node, and the expense team is still told its users are affected. It is never paged for the node itself.
3. **One root cause, one page.** Pod-level noise caused by a platform problem (a dead node) is inhibited; app Down/SLO alerts never are.
4. **The platform doesn't know any team's channel.** Each team declares its own receiver in its own namespace (`AlertmanagerConfig`). The platform owns only the root: default route, inhibit rules, its own channel.
5. **Every namespace has an owner** (label `team`). A namespace without one belongs to the platform until someone claims it, and raises `NamespaceWithoutOwner`.

Analogy: an apartment building. The association (platform) owns the building, the lifts, the water and the watchman. Each flat owner (app team) owns what happens inside the flat. The watchman sees smoke from flat 302 and calls the owner of 302. If the whole building loses water, he calls the association **and** puts a notice on the board, so every flat knows. `#platform-alerts` is that notice board.

### D3. The two channels

| Channel | Owner | Gets | Our team's job there |
| --- | --- | --- | --- |
| `#expense-alerts` (+ expense e-mail for critical) | Expense team (us) | Everything with `namespace="expense"`: our app alerts **and** the platform's pod-health alerts about our pods | **Act**: these are ours to fix |
| `#platform-alerts` (+ platform e-mail for critical) | Platform team | Platform alerts, alerts from unowned namespaces; cluster-wide events titled **`[INCIDENT]`** | **Read**: know when the cluster is the cause; don't fix |

Titles show the routing: `[FIRING] [expense] PodCrashLooping`, `[FIRING] [platform] NamespaceWithoutOwner`, `[INCIDENT] [FIRING] NodeNotReady`.

### D4. Ownership matrix

**Rule owner** = who writes and maintains the rule. **Receiver** = who is notified.

**1) Platform writes, platform receives: cluster causes → `#platform-alerts`**

| Alert | Rule from | Sev | Meaning |
| --- | --- | --- | --- |
| `NodeNotReady` | `pod-health` (ours, 1 min) | critical, **[INCIDENT]** | A worker node is gone or unhealthy |
| `ClusterWideImpact` | `pod-health` | critical, **[INCIDENT]** | Pod failures in ≥ 3 namespaces at once: likely a shared cause (node, registry, DNS, quota) |
| `KubeAPIDown`, `KubeAPIErrorBudgetBurn`, `KubeletDown` | kps built-in | critical, **[INCIDENT]** | Control plane: everyone is affected |
| `NamespaceWithoutOwner` | `pod-health` | warning | A namespace has no `team` label |
| `KubeNodeNotReady`, `KubeNodeUnreachable`, `KubeletTooManyPods` | kps built-in | warning | Node problems, slower (15 min): backup to ours |
| `KubeCPUOvercommit`, `KubeMemoryOvercommit`, `KubeQuotaAlmostFull` | kps built-in | warning | The cluster or a quota is running out of room |
| `NodeFilesystemSpaceFillingUp`, node CPU / memory / conntrack | kps built-in (node-exporter) | warning / critical | Node resources |
| `PrometheusRuleFailures`, `PrometheusNotIngestingSamples`, `AlertmanagerFailedToSendAlerts`, `PrometheusOperatorReconcileErrors` | kps built-in | warning / critical | The monitoring stack itself is broken |
| `TargetDown` for a target in `monitoring` / `kube-system` | kps built-in | warning | A platform component can't be scraped |
| Any pod-health alert in `monitoring`, `kube-system` or an **unowned** namespace | `pod-health` | warning | Nobody else can fix it |
| `Watchdog` | kps built-in | — (sent nowhere) | Always firing on purpose; if it stops, the alert pipeline is dead |

**2) Platform writes, expense team receives: the shared middle → `#expense-alerts`**

Written **once** for every namespace (`k8s/platform/rules/pod-health.yaml`). The alert carries the failing pod's `namespace`, the namespace's `team` and the pod's `node`, so it reaches the owner.

| Alert | Usually ours (the app team's) | When it's really the platform's, and how it hears |
| --- | --- | --- |
| `PodCrashLooping` | Bad config, secret or code | Many namespaces at once → `ClusterWideImpact` |
| `PodOOMKilled`, `ContainerMemoryNearLimit` | Our memory limit is too low, or a leak | Node memory pressure → node alerts |
| `PodImagePullFailing` | Wrong tag | Registry down / rate limit / NAT → `ClusterWideImpact` |
| `PodContainerConfigError` | Missing Secret / key in our namespace | — |
| `PodUnschedulable` | Our requests are too big | Cluster full → `KubeCPUOvercommit` / `KubeMemoryOvercommit` |
| `PodNotReady`, `PodRestartingOften` | Our probes / our app | Node down → `NodeNotReady` (and our pod alerts on that node are inhibited) |
| `DeploymentReplicasMismatch`, `DeploymentScaledToZero`, `StatefulSet*` | Our replicas, our rollout | Capacity → overcommit alerts |
| `JobFailed`, `ContainerCPUThrottled` | Our Job, our CPU limit | — |
| `PVCPending` | Wrong storage class in our YAML | EBS CSI broken → platform storage alerts |
| kps `TargetDown` / `KubePersistentVolumeFillingUp` for an object in `expense` | Our pod / our volume | Sent to **both** channels (us via our namespace, platform via `team=platform`) |

**3) Expense team writes, expense team receives: app behaviour → `#expense-alerts`**

| Alert | Sev | Rule file |
| --- | --- | --- |
| `BackendDown`, `NginxDown`, `MySQLDown` | critical (+ e-mail) | `k8s/expense/monitoring/rules/expense-rules.yaml` |
| `BackendHighErrorRate`, `BackendHighLatencyP99`, `MySQLConnectionsHigh` | warning | 〃 |
| `AvailabilitySLOFastBurn`, `LatencySLOFastBurn` / `…SlowBurn`, `AvailabilitySLO15dOverBudget` | critical / warning | 〃 |
| `ProbeFailed` (our URL), `CertExpiringSoon` (our URL; the ACM cert is Terraform's: the description says to check the ACM validation) | critical / warning | 〃 |

These are **never** inhibited by platform alerts: even when the cause is a node, our customers are affected.

### D5. Who owns which files

| Platform (`terraform/`, `k8s/platform/`) | Expense team (`k8s/expense/`) |
| --- | --- |
| Cluster, node group, ALB, DNS | App YAML (MySQL, backend, frontend) with sidecars |
| kps + blackbox values, root Alertmanager config, `#platform-alerts` | ServiceMonitors, ScrapeConfigs (our URL) |
| `pod-health` rules (`ownership`, `pod_health`, `platform` groups) | `expense-rules` |
| Namespaces and their `team` labels | `AlertmanagerConfig` + Secret `alerting-secrets` (our channel, our e-mail) |
| Dashboards **Platform / Pod health**, **Expense / Nodes (USE)** | Dashboards **Expense / Panel types**, **Expense SLOs**, **Expense / Blackbox probes** |

In a real company these are separate repos with separate access: an app team can create ServiceMonitor / PrometheusRule / AlertmanagerConfig **only in its own namespace** (RBAC). In the lab they are folders of one repo, applied by one `terraform apply`.

### D6. When team #21 joins

1. The team asks; the platform creates its namespace with label `team: <name>`.
2. In its namespace: a Secret with its Slack webhook (and SMTP password) + an `AlertmanagerConfig` with its channel and e-mail (copy ours), label `release: kps`.
3. Its workloads with exporter sidecars, ServiceMonitors and PrometheusRules (label `release: kps`, every alert with `team: <name>`).
4. CrashLoop, OOM, ImagePull… already work for it: the platform wrote those once.

Skip step 2 and its alerts are dropped (route 3 sends `team=<name>` nowhere, expecting its config). Step 2 comes before step 3.

---

## Part E — Drills

### E1. What to keep open

| Window | Exactly |
| --- | --- |
| Grafana (main) | folder **Platform** → **Platform / Pod health**, variables `team` = All, `namespace` = `expense` (drills 13–15: `namespace` = All) |
| Grafana (app view, drills 7, 8, 15) | folder **Expense App** → **Expense / Panel types** and **Expense / Blackbox probes** |
| Prometheus | `https://prometheus.<domain>/alerts`: watch Inactive → Pending → Firing |
| Alertmanager | `https://alertmanager.<domain>`: the alert's labels (`team`, `namespace`, `node`); tick **Inhibited** to see the ones held back |
| Slack | `#expense-alerts` and `#platform-alerts` side by side |
| Terminal | second SSH session: `kubectl -n expense get pods -w` |

**For each drill:** apply → open the dashboard and panel in the table → watch Pending → Firing in Prometheus → check it lands in the **right channel and not the other** → find the cause with kubectl → undo → watch it resolve (`[RESOLVED]` message).

Drills 02–05, 11 and 12 are **bare Pods** (no Deployment), so they raise only their own alert, not also `DeploymentReplicasMismatch`. Drills 01, 06, 10 and 13 are Deployments, and raise that extra alert too. Pod names: `kubectl -n expense get pods -l drill=true`.

### E2. App-team drills (expect `#expense-alerts`, nothing in `#platform-alerts`)

| # | Break | Undo | Alert | ≈ fires |
| --- | --- | --- | --- | --- |
| 1 | `kubectl apply -f drills/01-crashloop.yaml` | `kubectl delete -f drills/01-crashloop.yaml` | PodCrashLooping (+ DeploymentReplicasMismatch) | 2–3 min |
| 2 | `kubectl apply -f drills/02-image-pull.yaml` | `kubectl delete -f …` | PodImagePullFailing | 2–3 min |
| 3 | `kubectl apply -f drills/03-oomkilled.yaml` | `kubectl delete -f …` | PodOOMKilled → PodCrashLooping | 1 / 3 min |
| 4 | `kubectl apply -f drills/04-missing-secret-key.yaml` | `kubectl delete -f …` | PodContainerConfigError | 2–3 min |
| 5 | `kubectl apply -f drills/05-unschedulable.yaml` | `kubectl delete -f …` | PodUnschedulable | 2–3 min |
| 6 | `kubectl apply -f drills/06-readiness-fail.yaml` | `kubectl delete -f …` | PodNotReady, DeploymentReplicasMismatch | 3–4 min |
| 7 | `kubectl -n expense scale deploy/backend --replicas=0` | `… --replicas=2` or `terraform apply` | DeploymentScaledToZero, **BackendDown** (critical → e-mail), ProbeFailed | 1–3 min |
| 8 | `kubectl -n expense scale statefulset/mysql --replicas=0` | `… --replicas=1` or `terraform apply` | StatefulSetScaledToZero, **MySQLDown**, then backend PodNotReady + DeploymentReplicasMismatch, ProbeFailed | 1–4 min |
| 9 | `kubectl apply -f drills/09-job-failed.yaml` | `kubectl delete -f …` | JobFailed | ~1 min |
| 10 | `kubectl apply -f drills/10-pvc-pending.yaml` | `kubectl delete -f …` | PodUnschedulable, PVCPending (+ DeploymentReplicasMismatch) | 2–5 min |
| 11 | `kubectl apply -f drills/11-cpu-throttled.yaml` | `kubectl delete -f …` | ContainerCPUThrottled | 6–7 min |
| 12 | `kubectl apply -f drills/12-memory-near-limit.yaml` | `kubectl delete -f …` | ContainerMemoryNearLimit | 6–7 min |

### E3. Ownership drills

| # | Break | Expect in | Must NOT appear in | ≈ fires |
| --- | --- | --- | --- | --- |
| 13 | `kubectl apply -f drills/13-unowned-namespace.yaml` (namespace `sandbox-a`, no `team` label, + a crash-looping Deployment) | `#platform-alerts`: `[platform] NamespaceWithoutOwner`, `[platform] PodCrashLooping` | `#expense-alerts` | 2–3 min |
| 14 | `drills/14-cluster-wide.md`: drills 01 + 13 + `kubectl apply -f drills/14-sandbox-b.yaml` (3 namespaces crashing) | `#expense-alerts`: our PodCrashLooping; `#platform-alerts`: the sandbox ones, then **`[INCIDENT] ClusterWideImpact`** + platform e-mail | — | +1–2 min |
| 15 | `drills/15-node-down.md`: terminate the worker node **not** running `mysql-0` | `#platform-alerts`: **`[INCIDENT] NodeNotReady`** + platform e-mail. `#expense-alerts`: only BackendDown / SLO **if** the app is really hurt | pod-level alerts for pods on that node (inhibited) | 1–2 min; node replaced in 3–5 min |

Drill 15, find the right node first: `kubectl -n expense get pod mysql-0 -o wide` (its node) → pick the **other** node → `kubectl get node <name> -o jsonpath='{.spec.providerID}'` (instance id at the end) → `aws ec2 terminate-instances --instance-ids <id>`. If the node holding mysql-0 died, MySQL could stay down: its EBS disk lives in one AZ and the replacement node may start in the other.

### E4. Where to look, per drill

Default dashboard: **Platform / Pod health** (folder Platform). Panels are named *Row → Panel*.

| # | Dashboard → panel | Command that shows the cause |
| --- | --- | --- |
| 1 | Pod health → *Now → Containers waiting, by reason* (CrashLoopBackOff); *Restarts → Restarts (1h) per container* | `kubectl -n expense logs deploy/drill-01-crashloop --previous` |
| 2 | Pod health → *Now → Containers waiting, by reason* (ImagePullBackOff / ErrImagePull) | `kubectl -n expense describe pod drill-02-image-pull` → Events: `manifest unknown` |
| 3 | Pod health → *Now → Last termination reason* (OOMKilled); *Restarts → Restarts (1h) per container* | `kubectl -n expense describe pod drill-03-oomkilled` → Last State `OOMKilled`, exit 137 |
| 4 | Pod health → *Now → Containers waiting, by reason* (CreateContainerConfigError) | `kubectl -n expense describe pod drill-04-missing-secret-key` → `couldn't find key DOES_NOT_EXIST` |
| 5 | Pod health → *Workloads → Unschedulable pods* | `kubectl -n expense describe pod drill-05-unschedulable` → `Insufficient cpu` |
| 6 | Pod health → *Workloads → Not-ready pods*; *Workloads → Deployments: desired vs available* | `kubectl -n expense describe pod -l app.kubernetes.io/name=drill-06-readiness-fail` → `Readiness probe failed: 404` |
| 7 | Pod health → *Workloads → Deployments: desired vs available* (backend 0 / 0). **Expense / Panel types** → *App pods up*, *API requests per second* (drops to 0), *Share of requests failing (5xx)*. **Expense / Blackbox probes** → *Probe up / down* | `kubectl -n expense describe deploy backend` |
| 8 | Pod health → *Workloads → StatefulSets: desired vs ready*, *Not-ready pods* (backend pods turn not ready: no DB). **Expense / Panel types** → *Share of requests failing (5xx)*. **Expense / Blackbox probes** → *Probe up / down* | `kubectl -n expense get pods,pvc` |
| 9 | Pod health → *Jobs & storage → Failed Jobs* | `kubectl -n expense logs job/drill-09-job-failed` |
| 10 | Pod health → *Jobs & storage → PVC phase*; *Workloads → Unschedulable pods* | `kubectl -n expense describe pvc drill-10-data` → `storageclass "gp3-typo" not found` |
| 11 | Pod health → *Resources → CPU throttled %* | `kubectl -n expense top pod drill-11-cpu-throttled` |
| 12 | Pod health → *Resources → Memory working set / limit %* | `kubectl -n expense top pod drill-12-memory-near-limit` |
| 13 | Pod health (`namespace` = All) → *Ownership → Namespace owners* (sandbox-a: unowned); *Ownership → Firing by team* | `kubectl get namespace -L team` |
| 14 | Pod health (`namespace` = All) → *Ownership → Firing by team*; *Now → Firing alerts* (3 namespaces) | `kubectl get pods -A -o wide \| grep -v -E 'Running\|Completed'` |
| 15 | Pod health → *Ownership → Nodes not ready*; *Now → Firing alerts* (node column). **Expense / Nodes (USE)** → the node's line disappears. Built-in **Kubernetes / Compute Resources / Node (Pods)** (folder General) | `kubectl get nodes`; `kubectl describe node <node>` |

Cleanup:

```bash
kubectl -n expense delete deploy,job,pod,pvc -l drill=true
kubectl delete namespace sandbox-a sandbox-b --ignore-not-found
kubectl -n expense scale deploy/backend --replicas=2       # if drill 7 was left running
kubectl -n expense scale statefulset/mysql --replicas=1    # if drill 8 was left running
```

`terraform plan` (laptop) must say **No changes** afterwards.

### E5. Questions after the drills

- **Drill 1 vs 13:** same rule, same failure, different channel. Who wrote the rule? Who was paged? Why?
- **Drill 1 vs 2:** why did drill 1 also raise `DeploymentReplicasMismatch` and drill 2 didn't? (A bare Pod has no desired replica count.)
- **Drill 7:** kps's own `KubeDeploymentReplicasMismatch` stays silent: desired 0 = available 0, "nothing is wrong". Only `DeploymentScaledToZero`, `up` (BackendDown) and the blackbox probe notice. Then run `terraform plan`: Terraform shows the drift (replicas 0 → 2). The repo is the truth; `terraform apply` puts it back.
- **Drill 7 again:** `BackendDown` is `absent(...)`, which drops all labels. How did it still reach `#expense-alerts`? (The Operator stamped `namespace=expense`, B4.)
- **Drill 8:** one root cause, many alerts in our channel. Which one do you fix first? (This is the problem the AIOps RCA agent solves later.)
- **Drill 3:** OOMKilled is not in the logs (`logs --previous` is often empty). Only `describe` (Last State) and kube-state-metrics show it.
- **Drills 2, 4, 5:** the container never started, so `kubectl logs` shows nothing. Read the Events.
- **Drill 13:** who fixes a pod in a namespace nobody owns? What should the platform do next: find the owner, add the label, or delete the namespace?
- **Drill 14:** three namespaces failing in the same minute: coincidence or a shared cause? `ClusterWideImpact` is the platform asking that automatically, and `#platform-alerts` tells every team "it's not you".
- **Drill 15:** why weren't we paged for our pods on the dead node? Why would we still be paged if `BackendDown` fired? (Rule 2: symptoms always reach the app team.)
- Our alerts fire in 1–3 minutes on purpose (lab). The kps built-ins we replaced wait 15 minutes (`KubeContainerWaiting`: 1 hour). In production, longer `for:` avoids paging on a pod that restarts once.

---

## Part F — Day to day

| You want to… | Edit | Then |
| --- | --- | --- |
| Change replicas, image, env, resources | `k8s/expense/app/<tier>.yaml` | `terraform apply` |
| Add or change an app alert | `k8s/expense/monitoring/rules/expense-rules.yaml` (keep `team: expense`) | check, `terraform apply` |
| Change a pod-health rule (platform) | `k8s/platform/rules/pod-health.yaml` | check, `terraform apply` |
| Change our Slack channel / e-mail | `terraform.tfvars` (`slack_webhook_expense`, `alert_email_expense`) | `terraform apply` |
| Change kps settings, platform routing / inhibit rules | `k8s/platform/kps-values.yaml.tftpl` | `terraform apply`, then re-run the A4 route tests |
| Add a dashboard | export JSON → `k8s/<owner>/dashboards/<name>.json` | `terraform apply` |
| See what someone changed by hand | — | `terraform plan` (drift) |

Check before apply (workstation, after `git pull`): `scripts/check.sh` (promtool rule checks and tests, amtool config check, route tests).

Load test (optional). k6 talks to the frontend Service inside the cluster over plain HTTP; watch **Expense / Panel types** and **Expense SLOs (EKS, edge: short windows + 15d)**:

```bash
kubectl -n expense delete job k6-steady --ignore-not-found
kubectl apply -f k8s/expense/loadtest/k6-steady.yaml
kubectl -n expense logs -f job/k6-steady
```

## Part G — End of class (laptop)

```bash
cd expense-infra-eks-v1.2/terraform
terraform destroy
aws ec2 describe-volumes --filters Name=status,Values=available --query 'Volumes[].VolumeId'   # must be empty
```

Next class: `terraform apply`. Nothing else.

## Errors you may meet

| Error | Cause | Fix |
| --- | --- | --- |
| `git push`: "Push cannot contain secrets" (Slack webhook) | `terraform.tfvars` committed, or a real-looking URL in `terraform.tfvars.example` | A1: untrack tfvars, placeholders in the example, `git commit --amend`, push again. Never "allow secret" |
| `apply`: target group / DNS record already exists | Another stack with the same names is still running in the account | Destroy it first |
| Apply hangs on `helm_release.kps` | Pod Pending (resources) or PVC | `kubectl -n monitoring get pods,pvc`; `describe` |
| `no matches for kind "ServiceMonitor"` / `"AlertmanagerConfig"` | CRDs not installed yet (kps not applied first) | Run `terraform apply` again; ask if it repeats |
| `terraform plan` after apply shows changes | Something drifts on its own | Bring the plan output; don't ignore it |
| ServiceMonitor applied, no target | `release: kps` label missing (B3), port name not `metrics`, selector doesn't match the Service | Chain: Prometheus object → ServiceMonitor → Service → EndpointSlice |
| Alert fires, nothing in `#expense-alerts` | AlertmanagerConfig not picked up, or missing `team` / `namespace` label | A4 route tests; Alertmanager → Status: is there a `namespace="expense"` route? Check the alert's labels in Prometheus → Alerts |
| An expense alert shows up in `#platform-alerts` too | It has no `team: expense` label, so route 3 doesn't stop it | Add `team: expense` to the rule |
| Pod-health alerts have no `namespace` / everything is `namespace="monitoring"` | Namespace enforcement hit kps's own monitors (B4) | `excludedFromEnforcement` not applied: check `kps-values.yaml.tftpl` |
| `MySQLDown` right after apply | Exporter user not created at init | `kubectl -n expense logs mysql-0 -c mysql \| grep -i exporter`; the init script runs only on an empty volume |
| Backend `CrashLoopBackOff`: `JWT_SECRET must be at least 32 characters` | Secret too short | Fix `k8s/expense/app/secrets.yaml`, `terraform apply`, `kubectl -n expense rollout restart deploy/backend` |
| k6: 401 after signup | Cookie not carried over plain HTTP | Use the repo's `monitoring/loadtest/expense-load.js` and regenerate the Jobs |
| Destroy hangs on a namespace | Finalizer (TGB or Operator) | `kubectl get <kind> -n <ns> -o yaml \| grep -A3 finalizers` |