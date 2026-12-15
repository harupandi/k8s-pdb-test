#!/usr/bin/env bash
# Resets the cluster after any of the test-drain-*.sh scripts: deletes the test resources and
# uncordons all nodes.
#  - test-drain-max-unavailable.sh / test-drain-min-available.sh: single "nginx" deployment, service
#    and PDB (the PDB is deleted by name because the min-available script applies it from stdin).
#  - test-drain-prod.sh: everything labeled sim=prod (deployments, statefulset, PDBs) plus the
#    sim=filler placeholder daemonsets.
set -u
cd "$(dirname "$0")"
ROOT="$(cd .. && pwd)"

echo "== Deleting single-nginx test resources"
kubectl delete -f "$ROOT/k8s-manifests/deployment.yaml" -f "$ROOT/k8s-manifests/service.yaml" --ignore-not-found
kubectl delete pdb nginx --ignore-not-found

echo "== Deleting production-simulation resources (sim=prod, sim=filler)"
kubectl delete deployment,statefulset,pdb -l sim=prod --ignore-not-found
kubectl delete daemonset -l sim=filler --ignore-not-found

echo "== Waiting for test pods to terminate"
kubectl wait pod -l 'app=nginx' --for=delete --timeout=60s 2>/dev/null || true
kubectl wait pod -l 'sim in (prod,filler)' --for=delete --timeout=120s 2>/dev/null || true

echo "== Uncordoning all nodes"
mapfile -t NODES < <(kubectl get nodes -o name | sed 's#node/##')
kubectl uncordon "${NODES[@]}"

echo "== Nodes"
kubectl get nodes
echo "test pods left: $(kubectl get pods -A -l 'sim in (prod,filler)' --no-headers 2>/dev/null | wc -l) (nginx: $(kubectl get pods -l app=nginx --no-headers 2>/dev/null | wc -l))"
