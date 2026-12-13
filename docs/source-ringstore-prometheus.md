# The Prometheus and VictoriaMetrics source

Kind: reference. Module: [src/kubik/ringprom.nim](../src/kubik/ringprom.nim). Written on 2026-12-14 from the table that
the ringstore project sent (its `docs/agent-mode.md`, not yet released). **Nothing here was run against a real
server or a real ringstore agent**; the tests use canned answers of the Prometheus HTTP API.

## When it is used

Only when **ringstore runs as an agent and exposes its metrics** to the Prometheus or VictoriaMetrics server that
kubik asks. The server alone does not hold the CPU in cores, the throttling ratio, PSI, the container start time or the
terminations; a source that reads the kubelet's own series would give silent wrong or empty answers for the
recommendations. kubik reads the `ringstore_*` names below and nothing else from the server.

`readSignals` asks `ringstore_info` and `ringstore_signal_enabled`. No `ringstore_info` means that no agent exposes to
this server: kubik says so and shows no numbers it cannot get. A signal that is off has no series; that is "no data",
never a zero (`hasCpu = false`).

## The names (all gauges; no value is no line; no sample timestamps)

Labels of a container series: `node, namespace, pod, container`. Several replicas of ringstore expose the same series,
so every query takes `max by (...)`, never `sum` over replicas.

| Metric | Source series of ringstore | Used for |
|---|---|---|
| `ringstore_container_cpu_cores` | `crate` | CPU now and its history; the p95 (of scrape samples) |
| `ringstore_container_cpu_cores_max` | `crate`, maximum in the expose window (60 s) | the CPU peak |
| `ringstore_container_memory_working_set_bytes` | `cmem` | memory of a container |
| `ringstore_container_memory_working_set_bytes_max` | `cmem`, window maximum | the memory peak |
| `ringstore_pod_memory_working_set_bytes` | `pmem` (labels `node, namespace, pod`) | memory of a pod |
| `ringstore_info{version}`, `ringstore_signal_enabled{signal}` | | what the agent collects |
| `..._memory_rss_bytes`, `..._memory_cache_bytes`, `..._memory_limit_hits_per_second`, `..._cpu_throttled_*_ratio`, `..._start_time_seconds`, `..._pressure_*_ratio`, `..._fs_*_bytes_per_second`, `ringstore_node_*` | | in the table; **not read yet** by kubik |

Terminations (the log `events` of ringstore), exposed for its expose window (7 days by default). Labels of a container
record: `namespace, pod, container, reason, exit_code, uid, qos`. Evictions have `namespace, pod, uid, node, reason`
and no `container`. They are gauges, not counters: no `rate()`.

`ringstore_container_termination_timestamp_seconds` (last), `..._termination_first_timestamp_seconds`,
`..._terminations_count`, `..._terminations_missed_count`, `..._termination_working_set_bytes`,
`..._termination_memory_limit_bytes`, `..._termination_memory_request_bytes` (no line when none),
`..._restart_count`.

## What the module gives

| Function | Answer |
|---|---|
| `newRingPromSource` | the `Usage` contract: `now` (CPU of a pod = the sum of its containers; memory = the pod's cgroup) and `history` (`query_range`; a request with `container` set reads that container) |
| `readSignals` | `present`, `version`, `enabled`, `known` |
| `peakMemory`, `peakCpu` | the largest value of each container over a window, from the `_max` series (`max_over_time`); a container that has ended stays while the server keeps its samples |
| `cpuQuantile` | a quantile of the CPU samples of the scrapes; **not** of every 10 s slot of ringstore |
| `cpuSamples` | how many scrape samples a container has in a window; the coverage is this over `window / scrape interval` |
| `readTerminations`, `toOomEvent` | the records the agent still exposes, ready for `floorstore.applyEvent` (applied once by uid and time; an eviction sets no floor) |

## Limits

- The scrape interval must be at most the expose window (60 s), or peaks are lost. kubik cannot see the interval.
- The events are as old as the expose window plus what the agent's small volume kept. kubik must read them at least
  once in that time; the floors are in its ConfigMaps ([design-oom-floor-store.md](design-oom-floor-store.md)).
- Ringstore changes the names only by a message to the kubik session; this page and the tests change with it.
