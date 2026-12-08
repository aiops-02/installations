#!/usr/bin/env bash
# Minimal Fruit operator: reconciles Fruit CRs into Deployments.
# Requires: kubectl (1.24+), jq

set -uo pipefail

INTERVAL="${INTERVAL:-5}"                 # seconds between reconcile loops
GROUP_VERSION="farm.example.com/v1"
IMAGE="${IMAGE:-nginx:1.27-alpine}"

log() { echo "$(date '+%F %T') [fruit-operator] $*"; }

set_status() {
  local ns="$1" name="$2" phase="$3"
  kubectl patch fruit "$name" -n "$ns" \
    --subresource=status --type=merge \
    -p "{\"status\":{\"phase\":\"$phase\"}}" >/dev/null
}

reconcile() {
  local fruit_json="$1"

  local ns name uid fname color count ripeness organic
  ns=$(jq -r '.metadata.namespace' <<<"$fruit_json")
  name=$(jq -r '.metadata.name' <<<"$fruit_json")
  uid=$(jq -r '.metadata.uid' <<<"$fruit_json")
  fname=$(jq -r '.spec.name' <<<"$fruit_json")
  color=$(jq -r '.spec.color' <<<"$fruit_json")
  count=$(jq -r '.spec.count' <<<"$fruit_json")
  ripeness=$(jq -r '.spec.ripeness // "ripe"' <<<"$fruit_json")
  organic=$(jq -r '.spec.organic // false' <<<"$fruit_json")

  local deploy="fruit-${name}"
  local replicas="$count"
  local phase="Ready"

  # Business rule: overripe fruit gets scaled to zero
  if [[ "$ripeness" == "overripe" ]]; then
    replicas=0
    phase="Spoiled"
  fi

  # apply is idempotent: creates if missing, updates if spec changed.
  # ownerReference means deleting the Fruit auto-deletes the Deployment.
  kubectl apply -f - >/dev/null <<EOF
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ${deploy}
  namespace: ${ns}
  labels:
    app: ${deploy}
    managed-by: fruit-operator
  ownerReferences:
    - apiVersion: ${GROUP_VERSION}
      kind: Fruit
      name: ${name}
      uid: ${uid}
      controller: true
spec:
  replicas: ${replicas}
  selector:
    matchLabels:
      app: ${deploy}
  template:
    metadata:
      labels:
        app: ${deploy}
        fruit: ${fname,,}
        color: ${color,,}
    spec:
      containers:
        - name: fruit
          image: ${IMAGE}
          env:
            - name: FRUIT_NAME
              value: "${fname}"
            - name: FRUIT_COLOR
              value: "${color}"
            - name: FRUIT_ORGANIC
              value: "${organic}"
EOF

  if [[ $? -eq 0 ]]; then
    set_status "$ns" "$name" "$phase"
    log "reconciled ${ns}/${name}: deployment=${deploy} replicas=${replicas} phase=${phase}"
  else
    set_status "$ns" "$name" "Error"
    log "ERROR reconciling ${ns}/${name}"
  fi
}

log "starting, interval=${INTERVAL}s"
while true; do
  fruits=$(kubectl get fruits --all-namespaces -o json 2>/dev/null)
  if [[ -n "$fruits" ]]; then
    while IFS= read -r item; do
      [[ -n "$item" ]] && reconcile "$item"
    done < <(jq -c '.items[]' <<<"$fruits")
  else
    log "could not list fruits (is the CRD installed?)"
  fi
  sleep "$INTERVAL"
done