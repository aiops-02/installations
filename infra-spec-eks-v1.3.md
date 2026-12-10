# infra-spec-eks-v1.3 — One `terraform apply`: cluster, app, monitoring, ownership-based alerting, drills (for Claude Code)

2026-12-09 · Sivakumar Reddy

**Complete spec. Supersedes the earlier v1.3 spec and change notes 01 and 02.** Companion for the user: `eks-v1.3-install-and-ownership.md` (keep them in sync).

**v1.3 = v1.2 where Terraform also deploys everything inside the cluster**, plus pod-health alerts, alert ownership (platform team vs app team), two Slack channels, a Pod health dashboard and drills. One `terraform apply` from zero gives: EKS + ALB + workstation → the expense app with exporter sidecars → kube-prometheus-stack + blackbox → ServiceMonitors, ScrapeConfigs, rules, AlertmanagerConfig, target group bindings → dashboards.

Source repo: `aiops-v2/expense-infra-eks-v1.2` (local `C:\learning\aiops-02\expense-infra-eks-v1.2`). New repo: `aiops-v2/expense-infra-eks-v1.3`. Read v1.2 first; where this spec says "unchanged" or "from v1.2", keep v1.2's working content.

## 0. Decisions (fixed)

| Topic | Decision |
| --- | --- |
| Who deploys in-cluster objects | **Terraform**, in the same `terraform apply` that builds the cluster. No `deploy.sh`, no `helm`/`kubectl` install commands |
| Helm charts | `helm_release`: kube-prometheus-stack 94.5.0, prometheus-blackbox-exporter 12.1.0 (+ LB controller, metrics-server as in v1.2) |
| Our YAML | Plain YAML files applied with the **`alekc/kubectl`** provider (`kubectl_manifest`): no cluster access and no CRDs needed at **plan** time. Do **not** use `kubernetes_manifest` |
| Dashboards | `kubernetes_config_map_v1` per JSON file (`file()`), label `grafana_dashboard: "1"`, annotation `grafana_folder` |
| Secrets | Real secrets only: **2 Slack webhooks + the Gmail app password**, `sensitive` variables in `terraform.tfvars` (git-ignored). MySQL, JWT, exporter and Grafana passwords are fixed lab values **committed in Git** |
| Student input | **Only `terraform/terraform.tfvars`.** Files needing the domain or e-mails are `.tftpl` + `templatefile()`. No `CHANGE-ME` / `CHANGE_ME` anywhere (replaces the v1.2 "edit marked lines" rule on purpose) |
| Teams | **Platform team** owns the cluster and monitoring stack (namespaces `monitoring`, `kube-system`). **Expense team** owns namespace `expense`. A namespace's owner = its label `team` |
| Channels | **2 Slack channels.** `#expense-alerts`: everything about namespace `expense`. `#platform-alerts`: cluster/platform alerts and unowned namespaces; cluster-wide events titled `[INCIDENT]`. Critical also by e-mail (one address per team) |
| Routing | Each team declares its own receiver in its own namespace (`AlertmanagerConfig`); the platform owns only the root route. The platform never lists team channels |
| Generic rules | Pod-health rules written once by the platform for every namespace; alerts carry `namespace`, `team` (from the namespace label) and `node`, and reach the owning team |
| State | Fresh local state. **The v1.2 stack must be destroyed before the first v1.3 apply** (same names, ALB, target groups, DNS records) |
| Drills | Plain YAML / Markdown in `drills/`, applied **by hand with kubectl** from the workstation. Never managed by Terraform |

## 1. Repo layout

