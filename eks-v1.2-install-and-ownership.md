# eks-v1.3 — Install, alert ownership, and drills (class guide)

2026-12-09 · Sivakumar Reddy

One `terraform apply` builds the cluster, the expense app, monitoring, alerts and dashboards. Then we learn **what kube-prometheus-stack gives us**, **who owns which alert**, and break things on purpose to watch each alert reach the right team. Repo: `aiops-v2/expense-infra-eks-v1.3`, built from `infra-spec-eks-v1.3.md` (updated 2026-12-09 with what Claude Code actually built). If a file name differs in the repo, trust the repo and fix this doc.

---

## Part A — Install

### A0. Commit and push the repo (laptop, once)

Claude Code left everything staged, not committed:

```bash
cd /c/learning/aiops-02/expense-infra-eks-v1.3
git status                                               # terraform.tfvars and *.tfstate must NOT be listed
git ls-files | grep -E 'tfstate|terraform\.tfvars$'      # must print nothing
grep -n 'hooks.slack' terraform/terraform.tfvars.example # must print nothing: placeholders only
git commit -m "eks v1.3: one apply, ownership-based alerting, drills"
git push -u origin main
```

GitHub **push protection** blocks any commit containing a Slack webhook URL (even a fake one that looks real). If it blocks: remove the secret, `git commit --amend --no-edit`, check `git log -p | grep hooks.slack` prints nothing, push again. Never click "allow secret".

### A1. Before the first time: remove v1.2

v1.3 uses the same names, ALB and DNS records, so only one stack can exist.

```bash
# workstation (v1.2 repo)
kubectl delete -k deploy/monitoring/objects/ --ignore-not-found
kubectl delete -f deploy/app/ --ignore-not-found
helm uninstall blackbox kps -n monitoring
kubectl delete namespace expense monitoring
# laptop
cd /c/learning/aiops-02/expense-infra-eks-v1.2/terraform && terraform destroy
```

### A2. Two Slack channels and their webhooks

In Slack, create `#expense-alerts` and `#platform-alerts`, and one incoming webhook for each (Slack app → Incoming Webhooks → Add New Webhook → pick the channel). Also have a Gmail app password ready.

### A3. Fill tfvars and apply (laptop)

```bash
cd /c/learning/aiops-02/expense-infra-eks-v1.3/terraform
cp terraform.tfvars.example terraform.tfvars
vi terraform.tfvars
```

| Variable | Value |
| --- | --- |
| `domain_name`, `admin_principal_arn`, `admin_cidrs`, workstation AMI | as in v1.2 (copy from the v1.2 `terraform.tfvars`) |
| `slack_webhook_expense` | webhook of `#expense-alerts` |
| `slack_webhook_platform` | webhook of `#platform-alerts` |
| `smtp_password` | Gmail app password |
| `alert_email_from` | the Gmail account of that app password |
| `alert_email_expense` / `alert_email_platform` | who gets critical e-mails for each team (can be the same address) |

These are the only edits, and `terraform.tfvars` never goes into Git. Every other password is a lab value in Git (MySQL, JWT, Grafana `admin / ExpenseLab@123`).

```bash
terraform init
terraform apply          # ≈ 25–30 min
terraform output         # URLs, workstation IP, Grafana login
terraform plan           # right after: must say "No changes"
```

What Terraform does, in order:

