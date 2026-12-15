# Plan: Reproduce PDB-blocked drain under IP/pod-slot scarcity in KIND

## Context
Azure CNI assigns 1 IP per pod and pre-reserves max-pods+1 (31) IPs per node, so IP use = nodes × 31 (17 nodes ≈ 527 IPs; a /22 caps at 30 nodes). Scale-down is the only way to free IPs, and it leaves little spare pod capacity. A drain then stalls: evicted pods have nowhere to land, replacements stay Pending, the PDB counts them as unavailable, and further evictions are blocked. The current workaround is cordon, rollout restart, then evict.

Goal: reproduce this at minimum scale in KIND, then find the PDB, replica and capacity combination where drains work without the workaround.

## Scaled model
Real: 30 pods/node, ~17 nodes. KIND: 4 schedulable workers (6 minus 2 cordoned), `max-pods: 5` per node.
- kindnet and kube-proxy use 2 slots per node, which leaves 3 workload slots per node (12 in total).
- Condition for draining one node: `(N-1) × slots ≥ replicas (+ surge)`. With N=4 and 3 slots, the 3 remaining nodes hold 9 slots.

- A cordoned node models a removed node (its slots are gone). In real Azure, cordoning doesn't free IPs, but it does model the capacity loss.

## Tooling
- `scripts/test-drain-max-unavailable.sh [replicas] [drains]` applies `k8s-manifests/deployment.yaml`, `k8s-manifests/service.yaml` and `k8s-manifests/pdb-max-unavailable.yaml`, then drains sequentially.
- Run `scripts/cleanup.sh` between scenarios. The `minAvailable: 1` follow-up is in [plan-min-available.md](plan-min-available.md).

## Scenarios
| # | replicas | PDB | expected |
|---|----------|-----|----------|
| A (reproduce) | 10 | `maxUnavailable: 1` | 9 slots < 10 replicas → 1 pod Pending, PDB stuck at 0 allowed disruptions |
| B (balanced) | 8 | `maxUnavailable: 1` | 9 ≥ 8 → drain completes, 1 spare slot |
| C (too strict) | 8 | `minAvailable: 8` | drain never allowed (PDB = replicas is a trap) |
| D (rollout) | 8–9 | n/a | check that `maxSurge: 1` / `maxUnavailable: 0` still fits in the spare slot |

Rule of thumb: spare slots after losing the drained node ≥ 1 (for surge), and PDB allowed disruptions ≥ 1.

## Results so far

### Scenario A: 10 replicas, `maxUnavailable: 1`, drain of `test-pdb-worker3` (worker, worker2 cordoned)
Before the drain: 10/10 Running (worker3: 2, worker4: 3, worker5: 2, worker6: 3), PDB allowed disruptions = 1.

During the drain:
- The first eviction succeeded.
- The second eviction was refused twice (`Cannot evict pod as it would violate the pod's disruption budget`) while the first replacement was starting. It then succeeded. This is normal transient behavior.

After the drain:
- `kubectl drain` exited 0 and printed `node/test-pdb-worker3 drained`.
- Only 9 of 10 pods were Running, and 1 replacement was Pending.
- Scheduler event: `0/7 nodes are available: 1 node(s) had untolerated taint(s), 3 Too many pods, 3 node(s) were unschedulable`.
- PDB: `ALLOWED DISRUPTIONS = 0`.

Conclusions:
1. **The reproduction worked.** 3 remaining nodes × 3 slots = 9 slots for 10 replicas, so one pod can never be scheduled.
2. **A drain exit code of 0 does not mean success.** `kubectl drain` only waits for evictions, not for replacements to become Ready. This hides the problem until the next maintenance.
3. **The PDB is stuck.** The Pending pod uses up the 1 allowed disruption, so any further drain blocks until capacity is added. This is the situation the cordon, restart and evict workaround addresses.

This run used the original version of `test-drain-max-unavailable.sh` (then named `test-drain.sh`) (single drain, no recovery check). The script has since been updated to wait for recovery, give a PASS/WARN/FAIL verdict per drain, and drain sequentially.

### Scenario A (rerun with the updated script): 10 replicas, `maxUnavailable: 1`, two sequential drains (`scripts/test-drain-max-unavailable.sh 10`)
Before the drain: 10/10 Running (worker3: 2, worker4: 3, worker5: 2, worker6: 3), PDB allowed disruptions = 1.

**Drain #1 (`test-pdb-worker3`): FAIL (drain exit code 0, but degraded)**
- 3 remaining nodes × 3 slots = 9 slots for 10 replicas.
- `kubectl drain` reported success, but the script's recovery check found 9/10 ready and 1 Pending pod.
- Scheduler event: `0/7 nodes are available: ... 3 Too many pods, 3 node(s) were unschedulable`.
- PDB: `ALLOWED DISRUPTIONS = 0`.

**Drain #2 (`test-pdb-worker4`): FAIL (blocked by the PDB, timed out after 60s)**
- None of the 3 pods on worker4 could be evicted. Every attempt was refused with `Cannot evict pod as it would violate the pod's disruption budget`, because the Pending pod from drain #1 had already used up the budget.
- Final state: 9/10 ready, 1 Pending, nothing moved off worker4, PDB still at 0 allowed disruptions.

