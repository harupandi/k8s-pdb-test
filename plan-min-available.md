# Plan (minAvailable): Drains under IP/pod-slot scarcity when the PDB uses `minAvailable: 1`

Same context and model as [plan-max-unavailable.md](plan-max-unavailable.md), which tested `maxUnavailable: 1`. Production uses `minAvailable: 1`, so this plan tests that.

## Context
Azure CNI assigns 1 IP per pod and pre-reserves max-pods+1 (31) IPs per node, so IP use = nodes × 31 (17 nodes ≈ 527 IPs; a /22 caps at 30 nodes, 1019 usable IPs). Scale-down is the only way to free IPs, and it leaves little spare pod capacity. With `maxUnavailable: 1` the PDB served as a safety net: a drain stalled when replacements had no slot. With `minAvailable: 1` and R replicas, the PDB allows R−1 evictions at once, so it almost never blocks a drain.

Goal: find out what actually happens to availability during multi-node drains when the PDB doesn't block, and which fix (raise `minAvailable`, scale up first, spread pods) keeps the service up.

## Scaled model
Same as [plan-max-unavailable.md](plan-max-unavailable.md). Real: 30 pods/node, ~17 nodes. KIND: 4 schedulable workers (6 minus 2 cordoned), `max-pods: 5` per node.
- kindnet and kube-proxy use 2 slots per node, which leaves 3 workload slots per node (12 in total).
- Condition for draining `k` nodes: `(N−k) × slots ≥ replicas (+ surge)`. With N=4 and 3 slots: k=1 gives 9 slots, k=2 gives 6 slots.
- A cordoned node models a removed node (its slots are gone).

## Tooling
- `scripts/test-drain-min-available.sh [replicas] [drains] [mode] [minAvailable]` where mode is `sequential` or `parallel`. `EXTRA_NODE=1` leaves one extra worker schedulable (simulates scaling up first).
- It samples ready replicas every second during the drain, and reports the PDB eviction refusals, the minimum ready count, the seconds below the desired replicas, and the final state. Verdicts: FAIL (drain blocked, or replicas not recovered), WARN (recovered but ready dropped below 50%), PASS.
- `k8s-manifests/pdb-min-available.yaml` holds the PDB; the script applies its own copy with the chosen value. Run `scripts/cleanup.sh` between scenarios. Logs go in `logs/min-available/`.

## Scenarios
| # | replicas | PDB | drain | expected |
|---|----------|-----|-------|----------|
| 1 | 10 | `minAvailable: 1` | 2 sequential | 9 then 6 slots < 10 replicas → Pending pods, but no PDB blocking |
| 2 | 8 | `minAvailable: 1` | 2 sequential | drain #1 PASS, drain #2 leaves 6/8 ready with no blocking |
| 3 | 6 | `minAvailable: 1` | 2 sequential | PASS, PASS (fits exactly) |
| 4 | 10 | `minAvailable: 1` | 2 parallel | pods drop sharply during the concurrent drain, 6/10 ready at the end |
| 5 | 6 | `minAvailable: 1` | 2 parallel | recovers, but ready dips during the drain (WARN possible) |
| 6 | 10 | `minAvailable: 1`, `EXTRA_NODE=1` | 2 sequential | 5 schedulable nodes → 12 and 9 slots left, should recover fully |
| 7 | 10 | `minAvailable: 9` | 2 sequential | behaves like `maxUnavailable: 1`, PDB blocks the second drain instead of letting capacity drop |

## Results so far

### Scenario 1: 10 replicas, `minAvailable: 1`, 2 sequential drains (`scripts/test-drain-min-available.sh 10 2 sequential 1`)
Before the drain: 10/10 Running (worker3: 2, worker4: 3, worker5: 2, worker6: 3). PDB allowed disruptions = **9** (versus 1 with `maxUnavailable: 1`).

**Drain #1 (`test-pdb-worker3`): FAIL (drain exit code 0, but degraded)**
- PDB eviction refusals: **0**. Both pods were evicted immediately.
- Ready replicas dropped to a minimum of 8/10, and stayed below 10 for about 57s (the whole recovery window).
- Final: 9/10 ready, 1 Pending (`0/7 nodes are available: ... 3 Too many pods, 3 node(s) were unschedulable`). PDB still allowed 8.

**Drain #2 (`test-pdb-worker4`): FAIL (drain exit code 0, but severely degraded)**
- PDB eviction refusals: **0**. The drain was not blocked, even though the previous Pending pod was never resolved.
- Ready replicas dropped to 6/10 and stayed there.
- Final: **6/10 ready, 4 Pending**, worker5 and worker6 full (3 each), PDB still allowed 5.

Conclusions:
1. **With `minAvailable: 1` the PDB gave no protection against running out of slots.** Under `maxUnavailable: 1`, the same scenario blocked drain #2 with 9/10 ready. Here the drain went ahead and left the service at 60% capacity.
2. **The drain still exits 0.** Without checking ready replicas afterwards, this looks like a successful maintenance.
3. **Failure is silent and gets worse with each drain.** Each node drained without capacity for the replacements permanently removes more pods from service.

### Not run yet
The remaining scenarios (2–7) were not run. The first attempt to run them as a background batch was interrupted, so there are no results for them yet. The predictions in the scenarios table are expectations from the capacity model and the scenario 1 result, not measurements.

## Verification checklist
- `kubectl get pdb nginx` shows `MIN AVAILABLE 1` and `ALLOWED DISRUPTIONS = replicas − 1` before the drain.
- Scenario 1: both drains exit 0 with no `Cannot evict pod` lines, and final ready counts are 9/10 then 6/10.
- Scenarios 4–5 (parallel): the minimum ready count during the drain is lower than in the sequential equivalents.
- Scenario 6: all replicas recover after both drains, showing that scaling up first removes the failure.
- Scenario 7: drain #2 is blocked by the PDB again, restoring the safety net.
- Run `scripts/cleanup.sh` between scenarios.
