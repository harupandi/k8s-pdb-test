# Plan (prod simulation): node drains on a production-like layout

Follows [plan-max-unavailable.md](plan-max-unavailable.md) and [plan-min-available.md](plan-min-available.md), which used a toy model (1 nginx deployment, 4 nodes). This plan reproduces the real topology and workload list so the results transfer to production.

## Production facts (from the user)
- 2 node pools: `default` (system mode, 3 nodes) and `prod` (user mode, 5 nodes), 8 nodes in total. Some user workloads run in the default pool.
- 13 daemonsets (8 replicas each, so 13 pods per node) and 1 statefulset with 1 replica.
- 50 deployments, 119 pods, taken from the list in `data/services.csv` (names differ from production). With the statefulset: **120 workload pods**. 16 deployments plus the statefulset have a single replica.
- 22–30 pods per node in total, `max-pods: 30` (Azure CNI).

## Capacity model
Each node has 30 − 13 = **17 workload slots**.

| state | schedulable nodes | slots | pods | result |
|---|---|---|---|---|
| start | 8 | 136 | 120 | 16 spare |
| 1 node drained | 7 | 119 | 120 | **1 short** |
| 2 nodes drained | 6 | 102 | 120 | 18 short |
| with spare node, 1 drained | 8 | 136 | 120 | fits |
| with spare node, 2 drained | 7 | 119 | 120 | 1 short |

So production is already one pod short after a single drain, which matches the stuck drains that need the cordon, restart and evict workaround. Adding one node before draining fixes one drain and not two.

## KIND layout (`kind/kind-config.yaml`)
- 8 schedulable workers: 3 with `agentpool=system`, 5 with `agentpool=prod`, plus a 9th worker (`sim-role=spare`) that the script keeps cordoned. `EXTRA_NODE=1` uncordons it, simulating scale-up before the drain.
- `max-pods: 30` on every worker. kindnet and kube-proxy use 2 slots, and `scripts/gen-fillers.sh` adds 11 placeholder daemonsets (pause containers) for 13 per node, as in production.
- The old 6-worker layout is saved as `kind/kind-config.6-workers.yaml`.
- Create it with `kind create cluster --name test-pdb --config kind/kind-config.yaml`. This deletes the existing cluster of the same name first (`kind delete cluster --name test-pdb`). `kind` is not installed in WSL at the moment.

## Tooling
- `data/services.csv`: `name,replicas,kind` for the 50 deployments and the statefulset (`sts-single`, no PVC).
- `scripts/gen-workloads.sh`: generates one nginx workload per row (5m CPU and 8Mi requests, so only pod slots limit scheduling) with a PDB each. `PDB_MODE=max1|min1|none` and `PDB_SINGLES=same|none` choose the PDBs.
- `scripts/gen-fillers.sh`: the placeholder daemonsets.
- `scripts/test-drain-prod.sh [drains] [mode]` (`sequential` or `parallel`): sets everything up, drains nodes of `TARGET_POOL` (`prod` by default), and samples the ready replicas of every service each second. It reports PDB refusals, replicated services that lost all replicas, degraded services, single-replica services that hit 0, and what is Pending afterwards. Verdicts: FAIL (drain blocked, or not recovered), WARN (a replicated service lost all replicas), PASS.
- `scripts/cleanup.sh` removes everything with `sim=prod` or `sim=filler` and uncordons all nodes. Run it between scenarios. The script does not write logs itself; use `scripts/test-drain-prod.sh ... | tee logs/prod-sim/<scenario>.log`.

## Scenarios
| # | PDBs | extra node | drains | expected |
|---|---|---|---|---|
| 1 | `max1`, singles included | no | 1 | FAIL: 1 pod Pending (119 slots for 120). The PDB blocks only that service, not the whole drain, because the PDBs are per service. |
| 2 | `max1`, singles included | no | 2 sequential | FAIL on both, with 18 pods Pending by the end |
| 3 | `max1`, singles included | yes | 1 | PASS (fits), singles still go to 0 briefly |
| 4 | `max1`, singles included | yes | 2 sequential | drain #1 PASS, drain #2 FAIL (1 short) |
| 5 | `min1`, singles included | no | 1 | FAIL: the 16 singles plus the statefulset have 0 allowed disruptions, so the drain blocks on every one that sits on the node |
| 6 | `min1`, `PDB_SINGLES=none` | no | 1 | like scenario 1: no PDB protection against the capacity shortage, so more services degrade |
| 7 | `min1`, `PDB_SINGLES=none` | yes | 1 | PASS |
| 8 | `max1` | yes | 2 parallel | availability drops further than in 4 |
| 9 | `max1`, `TARGET_POOL=system` | no | 1 | the system nodes also hold application pods, so coredns, konnectivity and the rest compete for slots |

Commands: `PDB_MODE=max1 scripts/test-drain-prod.sh 1`, `EXTRA_NODE=1 PDB_MODE=max1 scripts/test-drain-prod.sh 2`, `PDB_MODE=min1 PDB_SINGLES=none scripts/test-drain-prod.sh 1`.

## Assumptions and considerations
- **No pod is pinned to a pool.** The test lets any pod run on any of the 8 nodes. In production a `nodeSelector`, affinity or toleration could pin some pods, which would make real capacity tighter than modeled. This was not verified yet. Check with `kubectl get deploy -A -o yaml | grep -B2 -A4 nodeSelector`.
- **Pods are spread.** The deployments use `topologySpreadConstraints` on hostname with `ScheduleAnyway`, copied from the earlier tests. Production may differ.
- **The statefulset has no PVC.** An Azure Disk PVC pins the pod to its zone, so a drain with no free slot in that zone leaves it Pending even when other zones have room. KIND cannot show this.
- **Daemonset slots are modeled as 13 pods per node.** If production daemonsets don't all run on every node, slots per node differ.
- **PDBs in production are unknown.** The test applies the same PDB to every service. The real mix may differ, so the results show the two extremes (`maxUnavailable: 1` and `minAvailable: 1`).
- **A 1-replica service goes to 0 on any eviction** unless its replacement starts first. The script lists these separately and does not count them as a WARN.
- **Node and pod counts are not scaled down.** Results should map directly to production, but this is still nginx. Startup time and probes are much faster than the real services.

## Verification checklist
- `kubectl get nodes -L agentpool,sim-role` shows 3 system, 5 prod and 1 spare node (cordoned).
- `kubectl get nodes -o custom-columns=N:.metadata.name,PODS:.status.allocatable.pods` shows 30 on every worker.
- Before the drain: 120 ready workload pods, 13 daemonset pods on every worker, and about 17 workload pods per schedulable node (the spare node has none).
- Scenario 1: 119/120 ready, 1 Pending with `Too many pods` in the event.
- Run `scripts/cleanup.sh` between scenarios.
