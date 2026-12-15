#!/usr/bin/env bash
# Recreates the KIND cluster from kind/kind-config.yaml (deletes the existing test-pdb cluster first).
set -eu
cd "$(dirname "$0")"
ROOT="$(cd .. && pwd)"
KIND="${KIND:-$HOME/go/bin/kind}"
"$KIND" version
"$KIND" delete cluster --name test-pdb
"$KIND" create cluster --name test-pdb --config "$ROOT/kind/kind-config.yaml"
kubectl label node test-pdb-worker9 sim-role=spare --overwrite
kubectl get nodes -L agentpool,sim-role -o custom-columns=N:.metadata.name,POOL:.metadata.labels.agentpool,ROLE:.metadata.labels.sim-role,PODS:.status.allocatable.pods
