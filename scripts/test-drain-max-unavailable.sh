#!/usr/bin/env bash
# Usage: ./test-drain-max-unavailable.sh [replicas] [drains]
#   replicas  deployment replicas (default 10)
#   drains    how many sequential node drains to attempt (default 2)
# PDB: maxUnavailable: 1 (k8s-manifests/pdb-max-unavailable.yaml). Reset with ./cleanup.sh.
# Cordons 2 workers (simulated removed nodes), applies manifests, then drains
# schedulable workers one after another. After each drain it waits for the
# deployment to recover and reports PASS/FAIL, since `kubectl drain` exits 0
# even when replacement pods are left Pending.
set -u
REPLICAS="${1:-10}"
DRAINS="${2:-2}"
RECOVER_TIMEOUT=60
cd "$(dirname "$0")"
ROOT="$(cd .. && pwd)"

mapfile -t WORKERS < <(kubectl get nodes -l '!node-role.kubernetes.io/control-plane' -o name | sed 's#node/##' | sort)

echo "== Cordon ${WORKERS[0]} ${WORKERS[1]} (simulated removed nodes)"
kubectl cordon "${WORKERS[0]}" "${WORKERS[1]}"

kubectl apply -f "$ROOT/k8s-manifests/deployment.yaml" -f "$ROOT/k8s-manifests/service.yaml" -f "$ROOT/k8s-manifests/pdb-max-unavailable.yaml"
kubectl scale deployment/nginx --replicas="$REPLICAS"
kubectl rollout status deployment/nginx --timeout=120s

report() {
  kubectl get pods -l app=nginx -o wide
  kubectl get pdb nginx
  kubectl get pods -l app=nginx --field-selector=status.phase=Pending -o name | while read -r p; do
    echo "-- $p"; kubectl describe "$p" | grep FailedScheduling
  done
}

echo "== State before drain"
report

RESULT=0
for ((i = 0; i < DRAINS; i++)); do
  TARGET="${WORKERS[$((2 + i))]:-}"
  [ -z "$TARGET" ] && { echo "No more workers to drain"; break; }

  echo; echo "== Drain #$((i + 1)): $TARGET"
  kubectl drain "$TARGET" --ignore-daemonsets --delete-emptydir-data --timeout=60s
  DRAIN_RC=$?

  # drain returns once evictions are accepted; wait for replacements to become Ready.
  kubectl wait deployment/nginx --for=condition=Available --timeout="${RECOVER_TIMEOUT}s" >/dev/null 2>&1
  sleep 5
  READY=$(kubectl get deployment nginx -o jsonpath='{.status.readyReplicas}')
  READY=${READY:-0}
  PENDING=$(kubectl get pods -l app=nginx --field-selector=status.phase=Pending --no-headers 2>/dev/null | wc -l)
  ALLOWED=$(kubectl get pdb nginx -o jsonpath='{.status.disruptionsAllowed}')

  echo "-- state after drain #$((i + 1))"
  report

  if [ "$DRAIN_RC" -ne 0 ]; then
    echo "RESULT drain #$((i + 1)): FAIL - drain blocked/timed out (rc=$DRAIN_RC)"; RESULT=1; break
  elif [ "$READY" -lt "$REPLICAS" ] || [ "$PENDING" -gt 0 ]; then
    echo "RESULT drain #$((i + 1)): FAIL - drain exited 0 but only $READY/$REPLICAS ready, $PENDING Pending (not enough pod slots)"; RESULT=1
  elif [ "${ALLOWED:-0}" -lt 1 ]; then
    echo "RESULT drain #$((i + 1)): WARN - $READY/$REPLICAS ready but PDB allows 0 disruptions"; RESULT=1
  else
    echo "RESULT drain #$((i + 1)): PASS - $READY/$REPLICAS ready, PDB allows $ALLOWED"
  fi
done

echo
echo "== Cleanup with ./cleanup.sh"
exit $RESULT
