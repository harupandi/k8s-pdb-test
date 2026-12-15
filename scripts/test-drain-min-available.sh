#!/usr/bin/env bash
# Usage: ./test-drain-min-available.sh [replicas] [drains] [mode] [minAvailable]
#   replicas      deployment replicas                              (default 10)
#   drains        number of nodes to drain                         (default 2)
#   mode          sequential = one node after another              (default)
#                 parallel   = cordon all targets, drain concurrently
#   minAvailable  PDB minAvailable value, integer or percent       (default 1)
#   EXTRA_NODE=1  uncordon one extra worker before the drains (simulates scaling up first)
#
# Unlike test-drain-max-unavailable.sh, this focuses on availability DURING the drain: a sampler records the
# ready replica count every second, and the verdict uses the minimum ready count and the time
# spent below the desired replicas, since minAvailable: 1 rarely blocks an eviction.
set -u
REPLICAS="${1:-10}"
DRAINS="${2:-2}"
MODE="${3:-sequential}"
MIN_AVAILABLE="${4:-1}"
EXTRA_NODE="${EXTRA_NODE:-0}"
DRAIN_TIMEOUT=60
RECOVER_TIMEOUT=60
cd "$(dirname "$0")"
ROOT="$(cd .. && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

mapfile -t WORKERS < <(kubectl get nodes -l '!node-role.kubernetes.io/control-plane' -o name | sed 's#node/##' | sort)

echo "== Config: replicas=$REPLICAS drains=$DRAINS mode=$MODE minAvailable=$MIN_AVAILABLE extra_node=$EXTRA_NODE"
if [ "$EXTRA_NODE" = "1" ]; then
  # Scale-up simulation: only one node is "removed", leaving 5 schedulable workers instead of 4.
  echo "== Cordon ${WORKERS[0]} only (EXTRA_NODE=1: ${WORKERS[1]} stays schedulable as added capacity)"
  kubectl cordon "${WORKERS[0]}" >/dev/null
  TARGETS=("${WORKERS[@]:2:$DRAINS}")
else
  echo "== Cordon ${WORKERS[0]} ${WORKERS[1]} (simulated removed nodes)"
  kubectl cordon "${WORKERS[0]}" "${WORKERS[1]}" >/dev/null
  TARGETS=("${WORKERS[@]:2:$DRAINS}")
fi

kubectl apply -f "$ROOT/k8s-manifests/deployment.yaml" -f "$ROOT/k8s-manifests/service.yaml" >/dev/null
cat <<EOF | kubectl apply -f - >/dev/null
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: nginx
spec:
  minAvailable: ${MIN_AVAILABLE}
  selector:
    matchLabels:
      app: nginx
EOF
kubectl scale deployment/nginx --replicas="$REPLICAS" >/dev/null
kubectl rollout status deployment/nginx --timeout=120s >/dev/null
sleep 3

echo "== State before drain"
kubectl get pods -l app=nginx -o wide --no-headers | awk '{print $7}' | sort | uniq -c | sed 's/^/   pods on /'
kubectl get pdb nginx

# run_step <node...>: drain the given nodes (concurrently if more than one), sampling ready replicas.
run_step() {
  local nodes=("$@") pids=() rcs=() n i
  : > "$WORK/samples"
  ( while true; do
      r=$(kubectl get deployment nginx -o jsonpath='{.status.readyReplicas}' 2>/dev/null); echo "${r:-0}" >> "$WORK/samples"; sleep 1
    done ) &
  local SAMPLER=$!

  [ "${#nodes[@]}" -gt 1 ] && kubectl cordon "${nodes[@]}" >/dev/null
  for n in "${nodes[@]}"; do
    kubectl drain "$n" --ignore-daemonsets --delete-emptydir-data --timeout="${DRAIN_TIMEOUT}s" >"$WORK/drain-$n.log" 2>&1 &
    pids+=($!)
  done
  for i in "${!pids[@]}"; do wait "${pids[$i]}"; rcs+=($?); done

  kubectl wait deployment/nginx --for=condition=Available --timeout="${RECOVER_TIMEOUT}s" >/dev/null 2>&1
  sleep 5
  kill "$SAMPLER" 2>/dev/null; wait "$SAMPLER" 2>/dev/null

  local refusals=0 maxrc=0 rc
  for n in "${nodes[@]}"; do
    refusals=$((refusals + $(grep -c 'Cannot evict pod' "$WORK/drain-$n.log")))
  done
  for rc in "${rcs[@]}"; do [ "$rc" -gt "$maxrc" ] && maxrc=$rc; done

  local MIN BELOW READY PENDING ALLOWED
  MIN=$(sort -n "$WORK/samples" | head -1)
  BELOW=$(awk -v r="$REPLICAS" '$1 < r' "$WORK/samples" | wc -l)
  READY=$(kubectl get deployment nginx -o jsonpath='{.status.readyReplicas}'); READY=${READY:-0}
  PENDING=$(kubectl get pods -l app=nginx --field-selector=status.phase=Pending --no-headers 2>/dev/null | wc -l)
  ALLOWED=$(kubectl get pdb nginx -o jsonpath='{.status.disruptionsAllowed}')

  echo "-- nodes drained: ${nodes[*]}   (drain exit codes: ${rcs[*]})"
  echo "-- PDB eviction refusals: $refusals | min ready during drain: $MIN/$REPLICAS | seconds below $REPLICAS ready: $BELOW"
  echo "-- final: $READY/$REPLICAS ready, $PENDING Pending, PDB allows $ALLOWED"
  kubectl get pods -l app=nginx -o wide --no-headers | awk '{print $7}' | sort | uniq -c | sed 's/^/   pods on /'
  kubectl get pods -l app=nginx --field-selector=status.phase=Pending -o name | while read -r p; do
    echo "   $p: $(kubectl describe "$p" | grep FailedScheduling | head -1 | sed 's/^ *//')"
  done

  if [ "$maxrc" -ne 0 ]; then
    echo "RESULT ${nodes[*]}: FAIL - drain blocked/timed out"; return 1
  elif [ "$READY" -lt "$REPLICAS" ] || [ "$PENDING" -gt 0 ]; then
    echo "RESULT ${nodes[*]}: FAIL - drain exited 0 but only $READY/$REPLICAS ready, $PENDING Pending (not enough pod slots)"; return 1
  elif [ "$MIN" -lt $(( (REPLICAS + 1) / 2 )) ]; then
    echo "RESULT ${nodes[*]}: WARN - recovered, but ready replicas dropped to $MIN/$REPLICAS during the drain"; return 2
  else
    echo "RESULT ${nodes[*]}: PASS - $READY/$REPLICAS ready, lowest during drain $MIN"; return 0
  fi
}

RESULT=0
if [ "$MODE" = "parallel" ]; then
  echo; echo "== Parallel drain of: ${TARGETS[*]}"
  run_step "${TARGETS[@]}" || RESULT=1
else
  i=0
  for n in "${TARGETS[@]}"; do
    i=$((i + 1)); echo; echo "== Drain #$i: $n"
    # Keep going after a FAIL: with minAvailable the PDB does not stop the next drain.
    run_step "$n" || RESULT=1
  done
fi

echo
echo "== Cleanup with ./cleanup.sh"
exit $RESULT