| # | What | Why in this order |
| --- | --- | --- |
| 1 | VPC, EKS, ALB + 4 target groups, LB controller, EBS CSI + gp3, workstation | the stage |
| 2 | Namespaces `monitoring` (team=platform), `expense` (team=expense); label `kube-system` team=platform | the owner of everything inside is its namespace label |
| 3 | Secrets: Slack/Gmail (one per team, in the team's namespace), MySQL/JWT, Grafana admin | pods need them at start |
| 4 | kube-prometheus-stack, blackbox exporter (Helm) | brings the CRDs (ServiceMonitor, PrometheusRule, AlertmanagerConfig…) |
| 5 | MySQL (+ exporter sidecar; exporter user created at MySQL init) → backend → frontend (+ nginx-exporter) → target group binding | the app; backend waits for MySQL |
| 6 | ServiceMonitors, ScrapeConfigs, rules (`pod-health`, `expense-rules`), expense AlertmanagerConfig, tool target group bindings | need the CRDs from step 4 |
| 7 | Dashboards (ConfigMaps) | Grafana's sidecar loads them |

On `destroy`, Terraform waits 60 s after removing the namespaces (`time_sleep`) so the EBS CSI driver can delete the volumes before the cluster goes.

### A4. Check

Laptop browser:

- `https://expense.<domain>`: log in, add an expense.
- Prometheus → Status → Targets: backend 2, frontend 2, mysql 1, blackbox all up. → Rules: groups `ownership`, `pod_health`, `platform`, the expense groups; **no** `kubernetes-apps` (switched off: ours replace it).
- Grafana → **Platform → Pod health**: Ownership row shows `monitoring` and `kube-system` → platform, `expense` → expense; Firing alerts empty. **Expense App** folder: expense-panels, slo-eks, blackbox-probes.
- Alertmanager → Status: the config contains the root routes **and** a route with `namespace="expense"` added by the Operator from the expense team's AlertmanagerConfig.

Workstation:

```bash
ssh ec2-user@<workstation_public_ip>
git clone https://github.com/aiops-v2/expense-infra-eks-v1.3.git && cd expense-infra-eks-v1.3
kubectl -n expense get pods                                  # mysql-0 2/2, backend ×2, frontend 2/2 ×2
kubectl get ns -L team                                       # the owner column
kubectl -n expense get alertmanagerconfig,prometheusrule,servicemonitor
kubectl -n monitoring get prometheusrule pod-health
kubectl apply --dry-run=client -f drills/ -R                 # every drill file is a valid Kubernetes object
```

`--dry-run=client` reads every YAML file and checks it is a valid Kubernetes object (YAML, `apiVersion`, `kind`, `name`, fields), prints `created (dry run)` and **sends nothing** to the cluster. `-R` goes into subfolders too; `.md` files are skipped. The drills pass because they are broken only **at runtime** (a missing image tag, a missing secret key, 16 CPUs requested), not as files.

PromQL (Prometheus → Graph), to prove the namespace enforcement didn't break the platform's own metrics:

```promql
count by (namespace) (kube_pod_info)                       # expense, monitoring, kube-system… not only monitoring
container_memory_working_set_bytes{namespace="expense"}    # has series
mysql_up                                                   # 1
```

**Check the routing for real (once, first class).** Claude Code tested the routes against an emulation of the Operator; this checks the real generated config:

```bash
kubectl -n monitoring get secret alertmanager-kps-alertmanager-generated \
  -o jsonpath='{.data.alertmanager\.yaml\.gz}' | base64 -d | gunzip > /tmp/am.yaml
amtool config routes show --config.file=/tmp/am.yaml          # the tree: expense route first, then the root routes
amtool config routes test --config.file=/tmp/am.yaml alertname=PodCrashLooping namespace=expense team=expense severity=warning     # expense only
amtool config routes test --config.file=/tmp/am.yaml alertname=BackendDown namespace=expense team=expense severity=critical         # expense critical only
amtool config routes test --config.file=/tmp/am.yaml alertname=PodCrashLooping namespace=sandbox-a severity=warning                # platform
amtool config routes test --config.file=/tmp/am.yaml alertname=NodeNotReady team=platform severity=critical node=x                 # platform-incident
amtool config routes test --config.file=/tmp/am.yaml alertname=KubePersistentVolumeFillingUp team=platform namespace=expense severity=warning   # expense AND platform
```

(If `scripts/check.sh` is in the repo, `scripts/check.sh --live` runs the same tests. If `amtool` isn't on the workstation, run it in the Alertmanager pod: `kubectl -n monitoring exec alertmanager-kps-alertmanager-0 -c alertmanager -- amtool …` with the config at `/etc/alertmanager/config_out/alertmanager.env.yaml`.) Any result different from the comment: stop and bring the output.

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

### B2. The CRDs: object types you can create

A **CRD** is a new kind of form Kubernetes accepts; an **object** is a filled form; the **Operator** reads the forms and does the work.

| CRD | Who writes it (our model) | What the Operator does with it |
| --- | --- | --- |
| `Prometheus` | Platform (through the kps values) | Creates the Prometheus **StatefulSet**: retention, storage, external labels, remote write, which objects to pick up |
| `Alertmanager` | Platform | Creates the Alertmanager **StatefulSet**; merges the teams' AlertmanagerConfigs |
| `ServiceMonitor` | App team | Adds a scrape job: "scrape the pods behind this Service, on this port" |
| `PodMonitor` | App team | Scrape pods directly, with no Service |
| `ScrapeConfig` | App team / platform | Any scrape job: static targets outside the cluster, blackbox probes, file/HTTP discovery |
| `Probe` | App team | Older, simpler way to define blackbox probes |
| `PrometheusRule` | Both | Loaded as recording rules and alerts |
| `AlertmanagerConfig` | App team | Merged into Alertmanager, **limited to its own namespace** |
| `ThanosRuler`, `PrometheusAgent` | (not used) | Rules evaluated by Thanos; Prometheus in agent mode (scrape + remote-write only) |

The Operator has **two jobs**:

1. **Run the servers:** from a `Prometheus` / `Alertmanager` object it creates and keeps the StatefulSets (scale it to 0 by hand and it comes back: the object says 1).
2. **Write their config:** it watches every ServiceMonitor, ScrapeConfig, PrometheusRule and AlertmanagerConfig (label `release: kps`) and **regenerates** `prometheus.yml`, the rule files and the Alertmanager config each time one changes. That's why nobody edits `prometheus.yml` by hand on Kubernetes: you add an object, the Operator rewrites the file, Prometheus reloads.

Grafana is **not** run by the Operator: it is a plain Deployment from the subchart, and its sidecar loads every ConfigMap labelled `grafana_dashboard: "1"` as a dashboard.

### B3. What it brings from day one

- **≈ 150 default alerts**, in groups:

| Group | Examples |
| --- | --- |
| `kubernetes-apps` (**switched off** in our values: our `pod-health` rules replace it with faster ones) | pod CrashLooping, deployment mismatch |
| `kubernetes-resources` | CPU / memory overcommit, quota almost full |
| `kubernetes-storage` | PV filling up, PV errors |
| `kubernetes-system` | kubelet down, API errors, version mismatch |
| `node-exporter` | disk filling, clock skew, network errors |
| `prometheus`, `alertmanager`, `prometheus-operator` | the stack watching itself |
| `general` | `Watchdog`, `TargetDown` |

- **Recording rules** that pre-compute common queries (CPU/memory per namespace, pod, workload), used by the dashboards.
- **≈ 25 Grafana dashboards** (folder "General"): Kubernetes compute resources (cluster / namespace / pod / workload), nodes, persistent volumes, networking, API server, CoreDNS, kubelet, Prometheus and Alertmanager themselves.
- **A Grafana datasource** already pointing at Prometheus (ours has the fixed uid `prometheus`).

### B4. What the platform tunes in the values (`k8s/platform/kps-values.yaml.tftpl`)

| Area | Examples (ours) |
| --- | --- |
| Prometheus | `scrapeInterval` 15s, `retention` 15d / 8GB, PVC 10Gi gp3, `externalLabels` cluster/env, `remoteWrite` (later: Mimir), resources |
| Which objects it picks up | the `release: kps` label rule, namespace selectors `{}` (all namespaces), `enforcedNamespaceLabel: namespace` + `excludedFromEnforcement` for `monitoring` |
| Alertmanager | root route, receivers, inhibit rules, mounted Secrets (Slack, SMTP), which AlertmanagerConfigs to merge, `OnNamespace` matcher strategy |
| Default rules / dashboards | groups on/off (`kubernetesApps: false`), extra labels (`team: platform`) |
| Components | on/off (`kubeProxy`, `kubeEtcd`… off on EKS) |
| kube-state-metrics | which object labels to expose (`namespaces=[team]` → `kube_namespace_labels{label_team}`) |
| Grafana | admin Secret, `root_url`, dashboard sidecar (label, folders) |

Change = edit the file → `terraform apply` (Terraform runs the `helm upgrade`).

### B5. What kps does not do

| Need | Tool (not in kps) |
| --- | --- |
| Logs | Loki + Alloy / Promtail |
| Traces | Tempo / Jaeger + OTel Collector |
| Long-term storage, many clusters in one view | Mimir / Thanos (kps only **sends** to them with `remoteWrite`) |
| Probing URLs | blackbox exporter (separate chart, installed next to kps by the platform) |
| App metrics | the app itself (`prom-client`) and its sidecar exporters (mysqld, nginx), owned by the app team |
| Synthetic load | k6 |

### B6. See it on the cluster

```bash
kubectl get crd | grep monitoring.coreos.com                 # the CRDs
kubectl -n monitoring get deploy,sts,ds                       # Operator, Grafana, kube-state-metrics (deploy); Prometheus, Alertmanager (sts); node-exporter (ds)
kubectl -n monitoring get prometheus,alertmanager             # the two server objects (the "filled forms")
kubectl -n monitoring get prometheusrules                     # kps default rules + our pod-health
kubectl -n monitoring get servicemonitors                     # what kps scrapes on its own
kubectl -n monitoring get cm -l grafana_dashboard=1 | wc -l   # how many dashboards
kubectl -n monitoring get secret prometheus-kps-prometheus \
  -o jsonpath='{.data.prometheus\.yaml\.gz}' | base64 -d | gunzip | grep job_name   # the prometheus.yml the Operator wrote
```

Prometheus → **Status → Targets** lists every built-in scrape; **Alerts** every default rule. Grafana → folder **General** has the built-in dashboards.

---

## Part C — Who owns which alert

### C1. Who does what (the standard)

| Platform team | App team (in its own namespace) |
| --- | --- |
| **Layer 1:** EKS, node group, ALB, certificates (ACM), DNS | Deployments / StatefulSets **with their exporter sidecars** |
| Namespaces with the `team` label (+ quotas, RBAC) on request: the app team asks, the platform creates | `ServiceMonitor` per Service (label `release: kps`, port name `metrics`) |
| kps install and values (B4): retention, storage, intervals, remote write | `ScrapeConfig` for its probes (blackbox modules are the platform's; *which URL* is the team's) and targets outside the cluster |
| Shared exporters: blackbox, kube-state-metrics, node-exporter | `PrometheusRule`: app alerts, every alert with `team: <name>` |
| kps default rules + the generic `pod-health` rules (CrashLoop, OOM…) for **all** namespaces | `AlertmanagerConfig` + Secret: its own Slack channel and e-mail |
| Root Alertmanager routing, inhibit rules, `#platform-alerts` | Its dashboards (ConfigMaps labelled `grafana_dashboard: "1"`) |
| Grafana + platform dashboards (Pod health, Node USE) | |

The platform provides the **machine** (the stack, the generic rules, the root routing). The app team provides **its inputs** (what to scrape, what "broken" means for its app, where to send its alerts). The Operator joins them. (Other model, also common: app teams create their own namespaces, and a policy such as Kyverno rejects any namespace without `team`. In the lab, `NamespaceWithoutOwner` plays that role.)

### C2. The rules

1. **The alert goes to the team that can fix it.** Writing a rule and receiving its alert are separate jobs.
2. **Cause alerts go to the owner of the cause; symptom alerts always go to the app team.** If a node dies and the expense backend goes down, the platform is paged for the node, and the expense team is still told its users are affected. It is never paged for the node itself.
3. **One root cause, one page.** Pod-level noise caused by a platform problem (a dead node) is inhibited; app Down/SLO alerts never are.
4. **The platform doesn't know any team's channel.** Each team declares its own receiver in its own namespace (`AlertmanagerConfig`). The platform owns only the root: default route, inhibit rules, its own channel.
5. **Every namespace has an owner** (label `team`). A namespace without one belongs to the platform until someone claims it, and raises `NamespaceWithoutOwner`.

Analogy for class: an apartment building. The association (platform) owns the building, the lifts, the water and the watchman. Each flat owner (app team) owns what happens inside the flat. The watchman sees smoke from flat 302 and calls the owner of 302. If the whole building loses water, he calls the association **and** puts a notice on the board, so every flat knows. `#platform-alerts` is that notice board.

### C3. The two channels

| Channel | Owner | Gets | Our team's job there |
| --- | --- | --- | --- |
| `#expense-alerts` (+ expense e-mail for critical) | Expense team (us) | Everything with `namespace="expense"`: our app alerts **and** the platform's pod-health alerts about our pods | **Act**: these are ours to fix |
| `#platform-alerts` (+ platform e-mail for critical) | Platform team | Platform alerts, alerts from unowned namespaces; cluster-wide events titled **`[INCIDENT]`** | **Read**: know when the cluster is the cause; don't fix |

Titles show the routing: `[FIRING] [expense] PodCrashLooping`, `[FIRING] [platform] NamespaceWithoutOwner`, `[INCIDENT] [FIRING] NodeNotReady`.

### C4. Ownership matrix

**Rule owner** = who writes and maintains the rule. **Receiver** = who is notified.

**1) Platform writes, platform receives: cluster causes → `#platform-alerts`**

| Alert | Rule from | Sev | Meaning |
| --- | --- | --- | --- |
| `NodeNotReady` | `pod-health` (ours, 1 min) | critical, **[INCIDENT]** | A worker node is gone or unhealthy |
| `ClusterWideImpact` | `pod-health` | critical, **[INCIDENT]** | Pod failures in ≥ 3 namespaces at once: likely a shared cause (node, registry, DNS, quota) |
| `KubeAPIDown`, `KubeAPIErrorBudgetBurn`, `KubeletDown` | kps built-in | critical, **[INCIDENT]** | Control plane: everyone is affected. (`CoreDNSDown` is in the incident route too, but kps 94.5.0 has no such alert: see `monitoring/versions.md`) |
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

### C5. How an alert finds its channel

Alertmanager reads the route tree top to bottom. The Operator puts the expense team's route **first**, with `continue: true` ("deliver, then keep looking"). Then the platform's root routes. The last root route is a **catch-all → platform**: without it, an alert that already matched the team's route would never reach the platform's default receiver (Alertmanager only uses the default when **no** route matched).

```text
1. expense AlertmanagerConfig   matcher namespace="expense"     → #expense-alerts   (continue)
2. Watchdog / InfoInhibitor                                      → nowhere
3. team=~".+", team!="platform"                                  → nowhere (STOP: the team has it)
4. incident list (NodeNotReady, ClusterWideImpact, KubeAPIDown…) → [INCIDENT] #platform-alerts + e-mail
5. severity=critical                                             → #platform-alerts + e-mail
6. catch-all                                                     → #platform-alerts
```

Examples:

```text
PodCrashLooping in expense      labels namespace=expense, team=expense (from the namespace label), node=…
  1 ✔ #expense-alerts → 3 ✔ stop.                                     Platform: nothing.

PodCrashLooping in sandbox-a    labels namespace=sandbox-a, no team
  1 ✘ → 3 ✘ (no team) → 6 ✔ #platform-alerts.                         (+ NamespaceWithoutOwner)

BackendDown = absent(up{job="backend"} == 1)   ← absent() keeps no labels!
  the Operator stamps namespace=expense on every alert from a PrometheusRule in expense; the rule adds team=expense
  1 ✔ #expense-alerts + e-mail (critical) → 3 ✔ stop.

KubePersistentVolumeFillingUp for our volume    labels namespace=expense, team=platform (kps built-in)
  1 ✔ #expense-alerts → 3 ✘ (team is platform) → 6 ✔ #platform-alerts.   Both channels: our volume, platform's storage.

NodeNotReady                    labels team=platform, node=…
  1 ✘ → 4 ✔ [INCIDENT] #platform-alerts + e-mail. Inhibits Pod*/Container* alerts on that node, in every namespace.
```

### C6. Who owns which files

| Platform (`terraform/`, `k8s/platform/`) | Expense team (`k8s/expense/`) |
| --- | --- |
| Cluster, node group, ALB, DNS | App YAML (MySQL, backend, frontend) with sidecars |
| kps + blackbox values, root Alertmanager config, `#platform-alerts` | ServiceMonitors, ScrapeConfigs (our URL) |
| `pod-health` rules (`ownership`, `pod_health`, `platform` groups) | `expense-rules` |
| Namespaces and their `team` labels | `AlertmanagerConfig` + Secret `alerting-secrets` (our channel, our e-mail) |
| Pod health, Node USE dashboards | Expense App dashboards |

In a real company these are separate repos with separate access: an app team can create ServiceMonitor / PrometheusRule / AlertmanagerConfig **only in its own namespace** (RBAC). In the lab they are folders of one repo, applied by one `terraform apply`.

### C7. When team #21 joins

1. The team asks; the platform creates their namespace with label `team: <name>`.
2. In their namespace: a Secret with their Slack webhook (and SMTP password) + an `AlertmanagerConfig` with their channel and e-mail (copy ours), label `release: kps`.
3. Their workloads with exporter sidecars, ServiceMonitors and PrometheusRules (label `release: kps`, every alert with `team: <name>`).
4. CrashLoop, OOM, ImagePull… already work for them: the platform wrote those once.

Skip step 2 and their alerts are dropped (route 3 sends `team=<name>` nowhere, expecting their config). Step 2 comes before step 3.

---

## Part D — Drills

Keep open: **Grafana Pod health** (namespace = expense, then All), **Prometheus → Alerts** (Inactive → Pending → Firing), **#expense-alerts** and **#platform-alerts** side by side. In a second SSH session: `kubectl -n expense get pods -w`.

For each drill: apply → find it on the dashboard → watch Pending → Firing → check it lands in the **right channel and not the other** → find the cause with kubectl → undo → watch it resolve.

Drills 02–05, 11 and 12 are **bare Pods** (no Deployment), so they raise only their own alert, not also `DeploymentReplicasMismatch`. Drills 01, 06, 10 and 13 are Deployments, and `drills/README.md` lists the extra alert each one causes. Pod names: `kubectl -n expense get pods -l drill=true`.

### D1. App-team drills (expect `#expense-alerts`, nothing in `#platform-alerts`)

| # | Break | Undo | Alert | ≈ fires | Find the cause |
| --- | --- | --- | --- | --- | --- |
| 1 | `kubectl apply -f drills/01-crashloop.yaml` | `kubectl delete -f drills/01-crashloop.yaml` | PodCrashLooping (+ DeploymentReplicasMismatch) | 2–3 min | `kubectl -n expense logs deploy/drill-01-crashloop --previous` |
| 2 | `kubectl apply -f drills/02-image-pull.yaml` | `delete -f` | PodImagePullFailing | 2–3 min | `kubectl -n expense describe pod drill-02-image-pull` → Events: `manifest unknown` |
| 3 | `kubectl apply -f drills/03-oomkilled.yaml` | `delete -f` | PodOOMKilled → PodCrashLooping | 1 / 3 min | `describe pod drill-03-oomkilled` → Last State `OOMKilled`, exit 137 |
| 4 | `kubectl apply -f drills/04-missing-secret-key.yaml` | `delete -f` | PodContainerConfigError | 2–3 min | `describe pod` → `couldn't find key DOES_NOT_EXIST` |
| 5 | `kubectl apply -f drills/05-unschedulable.yaml` | `delete -f` | PodUnschedulable | 2–3 min | `describe pod` → `Insufficient cpu` |
| 6 | `kubectl apply -f drills/06-readiness-fail.yaml` | `delete -f` | PodNotReady, DeploymentReplicasMismatch | 3–4 min | `describe pod` → `Readiness probe failed: 404` |
| 7 | `kubectl -n expense scale deploy/backend --replicas=0` | `… --replicas=2` or `terraform apply` | DeploymentScaledToZero, **BackendDown** (critical → e-mail) | 1–3 min | `kubectl -n expense get deploy` → 0/0 |
| 8 | `kubectl -n expense scale statefulset/mysql --replicas=0` | `… --replicas=1` or `terraform apply` | StatefulSetScaledToZero, **MySQLDown**, then backend PodNotReady + DeploymentReplicasMismatch | 1–4 min | one cause, several alerts |
| 9 | `kubectl apply -f drills/09-job-failed.yaml` | `delete -f` | JobFailed | ~1 min | `kubectl -n expense logs job/drill-09-job-failed` |
| 10 | `kubectl apply -f drills/10-pvc-pending.yaml` | `delete -f` | PodUnschedulable, PVCPending (+ DeploymentReplicasMismatch) | 2–5 min | `describe pvc` → `storageclass "gp3-typo" not found` |
| 11 | `kubectl apply -f drills/11-cpu-throttled.yaml` | `delete -f` | ContainerCPUThrottled | 6–7 min | dashboard: CPU throttled % |
| 12 | `kubectl apply -f drills/12-memory-near-limit.yaml` | `delete -f` | ContainerMemoryNearLimit | 6–7 min | dashboard: memory / limit % |

Timings are estimates until the first live run: correct them in `drills/README.md` and here.

### D2. Ownership drills

| # | Break | Expect in | Must NOT appear in | ≈ fires |
| --- | --- | --- | --- | --- |
| 13 | `kubectl apply -f drills/13-unowned-namespace.yaml` (namespace `sandbox-a`, no `team` label, + a crashlooping Deployment) | `#platform-alerts`: `[platform] NamespaceWithoutOwner`, `[platform] PodCrashLooping` | `#expense-alerts` | 2–3 min |
| 14 | `drills/14-cluster-wide.md`: drills 01 + 13 + `kubectl apply -f drills/14-sandbox-b.yaml` (3 namespaces crashing) | `#expense-alerts`: our PodCrashLooping; `#platform-alerts`: the sandbox ones, then **`[INCIDENT] ClusterWideImpact`** + platform e-mail | — | +1–2 min |
| 15 | `drills/15-node-down.md`: terminate the worker node **not** running `mysql-0` | `#platform-alerts`: **`[INCIDENT] NodeNotReady`** + platform e-mail. `#expense-alerts`: only BackendDown / SLO **if** the app is really hurt | pod-level alerts for pods on that node (inhibited) | 1–2 min; node replaced in 3–5 min |

Drill 15, find the right node first: `kubectl -n expense get pod mysql-0 -o wide` (its node) → pick the **other** node → `kubectl get node <name> -o jsonpath='{.spec.providerID}'` (instance id at the end) → `aws ec2 terminate-instances --instance-ids <id>`. If the node holding mysql-0 died, MySQL could stay down: its EBS disk lives in one AZ and the replacement node may start in the other.

Cleanup: `kubectl -n expense delete deploy,job,pod,pvc -l drill=true; kubectl delete namespace sandbox-a sandbox-b --ignore-not-found`.

### D3. Questions for the class

- **Drill 1 vs 13:** same rule, same failure, different channel. Who wrote the rule? Who was paged? Why?
- **Drill 1 vs 2:** why did drill 1 also raise `DeploymentReplicasMismatch` and drill 2 didn't? (A bare Pod has no desired replica count.)
- **Drill 7:** kps's own `KubeDeploymentReplicasMismatch` stays silent: desired 0 = available 0, "nothing is wrong". Only `DeploymentScaledToZero`, `up` (BackendDown) and the blackbox probe notice. Then run `terraform plan`: Terraform shows the drift (replicas 0 → 2). The repo is the truth; `terraform apply` puts it back.
- **Drill 7 again:** `BackendDown` is `absent(...)`, which drops all labels. How did it still reach `#expense-alerts`? (The Operator stamped `namespace=expense`.)
- **Drill 8:** one root cause, many alerts in our channel. Which one do you fix first? (This is the problem the AIOps RCA agent solves later.)
- **Drill 3:** OOMKilled is not in the logs (`logs --previous` is often empty). Only `describe` (Last State) and kube-state-metrics show it.
- **Drills 2, 4, 5:** the container never started, so `kubectl logs` shows nothing. Read the Events.
- **Drill 13:** who fixes a pod in a namespace nobody owns? What should the platform do next: find the owner, add the label, or delete the namespace?
- **Drill 14:** three namespaces failing in the same minute: coincidence or a shared cause? `ClusterWideImpact` is the platform asking that automatically, and `#platform-alerts` tells every team "it's not you".
- **Drill 15:** why weren't we paged for our pods on the dead node? Why would we still be paged if `BackendDown` fired? (Rule 2: symptoms always reach the app team.)
- Our alerts fire in 1–3 minutes on purpose (lab). The kps built-ins we replaced wait 15 minutes (`KubeContainerWaiting`: 1 hour). In production, longer `for:` avoids paging on a pod that restarts once.

---

## Part E — Day to day

| You want to… | Edit | Then |
| --- | --- | --- |
| Change replicas, image, env, resources | `k8s/expense/app/<tier>.yaml` | `terraform apply` |
| Add or change an app alert | `k8s/expense/monitoring/rules/expense-rules.yaml` (keep `team: expense`) | promtool check, `terraform apply` |
| Change a pod-health rule (platform) | `k8s/platform/rules/pod-health.yaml` | promtool test, `terraform apply` |
| Change our Slack channel / e-mail | tfvars (`slack_webhook_expense`, `alert_email_expense`) | `terraform apply` |
| Change kps settings, platform routing / inhibit rules | `k8s/platform/kps-values.yaml.tftpl` | `terraform apply`, then re-run the A4 route tests |
| Add a dashboard | export JSON → `k8s/<owner>/dashboards/<name>.json` | `terraform apply` |
| See what someone changed by hand | — | `terraform plan` (drift) |

Check before apply (workstation, after `git pull`): `scripts/check.sh` (promtool + amtool + route tests) if it's in the repo; otherwise the promtool / amtool commands in the repo README.

Load test (optional). k6 talks to the frontend Service inside the cluster over plain HTTP; the backend's session cookie is always `Secure`, so the script puts the cookie into k6's jar itself (otherwise every call after signup gets 401):

```bash
kubectl -n expense delete job k6-steady --ignore-not-found
kubectl apply -f k8s/expense/loadtest/k6-steady.yaml
kubectl -n expense logs -f job/k6-steady
```

## Part F — End of class (laptop)

```bash
terraform destroy
aws ec2 describe-volumes --filters Name=status,Values=available --query 'Volumes[].VolumeId'   # must be empty
```

Next class: `terraform apply`. Nothing else.

## Errors you may meet

| Error | Cause | Fix |
| --- | --- | --- |
| `git push`: "Push cannot contain secrets" (Slack webhook) | `terraform.tfvars` committed, or a real-looking URL in `terraform.tfvars.example` | A0: untrack tfvars, placeholders in the example, `git commit --amend`, push again. Never "allow secret" |
| `apply`: target group / DNS record already exists | v1.2 stack still running | Destroy v1.2 (A1) |
| Apply hangs on `helm_release.kps` | Pod Pending (resources) or PVC | `kubectl -n monitoring get pods,pvc`; `describe` |
| `no matches for kind "ServiceMonitor"` / `"AlertmanagerConfig"` | Terraform order wrong (CRDs not there yet) | Report to Claude Code: monitoring objects must depend on kps |
| `terraform plan` after apply shows changes | Something drifts on its own | Bring the plan output; don't ignore it |
| Alert fires, nothing in `#expense-alerts` | AlertmanagerConfig not picked up, or missing `team` / `namespace` label | A4 route tests; Alertmanager → Status: is there a `namespace="expense"` route? Check the alert's labels in Prometheus → Alerts |
| An expense alert shows up in `#platform-alerts` too | It has no `team: expense` label, so route 3 doesn't stop it | Add `team: expense` to the rule; check enforcement (C5) |
| ServiceMonitor applied, no target | `release: kps` label missing, port name not `metrics`, selector doesn't match the Service | Chain: Prometheus object → ServiceMonitor → Service → EndpointSlice |
| Pod-health alerts have no `namespace` / everything is `namespace="monitoring"` | Namespace enforcement hit kps's own monitors | `excludedFromEnforcement` not applied: report to Claude Code |
| `MySQLDown` right after apply | Exporter user not created at init | `kubectl -n expense logs mysql-0 -c mysql \| grep -i exporter`; the init script runs only on an empty volume |
| Backend `CrashLoopBackOff`: `JWT_SECRET must be at least 32 characters` | Lab secret too short | Fix `k8s/expense/app/secrets.yaml`, `terraform apply`, `kubectl -n expense rollout restart deploy/backend` |
| k6: 401 after signup | Cookie not carried over plain HTTP | Use the repo's `expense-load.js` (cookie jar fix), regenerate the Jobs |
| Destroy hangs on a namespace | Finalizer (TGB or Operator) | `kubectl get <kind> -n <ns> -o yaml \| grep -A3 finalizers`; report to Claude Code |