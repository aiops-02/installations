# eks-v1.3 — Install, alert ownership, and drills (class guide)

2026-12-09 · Sivakumar Reddy

One `terraform apply` builds the cluster, the expense app, monitoring, alerts and dashboards. Then we learn **who owns which alert** and break things on purpose to watch each alert reach the right team. Repo: `aiops-v2/expense-infra-eks-v1.3`, built from `infra-spec-eks-v1.3.md` (updated 2026-12-09 with what Claude Code actually built). If a file name differs in the repo, trust the repo and fix this doc.

---

## Part A — Install

### A0. Commit and push the repo (laptop, once)

Claude Code left everything staged, not committed:

```bash
cd /c/learning/aiops-02/expense-infra-eks-v1.3
git status                       # terraform.tfvars and *.tfstate must NOT be listed
git commit -m "eks v1.3: one apply, ownership-based alerting, drills"
git push -u origin main
```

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
kubectl apply --dry-run=client -f drills/ -R                 # drills are valid (never checked with kubectl on the laptop)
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

(The repo README has the same commands. If `amtool` isn't on the workstation, run it in the Alertmanager pod: `kubectl -n monitoring exec alertmanager-kps-alertmanager-0 -c alertmanager -- amtool …` with the config at `/etc/alertmanager/config_out/alertmanager.env.yaml`.) Any result different from the comment: stop and bring the output.

---

## Part B — Who owns which alert

### B1. The rules

1. **The alert goes to the team that can fix it.** Writing a rule and receiving its alert are separate jobs.
2. **Cause alerts go to the owner of the cause; symptom alerts always go to the app team.** If a node dies and the expense backend goes down, the platform is paged for the node, and the expense team is still told its users are affected. It is never paged for the node itself.
3. **One root cause, one page.** Pod-level noise caused by a platform problem (a dead node) is inhibited; app Down/SLO alerts never are.
4. **The platform doesn't know any team's channel.** Each team declares its own receiver in its own namespace (`AlertmanagerConfig`). The platform owns only the root: default route, inhibit rules, its own channel.
5. **Every namespace has an owner** (label `team`). A namespace without one belongs to the platform until someone claims it, and raises `NamespaceWithoutOwner`.

Analogy for class: an apartment building. The association (platform) owns the building, the lifts, the water and the watchman. Each flat owner (app team) owns what happens inside the flat. The watchman sees smoke from flat 302 and calls the owner of 302. If the whole building loses water, he calls the association **and** puts a notice on the board, so every flat knows. `#platform-alerts` is that notice board.

### B2. The two channels

| Channel | Owner | Gets | Our team's job there |
| --- | --- | --- | --- |
| `#expense-alerts` (+ expense e-mail for critical) | Expense team (us) | Everything with `namespace="expense"`: our app alerts **and** the platform's pod-health alerts about our pods | **Act**: these are ours to fix |
| `#platform-alerts` (+ platform e-mail for critical) | Platform team | Platform alerts, alerts from unowned namespaces; cluster-wide events titled **`[INCIDENT]`** | **Read**: know when the cluster is the cause; don't fix |

Titles show the routing: `[FIRING] [expense] PodCrashLooping`, `[FIRING] [platform] NamespaceWithoutOwner`, `[INCIDENT] [FIRING] NodeNotReady`.

### B3. Ownership matrix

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

Full kps list: Prometheus → Alerts, groups `kubernetes-resources`, `kubernetes-storage`, `kubernetes-system*`, `node-exporter`, `prometheus`, `alertmanager`, `general.rules`.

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

### B4. How an alert finds its channel

Alertmanager reads the route tree top to bottom. The Operator puts the expense team's route **first**, with `continue: true` ("deliver, then keep looking"). Then the platform's root routes. The last root route is a **catch-all → platform**: without it, an alert that already matched the team's route would never reach the platform's default receiver (Claude Code found this while testing; Alertmanager only uses the default when **no** route matched).

```text
1. expense AlertmanagerConfig   matcher namespace="expense"     → #expense-alerts   (continue)
2. Watchdog / InfoInhibitor                                      → nowhere
3. team=~".+", team!="platform"                                  → nowhere (STOP: the team has it)
4. incident list (NodeNotReady, ClusterWideImpact, KubeAPIDown…) → [INCIDENT] #platform-alerts + e-mail
5. severity=critical                                             → #platform-alerts + e-mail
6. catch-all                                                     → #platform-alerts
```

Four examples:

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

### B5. Who owns which files

| Platform (`terraform/`, `k8s/platform/`) | Expense team (`k8s/expense/`) |
| --- | --- |
| Cluster, node group, ALB, DNS | App YAML (MySQL, backend, frontend) |
| kps + blackbox values, root Alertmanager config, `#platform-alerts` | ServiceMonitors, ScrapeConfigs (our URL) |
| `pod-health` rules (`ownership`, `pod_health`, `platform` groups) | `expense-rules` |
| Namespaces and their `team` labels | `AlertmanagerConfig` + Secret `alerting-secrets` (our channel, our e-mail) |
| Pod health, Node USE dashboards | Expense App dashboards |

In a real company these are separate repos with separate access: an app team can create ServiceMonitor / PrometheusRule / AlertmanagerConfig **only in its own namespace** (RBAC). In the lab they are folders of one repo, applied by one `terraform apply`.

### B6. When team #21 joins

1. The platform creates their namespace with label `team: <name>`.
2. In their namespace: a Secret with their Slack webhook (and SMTP password) + an `AlertmanagerConfig` with their channel and e-mail (copy ours), label `release: kps`.
3. Their ServiceMonitors and PrometheusRules, label `release: kps`, every alert with `team: <name>`.
4. CrashLoop, OOM, ImagePull… already work for them: the platform wrote those once.

Skip step 2 and their alerts are dropped (route 3 sends `team=<name>` nowhere, expecting their config). Step 2 comes before step 3.

---

## Part C — Drills

Keep open: **Grafana Pod health** (namespace = expense, then All), **Prometheus → Alerts** (Inactive → Pending → Firing), **#expense-alerts** and **#platform-alerts** side by side. In a second SSH session: `kubectl -n expense get pods -w`.

For each drill: apply → find it on the dashboard → watch Pending → Firing → check it lands in the **right channel and not the other** → find the cause with kubectl → undo → watch it resolve.

Drills 02–05, 11 and 12 are **bare Pods** (no Deployment), so they raise only their own alert, not also `DeploymentReplicasMismatch`. Drills 01, 06, 10 and 13 are Deployments, and `drills/README.md` lists the extra alert each one causes. Pod names: `kubectl -n expense get pods -l drill=true`.

### C1. App-team drills (expect `#expense-alerts`, nothing in `#platform-alerts`)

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

### C2. Ownership drills

| # | Break | Expect in | Must NOT appear in | ≈ fires |
| --- | --- | --- | --- | --- |
| 13 | `kubectl apply -f drills/13-unowned-namespace.yaml` (namespace `sandbox-a`, no `team` label, + a crashlooping Deployment) | `#platform-alerts`: `[platform] NamespaceWithoutOwner`, `[platform] PodCrashLooping` | `#expense-alerts` | 2–3 min |
| 14 | `drills/14-cluster-wide.md`: drills 01 + 13 + `kubectl apply -f drills/14-sandbox-b.yaml` (3 namespaces crashing) | `#expense-alerts`: our PodCrashLooping; `#platform-alerts`: the sandbox ones, then **`[INCIDENT] ClusterWideImpact`** + platform e-mail | — | +1–2 min |
| 15 | `drills/15-node-down.md`: terminate the worker node **not** running `mysql-0` | `#platform-alerts`: **`[INCIDENT] NodeNotReady`** + platform e-mail. `#expense-alerts`: only BackendDown / SLO **if** the app is really hurt | pod-level alerts for pods on that node (inhibited) | 1–2 min; node replaced in 3–5 min |

Drill 15, find the right node first: `kubectl -n expense get pod mysql-0 -o wide` (its node) → pick the **other** node → `kubectl get node <name> -o jsonpath='{.spec.providerID}'` (instance id at the end) → `aws ec2 terminate-instances --instance-ids <id>`. If the node holding mysql-0 died, MySQL could stay down: its EBS disk lives in one AZ and the replacement node may start in the other.

Cleanup: `kubectl -n expense delete deploy,job,pod,pvc -l drill=true; kubectl delete namespace sandbox-a sandbox-b --ignore-not-found`.

### C3. Questions for the class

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

## Part D — Day to day

| You want to… | Edit | Then |
| --- | --- | --- |
| Change replicas, image, env, resources | `k8s/expense/app/<tier>.yaml` | `terraform apply` |
| Add or change an app alert | `k8s/expense/monitoring/rules/expense-rules.yaml` (keep `team: expense`) | promtool check, `terraform apply` |
| Change a pod-health rule (platform) | `k8s/platform/rules/pod-health.yaml` | promtool test, `terraform apply` |
| Change our Slack channel / e-mail | tfvars (`slack_webhook_expense`, `alert_email_expense`) | `terraform apply` |
| Change platform routing / inhibit rules | `k8s/platform/kps-values.yaml.tftpl` | `terraform apply`, then re-run the A4 route tests |
| Add a dashboard | export JSON → `k8s/<owner>/dashboards/<name>.json` | `terraform apply` |
| See what someone changed by hand | — | `terraform plan` (drift) |

Load test (optional). k6 talks to the frontend Service inside the cluster over plain HTTP; the backend's session cookie is always `Secure`, so the script puts the cookie into k6's jar itself (otherwise every call after signup gets 401):

```bash
kubectl -n expense delete job k6-steady --ignore-not-found
kubectl apply -f k8s/expense/loadtest/k6-steady.yaml
kubectl -n expense logs -f job/k6-steady
```

## Part E — End of class (laptop)

```bash
terraform destroy
aws ec2 describe-volumes --filters Name=status,Values=available --query 'Volumes[].VolumeId'   # must be empty
```

Next class: `terraform apply`. Nothing else.

## Errors you may meet

| Error | Cause | Fix |
| --- | --- | --- |
| `apply`: target group / DNS record already exists | v1.2 stack still running | Destroy v1.2 (A1) |
| Apply hangs on `helm_release.kps` | Pod Pending (resources) or PVC | `kubectl -n monitoring get pods,pvc`; `describe` |
| `no matches for kind "ServiceMonitor"` / `"AlertmanagerConfig"` | Terraform order wrong | Report to Claude Code: monitoring objects must depend on kps |
| `terraform plan` after apply shows changes | Something drifts on its own | Bring the plan output; don't ignore it |
| Alert fires, nothing in `#expense-alerts` | AlertmanagerConfig not picked up, or missing `team` / `namespace` label | A4 route tests; Alertmanager → Status: is there a `namespace="expense"` route? Check the alert's labels in Prometheus → Alerts |
| An expense alert shows up in `#platform-alerts` too | It has no `team: expense` label, so route 3 doesn't stop it | Add `team: expense` to the rule; check enforcement (B4) |
| Pod-health alerts have no `namespace` / everything is `namespace="monitoring"` | Namespace enforcement hit kps's own monitors | `excludedFromEnforcement` not applied: report to Claude Code |
| `MySQLDown` right after apply | Exporter user not created at init | `kubectl -n expense logs mysql-0 -c mysql \| grep -i exporter`; the init script runs only on an empty volume |
| Backend `CrashLoopBackOff`: `JWT_SECRET must be at least 32 characters` | Lab secret too short | Fix `k8s/expense/app/secrets.yaml`, `terraform apply`, `kubectl -n expense rollout restart deploy/backend` |
| k6: 401 after signup | Cookie not carried over plain HTTP | Use the repo's `expense-load.js` (cookie jar fix), regenerate the Jobs |
| Destroy hangs on a namespace | Finalizer (TGB or Operator) | `kubectl get <kind> -n <ns> -o yaml \| grep -A3 finalizers`; report to Claude Code |