Conclusions:
1. **Confirms the original problem.** With 10 replicas the setup is already one pod short after losing one node, and the second maintenance cannot proceed at all. This is the state that currently needs the cordon, restart and evict workaround.
2. **The script now catches what `kubectl drain` hides.** Drain #1 is reported as FAIL even though the command exited 0.
3. **Contrast with scenario B (8 replicas):** drain #1 passes there because 1 slot is spare. The difference between 8 and 10 replicas here is the whole difference between a clean drain and a stuck PDB.

### Scenario B: 8 replicas, `maxUnavailable: 1`, two sequential drains (`scripts/test-drain-max-unavailable.sh 8`, updated script)
Setup: worker and worker2 cordoned, leaving worker3–worker6 (4 nodes × 3 slots = 12 slots) for 8 replicas.

**Drain #1 (`test-pdb-worker3`): PASS**
- 3 nodes × 3 slots = 9 slots for 8 replicas, so 1 spare slot.
- Brief PDB refusals (`Cannot evict pod ...`) while the first replacement started, then both pods were evicted.
- After the drain: 8/8 ready, no Pending pods, PDB allowed disruptions = 1. No manual cordon or restart was needed.

**Drain #2 (`test-pdb-worker4`): FAIL (blocked by the PDB, timed out after 60s)**
- Only worker5 and worker6 remain schedulable: 2 nodes × 3 slots = 6 slots for 8 replicas.
- Two pods were evicted from worker4, but both nodes were already full, so one replacement (`vr9k8`) stayed Pending.
- Scheduler event: `0/7 nodes are available: ... 2 Too many pods, 4 node(s) were unschedulable`.
- The Pending pod used up the 1 allowed disruption (`ALLOWED DISRUPTIONS = 0`), so the last pod on worker4 (`xgvvx`) could not be evicted. `kubectl drain` retried every 5s until the timeout.
- Final state: 6 pods on worker5/worker6, 1 still on worker4, 1 Pending, so 7/8 ready.

Conclusions:
1. **8 replicas survives one drain but not two in a row** without adding capacity. The result matches the model (9 slots ≥ 8, then 6 < 8).
2. **The failure mode is the one seen in Azure.** A drain stalls on the PDB because the replacement pod has no free slot, and only extra capacity (or a cordon, restart and evict workaround) unblocks it.
3. **The updated script now reports this correctly**: PASS for drain #1 and FAIL with the PDB timeout for drain #2.
4. **Sequential-drain rule:** to survive N drains in a row without adding nodes, you need `(schedulable nodes − N) × slots ≥ replicas`. For 4 nodes × 3 slots and 2 drains, that is at most 6 replicas, with no spare slot for surge.

Minor note: the "before drain" listing shows one pod in `Terminating`. That is leftover from the deployment being applied at 10 replicas and then scaled to 8, and does not affect the result.

### Scenario B (6 replicas): `maxUnavailable: 1`, two sequential drains (`scripts/test-drain-max-unavailable.sh 6`)
Before the drain: 6/6 Running (worker3: 2, worker5: 2, worker6: 2), PDB allowed disruptions = 1.

**Drain #1 (`test-pdb-worker3`): PASS**
- 3 nodes × 3 slots = 9 slots for 6 replicas.
- Brief PDB refusals while the first replacement started, then both pods were evicted.
- After the drain: 6/6 ready, PDB allowed disruptions = 1.

**Drain #2 (`test-pdb-worker4`): PASS**
- 2 nodes × 3 slots = 6 slots for 6 replicas.
- Same brief PDB refusals, then both pods on worker4 were evicted and rescheduled onto worker5 and worker6.
- After the drain: 6/6 ready, PDB allowed disruptions = 1. The drain completed with no manual cordon or restart.

Conclusions:
1. **6 replicas is the largest count that survives 2 sequential drains** on this setup (`(4 − 2) × 3 = 6`).
2. **There is no headroom left after drain #2.** worker5 and worker6 each run 3 pods (full), so a third drain, or a rolling update with `maxSurge: 1`, would stall with a Pending pod.
3. **The PDB allows a drain here because the pods fit, not because of the PDB value.** `maxUnavailable: 1` is identical in the 6, 8 and 10 replica runs. Only replicas versus remaining slots changed the outcome.

### Summary of results (4 schedulable workers, 3 workload slots each, `maxUnavailable: 1`)
| Replicas | Drain #1 | Drain #2 | Slots left after drain #1 / #2 |
|----------|----------|----------|--------------------------------|
| 10 | FAIL (9/10 ready, 1 Pending) | FAIL (blocked by PDB) | 9 / 6 |
| 8 | PASS | FAIL (7/8 ready, blocked by PDB) | 9 / 6 |
| 6 | PASS | PASS | 9 / 6 |

### Not yet run
- Scenario C (`minAvailable` equal to replicas) and scenario D (rolling update with surge when slots are tight).
- A third drain at 6 replicas, to confirm it stalls.

## Verification checklist
- `kubectl get nodes -o custom-columns=N:.metadata.name,PODS:.status.allocatable.pods` shows 5 on every worker.
- Scenario A: drain #1 FAIL (9/10 ready, 1 Pending), drain #2 blocked by the PDB.
- Scenario B: drain #1 PASS (8/8 ready, PDB allows ≥ 1) with no manual cordon or restart.
- Run `scripts/cleanup.sh` between scenarios.
