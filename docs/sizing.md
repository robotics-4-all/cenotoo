# Resource Sizing & Profiles

Every manifest in `deploy/k8s/` ships with requests sized for a **standard**
32 GB host. Smaller hosts need the `small` profile, otherwise the Flink
JobManager and TaskManagers never schedule and
`11-deploy-flink-jobs.sh` fails with `not ready within 300s`.

## Profiles

| | `standard` | `small` |
|---|---|---|
| Node floor | 26 GB (32 GB recommended) | 13 GB |
| Kafka ×1 (controller+broker) | 1 / 2Gi req | 500m / 1Gi req |
| Cassandra ×1 | 500m / 2Gi req, heap 1024M | 250m / 1Gi req, heap 512M |
| Flink JobManager | 1 / 2048m | 1 / 1024m |
| Flink TaskManagers | 2 × 2 / 4096m | 1 × 1 / 1536m |
| Monitoring | optional (~2 GB) | not recommended |
| Total memory requests | ~16 GiB | ~7 GiB |

Kafka is one **dual-role node** — a single pod is both KRaft controller and
broker — with replication factor 1, in both profiles; the profile only changes
its memory. Three controllers plus two brokers cost ~7 GiB of requests on their
own, which is what made a 13 GB host unusable. Broker redundancy is the price
of fitting Cassandra, Flink and the consumers next to it. Roles are immutable
per `KafkaNodePool`, so scaling up means a new pool with the replication
factors raised to match — see the comment block in
`deploy/k8s/02-kafka/kafka-cluster.yaml`.

`small` costs you: one TaskManager instead of two (4 slots, no TM redundancy),
smaller JVM heaps, and less page cache for Kafka/Cassandra.

## How the profile is applied

Manifests stay profile-agnostic. `scripts/lib/profile.sh` resolves the active
profile and patches the live resources:

| Hook | Where |
|---|---|
| `CENOTOO_PROFILE` env | highest precedence |
| `PROFILE=` in `.install.conf` | grepped, never sourced (it holds secrets) |
| `standard` | default |

`cenotoo_profile_apply` is called by `07-deploy-cenotoo.sh` (after the Kafka,
Cassandra and Flink applies) and by `11-deploy-flink-jobs.sh` (after the Flink
apply). Because it runs before the pods wait loops, a fresh install applies the
profile with no extra restarts.

## Installer behaviour

`install.sh` selects a profile from physical RAM and persists it:

- below 11 GB — hard fail with the required sizes
- 11-26 GB — `small`, monitoring defaults to *no*
- 26 GB and above — `standard`

`--profile small|standard` overrides the detection and is remembered in
`.install.conf` for `--resume`.

## Applying to a running cluster

```bash
sudo ./scripts/apply-profile.sh --check              # report only
sudo ./scripts/apply-profile.sh --profile small      # shrink
sudo ./scripts/apply-profile.sh --profile standard   # restore
sudo ./scripts/apply-profile.sh --profile small --dry-run
```

### Existing 3-controller + 2-broker clusters

A profile only resizes pods; it cannot change the topology. A cluster deployed
with the old 3 controllers + 2 brokers is rebuilt with:

```bash
sudo ./scripts/rightsize-kafka.sh --check   # print current topology + plan
sudo ./scripts/rightsize-kafka.sh           # rebuild (asks for confirmation)
```

It deletes the Kafka CR, the old node pools and their PVCs, applies the current
manifest, then verifies Ready, `controller+broker` roles, RF 1 on a fresh topic
and on `__consumer_offsets`, and a produce/consume round-trip. Kafka topic data
and consumer-group offsets are lost; Cassandra, Postgres, the API and the
bridges are untouched and consumers reconnect on their own.

Pods are recreated to pick up new requests, there is no in-place resize:

- **Kafka** — single pod, so it restarts once. Writes resume when it is Ready
  again (~1 min); there is no second broker to keep serving in the meantime.
- **Cassandra** — single replica, fully restarts, ~2-3 min including the
  60 s readiness delay.
- **Flink** — JobManager and TaskManagers are recreated by the operator.

Apply Kafka and Cassandra before Flink: the JobManager only schedules once the
other pods have given memory back.

## Verifying

```bash
kubectl describe node | sed -n '/Allocated resources/,/Events/p'
kubectl get pods -n cenotoo -o wide | grep -Ev 'Running|Completed'
```

`apply-profile.sh` and `install.sh` print the same comparison
(`allocatable` / `requested` / `Flink pending`) via
`cenotoo_profile_check_fit`. TaskManagers are only created when a Flink job is
submitted (session cluster), so the check counts them as pending until then.

## Why the profile is folded in before apply

`11-deploy-flink-jobs.sh` renders the `FlinkDeployment` with the profile already
applied (`kubectl patch --local -f ... -o yaml`) and applies that, instead of
applying the manifest and patching the live CR afterwards. Patching after the
apply makes the operator reconcile the same resource twice
(`standard -> small`), and each reconcile scales the JobManager Deployment to
zero and deletes it. The second cycle can consume the operator's full ~297 s
deletion timeout, during which no JobManager pod exists at all — the deploy then
fails with "no resources found" even though the node has memory to spare.

When the local render is unavailable (an old kubectl that cannot patch a custom
resource offline) the script falls back to apply-then-patch and says so.

The script also waits on the operator's own verdict
(`status.jobManagerDeploymentStatus == READY`) instead of on pods: a selector
with zero matches and a terminating predecessor both make `kubectl wait` report
the wrong thing. On failure it prints the JobManager pods and *their* events; it
never greps namespace-wide events, where stale `FailedScheduling` warnings from
earlier attempts survive and get misattributed to the current pod.

## Choosing a profile automatically

`install.sh` picks a profile from total RAM (`>= 26 GB` standard, else small).
`apply-profile.sh` with no `--profile`, no `CENOTOO_PROFILE`/`PROFILE` and no
`PROFILE=` line in `.install.conf` now reads the node's allocatable memory and
picks the same way, so `--check` cannot recommend a profile the host cannot run.

## Why not swap

Kubernetes schedules against physical memory only. Adding swap does not clear
`FailedScheduling: Insufficient memory`, kubelet refuses to start with swap
unless `fail-swap-on=false` (unsupported by k3s), and JVM workloads on swap
lose latency for nothing. Swap protects the host from OOM-killing k3s; it does
not add schedulable capacity.
