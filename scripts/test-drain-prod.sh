#!/usr/bin/env bash
# Usage: ./test-drain-prod.sh [drains] [mode]
#   drains   number of nodes to drain from the target pool        (default 1)
#   mode     sequential = one node after another                  (default)
#            parallel   = cordon all targets, drain concurrently
# Environment:
#   PDB_MODE=max1|min1|none     PDB flavor for every service      (default max1)
#   PDB_SINGLES=same|none       PDBs on single-replica services   (default same)
#   EXTRA_NODE=1                uncordon the spare node first (simulates scaling up before the drain)
#   TARGET_POOL=prod|system     pool whose nodes are drained      (default prod)
#
# Runs the 50 services of data/services.csv (all nginx) on the 8 schedulable workers of kind/kind-config.yaml,
# drains nodes, and samples ready replicas of every service once a second. Reports PDB refusals,
# services that lost all replicas, and what is still Pending afterwards.
# Reset with ./cleanup.sh. Assumption: no workload is pinned to a pool (nodeSelector/affinity).
set -u
DRAINS="${1:-1}"
MODE="${2:-sequential}"
PDB_MODE="${PDB_MODE:-max1}"
PDB_SINGLES="${PDB_SINGLES:-same}"
EXTRA_NODE="${EXTRA_NODE:-0}"
TARGET_POOL="${TARGET_POOL:-prod}"
DRAIN_TIMEOUT=120
RECOVER_TIMEOUT=120
cd "$(dirname "$0")"
ROOT="$(cd .. && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

EXPECTED=$(tr -d "\r" < "$ROOT/data/services.csv" | awk -F, 'NR>1 && $2 ~ /^[0-9]+$/ {s+=$2} END{print s}')
NSERVICES=$(tr -d "\r" < "$ROOT/data/services.csv" | awk -F, 'NR>1 && $1 != "" {n++} END{print n}')

ready_total() {
  kubectl get deploy,sts -l sim=prod -o custom-columns=R:.status.readyReplicas --no-headers 2>/dev/null \
    | awk '$1 ~ /^[0-9]+$/ {s+=$1} END{print s+0}'
}
wait_ready() { # wait_ready <seconds>
  local i
  for ((i = 0; i < $1; i++)); do
    [ "$(ready_total)" -ge "$EXPECTED" ] && return 0
    sleep 1
  done
  return 1
}
pods_per_node() {
  kubectl get pods -A -o custom-columns=N:.spec.nodeName --no-headers | sort | uniq -c | sed 's/^/   /'
}

if [ -n "$(kubectl get deploy -l sim=prod -o name 2>/dev/null)" ]; then
  echo "Existing test workloads found. Run ./cleanup.sh first."; exit 2
fi

SPARE=$(kubectl get nodes -l sim-role=spare -o name | sed 's#node/##')
if [ -z "$SPARE" ]; then
  echo "No node labeled sim-role=spare. Recreate the cluster with scripts/recreate-cluster.sh."; exit 2
fi
mapfile -t POOL_NODES < <(kubectl get nodes -l "agentpool=$TARGET_POOL,sim-role!=spare" -o name | sed 's#node/##' | sort)
TARGETS=("${POOL_NODES[@]:0:$DRAINS}")
[ "${#TARGETS[@]}" -eq 0 ] && { echo "No nodes to drain in pool $TARGET_POOL"; exit 2; }

echo "== Config: services=$NSERVICES pods=$EXPECTED pdb=$PDB_MODE singles=$PDB_SINGLES drains=$DRAINS mode=$MODE pool=$TARGET_POOL extra_node=$EXTRA_NODE"
if [ "$EXTRA_NODE" = "1" ]; then
  echo "== Spare node $SPARE stays schedulable (EXTRA_NODE=1)"
  kubectl uncordon "$SPARE" >/dev/null
else
  echo "== Cordon spare node $SPARE"
  kubectl cordon "$SPARE" >/dev/null
fi

echo "== Applying filler daemonsets (13 daemonset pods per node with kindnet and kube-proxy)"
./gen-fillers.sh | kubectl apply -f - >/dev/null
kubectl rollout status daemonset -l sim=filler --timeout=180s >/dev/null || echo "WARN: fillers not fully rolled out"

echo "== Applying $NSERVICES services"
PDB_MODE="$PDB_MODE" PDB_SINGLES="$PDB_SINGLES" ./gen-workloads.sh | kubectl apply -f - >/dev/null
if ! wait_ready 300; then
  echo "Workloads did not reach $EXPECTED ready (have $(ready_total)). Check capacity."; exit 2
fi
sleep 3

echo "== State before drain: $(ready_total)/$EXPECTED ready"
echo "   pods per node (all namespaces, max 30 each):"; pods_per_node
echo "   PDBs: $(kubectl get pdb -l sim=prod --no-headers 2>/dev/null | wc -l)"

sampler() {
  while true; do
    t=$(date +%s)
    kubectl get deploy,sts -l sim=prod -o custom-columns=N:.metadata.name,D:.spec.replicas,R:.status.readyReplicas --no-headers 2>/dev/null \
      | awk -v t="$t" '{r = ($3 == "<none>") ? 0 : $3; print t, $1, $2, r}' >> "$WORK/samples"
    sleep 1
  done
}

