# k8s-pdb-test

A small learning project for understanding pod eviction, PodDisruptionBudgets (PDBs) and node draining in Kubernetes, using a local [KIND](https://kind.sigs.k8s.io/) cluster with a deliberately small per-node pod limit.

## Layout

- `kind/` - KIND cluster configs
- `k8s-manifests/` - example Deployment, Service and PDBs
- `data/` - `services.csv`, the list of dummy workloads used by the larger test
- `scripts/` - cluster setup, drain tests and cleanup
- `logs/` - saved test output
- `plan-*.md` - notes and results for each scenario

## Usage

```sh
scripts/recreate-cluster.sh               # create the KIND cluster
scripts/test-drain-max-unavailable.sh 8   # PDB with maxUnavailable: 1
scripts/test-drain-min-available.sh 10    # PDB with minAvailable: 1
scripts/cleanup.sh                        # reset between scenarios
```