```text
terraform/
  (v1.2 files unchanged: vpc, eks, alb, acm, dns, iam, storage, controllers, workstation, locals, outputs…)
  versions.tf               + alekc/kubectl ~> 2.1
  providers.tf              + provider "kubectl"
  variables.tf              + §3 variables, kps_chart_version = "94.5.0", blackbox_chart_version = "12.1.0"
  k8s-platform.tf           NEW: namespaces + labels, platform secrets, grafana-admin, kps, blackbox,
                              pod-health rules, tool TGBs, platform dashboards
  k8s-expense.tf            NEW: expense secrets, MySQL, backend, frontend, PDBs, frontend TGB,
                              ServiceMonitors, ScrapeConfigs, expense rules, AlertmanagerConfig, dashboards
  terraform.tfvars.example  + §3 variables
k8s/
  platform/
    namespaces.yaml                    monitoring (team: platform), expense (team: expense)
    grafana-admin.yaml                 lab login admin / ExpenseLab@123
    kps-values.yaml.tftpl              from v1.2 kps-values.yaml + §5
    blackbox-values.yaml               unchanged
    targetgroupbindings.yaml           grafana, prometheus, alertmanager (unchanged)
    rules/pod-health.yaml              §6
    dashboards/pod-health.json         §8, folder "Platform"
    dashboards/node-use.json           from v1.2, folder "Platform"
  expense/
    app/secrets.yaml                   §4, lab values committed
    app/mysql.yaml                     + exporter user at init (§4); no exporter Job
    app/backend.yaml, frontend.yaml, pdb.yaml, targetgroupbinding.yaml   unchanged
    monitoring/servicemonitors.yaml    unchanged
    monitoring/scrapeconfigs.yaml.tftpl   from v1.2, domain → ${domain}, namespace expense
    monitoring/rules/expense-rules.yaml   §7
    monitoring/alertmanagerconfig.yaml.tftpl   §7
    dashboards/expense-panels.json, slo-eks.json, blackbox-probes.json   folder "Expense App"
    loadtest/k6-<profile>.yaml         §9
drills/
  README.md                            §10 tables
  01-crashloop.yaml … 12-memory-near-limit.yaml, 07-*.md, 08-*.md
  13-unowned-namespace.yaml, 14-cluster-wide.md, 15-node-down.md
monitoring/
  tests/expense-rules-test.yml, tests/pod-health-test.yml
  loadtest/expense-load.js, gen-k6-manifests.py
  versions.md
README.md
```

Removed from v1.2: `deploy/` (deploy.sh, versions.yaml, secrets*, kustomization, exporter-user Job). `.gitignore`: `*.tfstate*`, `.terraform/`, `terraform.tfvars`, `monitoring/tests/rendered/`.

## 2. Terraform: providers, order, destroy

```hcl
provider "kubectl" {
  host                   = module.eks.cluster_endpoint
  cluster_ca_certificate = base64decode(module.eks.cluster_certificate_authority_data)
  load_config_file       = false
  exec {
    api_version = "client.authentication.k8s.io/v1beta1"
    command     = "aws"
    args        = ["eks", "get-token", "--cluster-name", module.eks.cluster_name, "--region", var.aws_region]
  }
}
```

Multi-document files: `data "kubectl_file_documents"` + `for_each` over its `manifests` map (stable keys), one data source + one `kubectl_manifest` resource **per file** so `depends_on` can order them. `.tftpl` files: `templatefile()` then the same. `server_side_apply = true`; `wait = true` / rollout wait where available. Comment-only documents must not create empty manifests.

| Step | Resources | Depends on |
| --- | --- | --- |
| 1 | Namespaces (`namespaces.yaml`), `kubernetes_labels` `kube-system` → `team: platform` (`force = true`) | `module.eks`, `helm_release.lb_controller`, `kubernetes_storage_class_v1.gp3` |
| 2 | `kubernetes_secret_v1` `alertmanager-secrets` (monitoring), `alerting-secrets` (expense); `grafana-admin.yaml`; `expense/app/secrets.yaml` | 1 |
| 3 | `helm_release.kps` (`templatefile(kps-values.yaml.tftpl, …)`, `wait = true`, `timeout = 900`) | 2 |
| 4 | `helm_release.blackbox` | 3 |
| 5 | `mysql.yaml` → `backend.yaml` → `frontend.yaml` → `pdb.yaml` → `expense/app/targetgroupbinding.yaml` | 2, LB controller |
| 6 | `pod-health.yaml`, `servicemonitors.yaml`, `expense-rules.yaml`, `alertmanagerconfig`, `scrapeconfigs`, `platform/targetgroupbindings.yaml` | 3 (CRDs + webhooks); 4 for scrapeconfigs |
| 7 | Dashboard ConfigMaps (`for_each = fileset(...)`) | 3 |