# run_step <node...>: drain the given nodes (concurrently if more than one) while sampling.
run_step() {
  local nodes=("$@") pids=() rcs=() n i rc maxrc=0 refusals=0
  : > "$WORK/samples"
  sampler & local SAMPLER=$!

  [ "${#nodes[@]}" -gt 1 ] && kubectl cordon "${nodes[@]}" >/dev/null
  for n in "${nodes[@]}"; do
    kubectl drain "$n" --ignore-daemonsets --delete-emptydir-data --timeout="${DRAIN_TIMEOUT}s" >"$WORK/drain-$n.log" 2>&1 &
    pids+=($!)
  done
  for i in "${!pids[@]}"; do wait "${pids[$i]}"; rcs+=($?); done

  wait_ready "$RECOVER_TIMEOUT"
  sleep 5
  kill "$SAMPLER" 2>/dev/null; wait "$SAMPLER" 2>/dev/null

  for n in "${nodes[@]}"; do
    refusals=$((refusals + $(grep -c 'Cannot evict pod' "$WORK/drain-$n.log")))
  done
  for rc in "${rcs[@]}"; do [ "$rc" -gt "$maxrc" ] && maxrc=$rc; done

  # per service: name desired min_ready seconds_below seconds_at_zero
  awk '{n=$2; d[n]=$3; if(!(n in mn)||$4<mn[n]) mn[n]=$4; if($4<$3) b[n]++; if($4==0) z[n]++}
       END{for(n in d) printf "%s %d %d %d %d\n", n, d[n], mn[n], b[n]+0, z[n]+0}' "$WORK/samples" > "$WORK/per"
  local MINTOTAL READY PENDING MULTI_ZERO SINGLE_ZERO MULTI_DEG
  MINTOTAL=$(awk '{s[$1]+=$4} END{for(t in s) print s[t]}' "$WORK/samples" | sort -n | head -1)
  READY=$(ready_total)
  PENDING=$(kubectl get pods -l sim=prod --field-selector=status.phase=Pending --no-headers 2>/dev/null | wc -l)
  MULTI_ZERO=$(awk '$2>=2 && $3==0 {printf "%s(%ds) ", $1, $5}' "$WORK/per")
  SINGLE_ZERO=$(awk '$2==1 && $3==0 {printf "%s(%ds) ", $1, $5}' "$WORK/per")
  MULTI_DEG=$(awk '$2>=2 && $3>0 && $3<$2 {printf "%s(%d/%d,%ds) ", $1, $3, $2, $4}' "$WORK/per")

  echo "-- nodes drained: ${nodes[*]}   (drain exit codes: ${rcs[*]})"
  echo "-- PDB eviction refusals: $refusals | lowest total ready during drain: $MINTOTAL/$EXPECTED"
  echo "-- replicated services that lost ALL replicas: ${MULTI_ZERO:-none}"
  echo "-- replicated services degraded (min/desired, seconds below): ${MULTI_DEG:-none}"
  echo "-- single-replica services that went to 0 (expected on any eviction): ${SINGLE_ZERO:-none}"
  echo "-- final: $READY/$EXPECTED ready, $PENDING Pending"
  if [ "$PENDING" -gt 0 ]; then
    kubectl get pods -l sim=prod --field-selector=status.phase=Pending -o custom-columns=A:.metadata.labels.app --no-headers | sort | uniq -c | sed 's/^/   pending: /'
    echo "   $(kubectl get events -A --field-selector reason=FailedScheduling --sort-by=.lastTimestamp -o custom-columns=M:.message --no-headers 2>/dev/null | tail -1)"
  fi
  if [ "$maxrc" -ne 0 ]; then
    echo "   services whose pods the PDB refused to evict:"
    cat "$WORK"/drain-*.log | grep 'Cannot evict pod' | sed -n 's/.*pods\/"\([^"]*\)".*/\1/p' | sed 's/-[a-z0-9]*-[a-z0-9]*$//' | sort | uniq -c | sort -rn | head -10 | sed 's/^/     /'
  fi
  echo "   pods per node now:"; pods_per_node

  if [ "$maxrc" -ne 0 ]; then
    echo "RESULT ${nodes[*]}: FAIL - drain blocked/timed out"; return 1
  elif [ "$READY" -lt "$EXPECTED" ] || [ "$PENDING" -gt 0 ]; then
    echo "RESULT ${nodes[*]}: FAIL - drain exited 0 but only $READY/$EXPECTED ready, $PENDING Pending (not enough pod slots)"; return 1
  elif [ -n "$MULTI_ZERO" ]; then
    echo "RESULT ${nodes[*]}: WARN - recovered, but replicated services lost all replicas: $MULTI_ZERO"; return 2
  else
    echo "RESULT ${nodes[*]}: PASS - $READY/$EXPECTED ready, lowest during drain $MINTOTAL"; return 0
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
    run_step "$n" || RESULT=1
  done
fi

echo
echo "== Cleanup with ./cleanup.sh"
exit $RESULT
