#!/usr/bin/env bash
# Usage: PDB_MODE=max1|min1|none PDB_SINGLES=same|none ./gen-workloads.sh [data/services.csv] | kubectl apply -f -
#   PDB_MODE     max1 = maxUnavailable: 1 on every PDB (default)
#                min1 = minAvailable: 1 on every PDB
#                none = no PDBs
#   PDB_SINGLES  same = single-replica services get the PDB too (default; with min1 this blocks drains)
#                none = single-replica services get no PDB
# Emits one nginx Deployment (or StatefulSet) plus a PDB per row of the CSV (name,replicas,kind).
set -eu
cd "$(dirname "$0")"
ROOT="$(cd .. && pwd)"
CSV="${1:-$ROOT/data/services.csv}"
PDB_MODE="${PDB_MODE:-max1}"
PDB_SINGLES="${PDB_SINGLES:-same}"

tr -d '\r' < "$CSV" | tail -n +2 | while IFS=, read -r name replicas kind; do
  [ -z "$name" ] && continue
  kind="${kind:-deployment}"
  if [ "$kind" = "statefulset" ]; then
    head="apiVersion: apps/v1
kind: StatefulSet"
    extra="  serviceName: $name
  podManagementPolicy: Parallel"
  else
    head="apiVersion: apps/v1
kind: Deployment"
    extra="  strategy:
    type: RollingUpdate
    rollingUpdate:
      maxSurge: 1
      maxUnavailable: 0"
  fi
  cat <<EOF
---
$head
metadata:
  name: $name
  labels:
    app: $name
    sim: prod
spec:
  replicas: $replicas
$extra
  selector:
    matchLabels:
      app: $name
  template:
    metadata:
      labels:
        app: $name
        sim: prod
    spec:
      topologySpreadConstraints:
        - maxSkew: 1
          topologyKey: kubernetes.io/hostname
          whenUnsatisfiable: ScheduleAnyway
          labelSelector:
            matchLabels:
              app: $name
      containers:
        - name: nginx
          image: nginx:1.27
          ports:
            - containerPort: 80
          resources:
            requests:
              cpu: 5m
              memory: 8Mi
            limits:
              cpu: 100m
              memory: 64Mi
          readinessProbe:
            httpGet:
              path: /
              port: 80
            initialDelaySeconds: 1
            periodSeconds: 2
EOF

  [ "$PDB_MODE" = "none" ] && continue
  [ "$replicas" = "1" ] && [ "$PDB_SINGLES" = "none" ] && continue
  if [ "$PDB_MODE" = "min1" ]; then budget="minAvailable: 1"; else budget="maxUnavailable: 1"; fi
  cat <<EOF
---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: $name
  labels:
    sim: prod
spec:
  $budget
  selector:
    matchLabels:
      app: $name
EOF
done
