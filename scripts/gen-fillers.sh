#!/usr/bin/env bash
# Usage: FILLERS=11 ./gen-fillers.sh | kubectl apply -f -
# Emits FILLERS placeholder DaemonSets (pause containers). Together with kindnet and kube-proxy
# they make 13 daemonset pods per node, like production, leaving 30 - 13 = 17 workload slots.
set -eu
FILLERS="${FILLERS:-11}"
for ((i = 1; i <= FILLERS; i++)); do
  n=$(printf 'ds-filler-%02d' "$i")
  cat <<EOF
---
apiVersion: apps/v1
kind: DaemonSet
metadata:
  name: $n
  labels:
    sim: filler
spec:
  selector:
    matchLabels:
      app: $n
  template:
    metadata:
      labels:
        app: $n
        sim: filler
    spec:
      terminationGracePeriodSeconds: 0
      containers:
        - name: pause
          image: registry.k8s.io/pause:3.10
          resources:
            requests:
              cpu: 1m
              memory: 1Mi
EOF
done