**Destroy must work with plain `terraform destroy`**, in reverse: our manifests (TGBs deregister while the LB controller still runs) → Helm releases → namespaces (PVCs deleted while the EBS CSI driver still runs) → LB controller → cluster. MySQL StatefulSet: `persistentVolumeClaimRetentionPolicy: { whenDeleted: Delete, whenScaled: Retain }`. If a finalizer (TGB, Operator) blocks a namespace during destroy, fix the ordering and document it in the README.

Outputs: v1.2's + `grafana_login = "admin / ExpenseLab@123"` + `drills = "ssh … then: git clone <repo> && cd expense-infra-eks-v1.3 && kubectl apply -f drills/01-crashloop.yaml"`.

## 3. Variables (`terraform.tfvars`)

| Variable | Sensitive | Use |
| --- | --- | --- |
| v1.2 variables (`domain_name`, `admin_principal_arn`, `admin_cidrs`, workstation AMI…) | | unchanged |
| `slack_webhook_expense` | yes | `#expense-alerts` → Secret `alerting-secrets` in `expense` |
| `slack_webhook_platform` | yes | `#platform-alerts` → Secret `alertmanager-secrets` in `monitoring` |
| `smtp_password` | yes | Gmail app password → both Secrets |
| `alert_email_from` | no | the Gmail account of the app password (also SMTP login) |
| `alert_email_expense` | no | critical expense alerts |
| `alert_email_platform` | no | critical platform alerts |

The two webhooks may be the same URL if only one channel exists; the `[expense]` / `[platform]` title prefix still shows the routing.

## 4. App changes

- `k8s/expense/app/secrets.yaml`: Secrets `mysql-credentials` (MYSQL_ROOT_PASSWORD, DB_USER `expense`, DB_PASSWORD, **`JWT_SECRET` ≥ 32 characters**, e.g. `expense-lab-jwt-secret-0123456789abcdef`, EXPORTER_PASSWORD) and `mysql-exporter-cnf` (`.my.cnf`, same exporter password, `host=127.0.0.1`). Header: "Lab values, committed on purpose. Real secrets (Slack, Gmail) are in terraform.tfvars." No `'` in passwords.
- **Exporter user at MySQL init, not a Job** (a Job with `ttlSecondsAfterFinished` is drift on every apply): ConfigMap with `zz-exporter-user.sql` (`CREATE USER IF NOT EXISTS 'exporter'@'%' IDENTIFIED BY '<lab value>' WITH MAX_USER_CONNECTIONS 3; GRANT PROCESS, REPLICATION CLIENT, SELECT ON *.* TO 'exporter'@'%';`) mounted with **`subPath`** at `/docker-entrypoint-initdb.d/zz-exporter-user.sql`. First check what the mysql image already has in that folder: a subPath file adds to it; a directory mount would hide baked-in schema scripts. Runs on the first start of an empty volume (every class).
- Everything else in the app YAML unchanged.

## 5. kube-prometheus-stack values (`kps-values.yaml.tftpl`)

From v1.2 `kps-values.yaml`, plus:

- Template variables: `${domain}` (3 external URLs: Prometheus, Alertmanager, Grafana `root_url`), `${alert_email_from}`, `${alert_email_platform}`. Any other literal `${` → `$${`, `%{` → `%%{`.
- `defaultRules.rules.kubernetesApps: false` (replaced by our faster pod-health rules; theirs wait 15 min, `KubeContainerWaiting` 1 h). Keep every other default group.
- `defaultRules.additionalRuleLabels: { team: platform }`.
- `kube-state-metrics.metricLabelsAllowlist: ["namespaces=[team]"]` → `kube_namespace_labels{label_team}`.
- Namespace selectors `{}` (all namespaces) for ServiceMonitors, rules, ScrapeConfigs; `release: kps` label rule unchanged.
- **Enforced namespace label:** `prometheus.prometheusSpec.enforcedNamespaceLabel: namespace` + `excludedFromEnforcement` for everything in namespace `monitoring` (ServiceMonitors, PodMonitors, Probes, PrometheusRules). Effect: every alert/series from a team's objects carries the team's namespace (e.g. `BackendDown` = `absent(...)` gets `namespace="expense"`), while kps's own monitors (kube-state-metrics, kubelet/cAdvisor, node-exporter) and our generic `pod-health` rules keep the real `namespace` labels. **Fallback** if the pinned operator lacks `excludedFromEnforcement`: no enforcement; every expense alert carries a static `namespace: expense` label (promtool test checks it); note it in README and `monitoring/versions.md`.
- AlertmanagerConfig pickup: `alertmanager.alertmanagerSpec.alertmanagerConfigSelector` / `alertmanagerConfigNamespaceSelector` so the expense AlertmanagerConfig (label `release: kps`) is used; write out `alertmanagerConfigMatcherStrategy: { type: OnNamespace }` (the Operator adds `namespace="expense"` to the team's routes).
- Alertmanager root config (platform-owned):

```yaml
route:
  receiver: platform
  group_by: [alertname, namespace, cluster]
  group_wait: 30s
  group_interval: 2m          # lab: quick follow-ups during drills
  repeat_interval: 4h
  routes:
    - matchers: ['alertname =~ "Watchdog|InfoInhibitor"']
      receiver: "null"
    # Team-owned alerts are delivered by the team's AlertmanagerConfig: stop here, don't page the platform.
    # Unowned namespaces have no team label and fall through to the platform.
    - matchers: ['team =~ ".+"', 'team != "platform"']
      receiver: "null"
    # Cluster-wide events: information for every team → [INCIDENT] in #platform-alerts + platform e-mail
    - matchers: ['alertname =~ "NodeNotReady|ClusterWideImpact|KubeAPIDown|KubeAPIErrorBudgetBurn|KubeletDown|CoreDNSDown"']
      receiver: platform-incident
    - matchers: ['severity = "critical"']
      receiver: platform-critical
receivers:
  - name: "null"
  - name: platform              # Slack #platform-alerts, title "[STATUS] [platform] <alertname> (<namespace>)"
  - name: platform-critical     # Slack + e-mail alert_email_platform
  - name: platform-incident     # Slack, title "[INCIDENT] [STATUS] <alertname>" + e-mail
inhibit_rules:
  - source_matchers: ['severity = "critical"']
    target_matchers: ['severity = "warning"']
    equal: [alertname, namespace]
  # One root cause, one page: a pod that can't start is also NotReady.
  - source_matchers: ['alertname =~ "PodCrashLooping|PodImagePullFailing|PodContainerConfigError|PodUnschedulable"']
    target_matchers: ['alertname = "PodNotReady"']
    equal: [namespace, pod]
  # A dead node is the cause: silence pod-level noise on that node, in every namespace.
  # Team Down/SLO alerts are NOT inhibited: the team's customers are affected and the team must know.
  - source_matchers: ['alertname = "NodeNotReady"']
    target_matchers: ['alertname =~ "Pod.*|Container.*"']
    equal: [node]
```

Slack: `api_url_file` / `auth_password_file` from Secret `alertmanager-secrets` (keys `slack-webhook-url`, `smtp-password`), mounted as in v1.2. Text: each alert's `summary` + `description`, plus the `namespace` and `node` labels when present.

**Verify on the live cluster (README + acceptance):** where the Operator places the expense AlertmanagerConfig routes in the generated config and whether it forces `continue: true` on them. Read it with `kubectl -n monitoring get secret alertmanager-kps-alertmanager-generated -o jsonpath='{.data.alertmanager\.yaml\.gz}' | base64 -d | gunzip`. The design needs the team routes evaluated **before** the `team =~ ".+"` → `null` route, with `continue: true`. If the real order differs, adjust the root routes until the §11 route tests pass, and document the real order. Known risk to state in the README: an alert with a `team` label whose team has **no** AlertmanagerConfig is dropped.

## 6. Pod-health rules (`k8s/platform/rules/pod-health.yaml`)

PrometheusRule `pod-health`, namespace `monitoring`, label `release: kps`. **Generic: no namespace filter.** Every `$labels.x` used in annotations is in the alert's labels. `description` ends with the `kubectl` command to investigate. Comment at the top: "Lab-fast `for:` values; production would use longer."

Group `ownership` (first):

```yaml
- record: namespace:team:info
  expr: max by (namespace, team) (label_replace(kube_namespace_labels, "team", "$1", "label_team", "(.*)"))
```

(A namespace without the label gets `team=""` = no team label → platform.)

Joins, written **after** the comparison so values and thresholds don't change:

- `TEAM` = `* on (namespace) group_left (team) namespace:team:info`
- `NODE` = `* on (namespace, pod) group_left (node) max by (namespace, pod, node) (kube_pod_info)`

Group `pod_health`:

| Alert | expr | for | sev |
| --- | --- | --- | --- |
| `PodCrashLooping` | `(max by (namespace, pod, container) (max_over_time(kube_pod_container_status_waiting_reason{reason="CrashLoopBackOff"}[5m])) >= 1)` TEAM NODE | 1m | warning |
| `PodImagePullFailing` | same shape, `reason=~"ErrImagePull\|ImagePullBackOff\|InvalidImageName"` | 2m | warning |
| `PodContainerConfigError` | same shape, `reason=~"CreateContainerConfigError\|CreateContainerError"` | 2m | warning |
| `PodOOMKilled` | `((max by (namespace, pod, container) (kube_pod_container_status_last_terminated_reason{reason="OOMKilled"}) == 1) and on (namespace, pod, container) (sum by (namespace, pod, container) (increase(kube_pod_container_status_restarts_total[10m])) > 0))` TEAM NODE | 0m | warning |
| `PodRestartingOften` | `(sum by (namespace, pod, container) (increase(kube_pod_container_status_restarts_total[15m])) > 3)` TEAM NODE | 0m | warning |
| `PodNotReady` | `((sum by (namespace, pod) (kube_pod_status_ready{condition="false"}) == 1) unless on (namespace, pod) (sum by (namespace, pod) (kube_pod_status_phase{phase=~"Succeeded\|Failed"}) == 1))` TEAM NODE | 3m | warning |
| `PodUnschedulable` | `(max by (namespace, pod) (kube_pod_status_unschedulable) == 1)` TEAM | 2m | warning |
| `ContainerMemoryNearLimit` | v1.2's `ExpenseContainerMemoryNearLimit` without the namespace filter, `> 0.9`, TEAM NODE | 5m | warning |
| `ContainerCPUThrottled` | `(sum by (namespace, pod, container) (rate(container_cpu_cfs_throttled_periods_total{container!=""}[5m])) / sum by (namespace, pod, container) (rate(container_cpu_cfs_periods_total{container!=""}[5m])) > 0.5)` TEAM NODE | 5m | warning |
| `DeploymentReplicasMismatch` | `(max by (namespace, deployment) (kube_deployment_spec_replicas) > max by (namespace, deployment) (kube_deployment_status_replicas_available))` TEAM | 3m | warning |
| `DeploymentScaledToZero` | `(max by (namespace, deployment) (kube_deployment_spec_replicas) == 0)` TEAM | 1m | warning |
| `StatefulSetReplicasMismatch` | `(max by (namespace, statefulset) (kube_statefulset_replicas) > max by (namespace, statefulset) (kube_statefulset_status_replicas_ready))` TEAM | 3m | warning |
| `StatefulSetScaledToZero` | `(max by (namespace, statefulset) (kube_statefulset_replicas) == 0)` TEAM | 1m | warning |
| `JobFailed` | `(max by (namespace, job_name) (kube_job_status_failed) > 0)` TEAM | 0m | warning |
| `PVCPending` | `(max by (namespace, persistentvolumeclaim) (kube_persistentvolumeclaim_status_phase{phase="Pending"}) == 1)` TEAM | 5m | warning |

Comment next to `DeploymentScaledToZero`: "kps's `KubeDeploymentReplicasMismatch` is silent when someone scales to 0 on purpose: spec 0 = available 0. Only this alert, `BackendDown` (up) and the blackbox probe notice."

Group `platform` (each `labels: { team: platform }`):

| Alert | expr | for | sev |
| --- | --- | --- | --- |
| `NodeNotReady` | `max by (node) (kube_node_status_condition{condition="Ready", status="true"}) == 0` | 1m | critical |
| `ClusterWideImpact` | `count(count by (namespace) (ALERTS{alertstate="firing", alertname=~"PodCrashLooping\|PodImagePullFailing\|PodContainerConfigError\|PodNotReady\|PodUnschedulable"})) >= 3` | 1m | critical |
| `NamespaceWithoutOwner` | `(max by (namespace) (kube_namespace_status_phase{phase="Active", namespace!~"kube-.*\|default"}) == 1) unless on (namespace) (namespace:team:info{team!=""})` | 1m | warning |

Annotations: `ClusterWideImpact` "Pod failures in {{ $value }} namespaces at once: likely a shared cause (node, registry, DNS, quota)". `NodeNotReady`: `kubectl describe node {{ $labels.node }}` and `kubectl get pods -A -o wide --field-selector spec.nodeName={{ $labels.node }}`.

`monitoring/tests/pod-health-test.yml`: one test per alert with `kube_namespace_labels` and `kube_pod_info` input series, expecting `team` and `node` labels; negative tests: `PodNotReady` on a Succeeded pod, `DeploymentReplicasMismatch` when spec = available; a test that an unlabelled namespace yields an alert **without** `team`.

## 7. Expense team monitoring (`k8s/expense/monitoring/`)

- `rules/expense-rules.yaml`: v1.2's file **minus group `expense_k8s_extra`** (its alerts live on, generalised, in pod-health). Add `team: expense` to the `labels:` of **every** alert. Recording rules unchanged. Update `expense-rules-test.yml` (expect `team: expense`).
- `alertmanagerconfig.yaml.tftpl`:

```yaml
apiVersion: monitoring.coreos.com/v1alpha1
kind: AlertmanagerConfig
metadata:
  name: expense-alerting
  namespace: expense
  labels: { release: kps }          # whatever alertmanagerConfigSelector expects (§5)
spec:
  route:
    receiver: expense-slack
    groupBy: [alertname, namespace]
    groupWait: 30s
    groupInterval: 2m
    repeatInterval: 4h
    routes:
      - matchers: [{ name: severity, value: critical }]
        receiver: expense-critical
  receivers:
    - name: expense-slack
      slackConfigs:
        - apiURL: { name: alerting-secrets, key: slack-webhook-url }
          channel: "#expense-alerts"
          sendResolved: true
          title: '[{{ .Status | toUpper }}] [expense] {{ .CommonLabels.alertname }}'
          text: '{{ range .Alerts }}{{ .Annotations.summary }}{{ "\n" }}{{ .Annotations.description }}{{ "\n" }}{{ end }}'
    - name: expense-critical
      slackConfigs: [ … same as expense-slack … ]
      emailConfigs:
        - to: ${alert_email_expense}
          from: ${alert_email_from}
          smarthost: smtp.gmail.com:587
          authUsername: ${alert_email_from}
          authPassword: { name: alerting-secrets, key: smtp-password }
          sendResolved: true
```

- `servicemonitors.yaml` unchanged; `scrapeconfigs.yaml.tftpl` = v1.2 with `${domain}` (namespace `expense`, so it belongs to the team and gets the enforced label).

## 8. Dashboards

`pod-health.json` (folder "Platform", uid `pod-health`, datasource uid `prometheus`, refresh 30s, range 1h). Variables: `team` = `label_values(namespace:team:info, team)` (All), `namespace` = `label_values(namespace:team:info{team=~"$team"}, namespace)` (default `expense`, multi + All).

| Row | Panel | Type | Query |
| --- | --- | --- | --- |
| Ownership | Namespace owners | table (no team → red "unowned") | `namespace:team:info` |
| Ownership | Firing by team | stat | `count by (team) (ALERTS{alertstate="firing", alertname!="Watchdog"})` |
| Ownership | Nodes not ready | stat (red > 0) | `count(kube_node_status_condition{condition="Ready", status="true"} == 0) or vector(0)` |
| Now | Firing alerts | table | `ALERTS{alertstate="firing", namespace=~"$namespace"}` (cols alertname, severity, team, namespace, pod/deployment, container, node) |
| Now | Pods by phase | stat | `sum by (phase) (kube_pod_status_phase{namespace=~"$namespace"})` |
| Now | Containers waiting, by reason | table | `max by (namespace, pod, container, reason) (kube_pod_container_status_waiting_reason{namespace=~"$namespace"}) == 1` |
| Now | Last termination reason | table | `max by (namespace, pod, container, reason) (kube_pod_container_status_last_terminated_reason{namespace=~"$namespace"}) == 1` |
| Workloads | Deployments desired vs available; StatefulSets desired vs ready; Not-ready pods; Unschedulable pods | tables | from §6 |
| Restarts | Restarts (1h) per container (bar gauge); Restarts over time (time series) | | `increase(kube_pod_container_status_restarts_total{namespace=~"$namespace"}[1h])`, `[5m]` |
| Resources | Memory working set / limit %; CPU throttled % | time series | §6 ratios |
| Jobs & storage | Failed Jobs; PVC phase | tables | §6 |

Hide `__name__`, `job`, `instance`, `endpoint`, `service`, `uid` columns. Each panel's description names the alert it matches.

`node-use.json` → folder "Platform". `expense-panels.json`, `slo-eks.json`, `blackbox-probes.json` → folder "Expense App". All unchanged.

## 9. Load test

k6 Jobs target `http://frontend.expense.svc.cluster.local` (no domain). Update `expense-load.js` / `gen-k6-manifests.py`, regenerate `k8s/expense/loadtest/k6-{smoke,steady,spike,mixed}.yaml`. Not applied by Terraform.

## 10. Drills (`drills/`)

All objects: label `drill: "true"`, names `drill-<nn>-<name>`, small requests (cpu 10m, memory 16Mi) unless the drill needs otherwise. Images: `busybox:1.36`, `polinux/stress`, `nginx:1.27-alpine`. Drills 01–12 in namespace `expense`.

| File | What it does | Expected alert(s) | Channel | ≈ fires |
| --- | --- | --- | --- | --- |
| `01-crashloop.yaml` | Deployment busybox: `echo starting; sleep 5; echo "FATAL: DB_URL not set"; exit 1` | PodCrashLooping | #expense-alerts | 2–3 min |
| `02-image-pull.yaml` | image `joindevops/expense-backend:no-such-tag` | PodImagePullFailing | #expense-alerts | 2–3 min |
| `03-oomkilled.yaml` | `polinux/stress --vm 1 --vm-bytes 150M --vm-hang 0`, limit 64Mi | PodOOMKilled, then PodCrashLooping | #expense-alerts | 1 / 3 min |
| `04-missing-secret-key.yaml` | env from Secret `mysql-credentials` key `DOES_NOT_EXIST` | PodContainerConfigError | #expense-alerts | 2–3 min |
| `05-unschedulable.yaml` | cpu request `16` | PodUnschedulable | #expense-alerts | 2–3 min |
| `06-readiness-fail.yaml` | nginx ×2, readinessProbe `GET /not-here` | PodNotReady, DeploymentReplicasMismatch | #expense-alerts | 3–4 min |
| `07-scale-backend-zero.md` | `kubectl -n expense scale deploy/backend --replicas=0` | DeploymentScaledToZero, BackendDown (critical → e-mail) | #expense-alerts | 1–3 min |
| `08-mysql-down.md` | `kubectl -n expense scale statefulset/mysql --replicas=0` | StatefulSetScaledToZero, MySQLDown (critical), backend PodNotReady, DeploymentReplicasMismatch | #expense-alerts | 1–4 min |
| `09-job-failed.yaml` | Job busybox `exit 1`, `backoffLimit: 1` | JobFailed | #expense-alerts | ~1 min |
| `10-pvc-pending.yaml` | PVC `storageClassName: gp3-typo` + Deployment mounting it | PodUnschedulable, PVCPending | #expense-alerts | 2–5 min |
| `11-cpu-throttled.yaml` | `polinux/stress --cpu 1`, cpu limit 100m | ContainerCPUThrottled | #expense-alerts | 6–7 min |
| `12-memory-near-limit.yaml` | `polinux/stress --vm 1 --vm-bytes 58M --vm-hang 0`, limit 64Mi | ContainerMemoryNearLimit | #expense-alerts | 6–7 min |
| `13-unowned-namespace.yaml` | Namespace `sandbox-a` **without** `team` + the 01 crashloop Deployment in it | NamespaceWithoutOwner, PodCrashLooping (no team) | #platform-alerts | 2–3 min |
| `14-cluster-wide.md` | `01` + `13` + the same crashloop in a second unowned namespace `sandbox-b` (file `14-sandbox-b.yaml`) | each owner its own; then ClusterWideImpact `[INCIDENT]` + platform e-mail | #expense-alerts, #platform-alerts | +1–2 min |
| `15-node-down.md` | Terminate the worker node **not** running `mysql-0` (find it with `kubectl get pod -n expense mysql-0 -o wide`, node `providerID` → instance id, `aws ec2 terminate-instances`) | NodeNotReady `[INCIDENT]` + e-mail; pod alerts on that node inhibited; BackendDown / SLO to #expense-alerts **only if** the app is really hurt | #platform-alerts | 1–2 min; node replaced in 3–5 min |

07, 08, 14, 15 are `.md` files: command, what to watch, how to restore (`kubectl scale … --replicas=2/1`, or `terraform plan` to see the drift and `terraform apply` to put it back; for 15 the node group replaces the node). `drills/README.md`: both tables + per drill the Pod-health panel and the `kubectl` command that shows the cause; cleanup `kubectl -n expense delete deploy,job,pod,pvc -l drill=true; kubectl delete namespace sandbox-a sandbox-b --ignore-not-found`. Check every timing on the live cluster and correct it.

## 11. Acceptance

**Static (Claude Code)**

- [ ] `terraform fmt -check`, `terraform validate` (`-backend=false`).
- [ ] No state, `.terraform/`, `terraform.tfvars` in Git; `grep -rn 'CHANGE' k8s/ terraform/` finds nothing.
- [ ] Every `.tftpl` renders with sample vars to valid YAML; the rendered kps values work with `helm template … --version 94.5.0`, and show `enforcedNamespaceLabel`, `excludedFromEnforcement`, `metricLabelsAllowlist`, the AlertmanagerConfig selectors, `kubernetesApps: false`, `additionalRuleLabels` (each key verified in the pinned chart; noted in `monitoring/versions.md`).
- [ ] `promtool check rules` + `promtool test rules` pass for pod-health and expense rules.
- [ ] `amtool check-config` on the rendered root config.
- [ ] Every dashboard JSON valid, datasource uid `prometheus`; every drill YAML passes `kubectl apply --dry-run=client`.

**Live (user)**

- [ ] From zero (v1.2 destroyed): one `terraform apply`, no manual step. Then `terraform plan` → **No changes**.
- [ ] App 200; Grafana / Prometheus / Alertmanager open; 4 target groups healthy; targets backend 2, frontend 2, mysql 1, blackbox up; `mysql_up 1`.
- [ ] Enforcement didn't break platform metrics: `count by (namespace) (kube_pod_info)` lists every namespace; `container_memory_working_set_bytes{namespace="expense"}` exists.
- [ ] Rules: `ownership`, `pod_health`, `platform`, expense groups; no `kubernetes-apps`. Grafana: "Platform" (pod-health, node-use) and "Expense App" (3) folders; Namespace owners table: monitoring/kube-system → platform, expense → expense.
- [ ] Route tests on the **generated** config (`amtool config routes test --config.file=<generated> …`):
  - `alertname=PodCrashLooping namespace=expense team=expense severity=warning` → expense receiver only.
  - `alertname=BackendDown namespace=expense team=expense severity=critical` → expense critical only.
  - `alertname=PodCrashLooping namespace=sandbox-a severity=warning` → `platform`.
  - `alertname=ClusterWideImpact team=platform severity=critical` → `platform-incident`.
  - `alertname=NodeNotReady team=platform severity=critical node=x` → `platform-incident`.
  - `alertname=KubePersistentVolumeFillingUp team=platform namespace=expense severity=warning` → write down the actual result (expected: expense receiver via its namespace matcher **and** `platform`).
- [ ] Every drill fires within its time, lands in exactly the channel in §10 (`[expense]` / `[platform]` / `[INCIDENT]`), critical also by e-mail, and resolves after the undo.
- [ ] `terraform destroy` completes in one run; no leftover EBS volumes, ENIs or Route 53 records.
