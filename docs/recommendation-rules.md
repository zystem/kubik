# Recommendation rules

Kind: reference. Module: [src/kubik/recommend.nim](../src/kubik/recommend.nim), written 2026-12-14. **Not run on a
real cluster**: the 27 tests use made-up numbers. The module is pure: the caller gathers the numbers from a source of
usage ([ringstore](source-ringstore-prometheus.md)), from the Kubernetes API, and from the
[store of OOM floors](design-oom-floor-store.md). The reasons for the choices are in
[research-recommendations.md](research-recommendations.md).

## What it gives

For each container, four pieces of advice (CPU request, CPU limit, memory request, memory limit). Each has a value, a
verdict and the reasons in plain words:

| Verdict | Meaning |
|---|---|
| `vKeep` | close enough (within the deadband) or nothing to change |
| `vRaise`, `vLower` | the value goes up or down |
| `vSet` | there is none now, and one is recommended |
| `vUnset` | remove it (the CPU limit by the default policy) |
| `vWithheld` | **no number**: the data is too thin, or something else must be decided first; the reasons say what |

`warnings` of a container carry what changes for the pod: its QoS class, a drop of more than 75%, a note about a runtime
(for example a JVM) when the memory limit moves.

## Rules and defaults

All the values are in `Policy`; none is read from a file yet.

| Rule | Default |
|---|---|
| CPU request | the p95 of the CPU (the caller reads the quantile) times 1.1, in steps of 10m, at least 10m |
| CPU limit | **none**: a limit that is set is recommended to be removed (a limit gives predictability, not less throttling). Policy `clKeep` keeps it and raises it to the peak times 1.1 when more than 5% of the periods are throttled; it is never below the request |
| Memory request | the largest working set of the window times 1.15, in MiB, at least 32 MiB, **never below the OOM floor** |
| Memory limit | equal to the request (policy `mlEqualRequest`); policy `mlKeep` raises it only when the request would pass it |
| A change smaller than | 10% of the current value is `vKeep` |
| History needed | at least 7 days of data, and at least 80% of the samples of the window seen; else **no number** |
| A lowering for a container that restarted | 5 or more times in the window: **withheld** (a crash loop shows a use that is too low); a raise is still allowed |
| An HPA on the resource | the request is **withheld**: a new request moves the HPA's scaling point |
| The store of floors cannot be read | no memory request below the current one, and no raise from a floor that was not read |
| Thin data, but a known OOM floor above the request | a raise to the floor (an OOM is a fact that needs no history) |
| Waiting for CPU (PSI) above 0.05 s per second | said next to the CPU request: the node is busy and an honest request matters |

## Where the numbers come from (the collector)

[src/kubik/collect.nim](../src/kubik/collect.nim), 2026-12-14. Pure: the caller reads the sources and passes them in.

| Input of the engine | Source |
|---|---|
| Requests and limits of each container, restarts, sidecars, runtime notes (JVM, Go: from the names of the environment variables only) | the pod spec and status ([topology.nim](../src/kubik/topology.nim)) |
| An HPA on CPU or memory | `autoscaling/v2` HorizontalPodAutoscalers, matched to the pod's workload; **if they cannot be listed the CPU request is withheld** and a note says so |
| CPU quantile and peak, memory peak, throttling, PSI, history, coverage | `ContainerStats` of a source; today `ringprom.containerStats` (Prometheus or VictoriaMetrics over the ringstore agent). The history of an instance is its uptime from `start_time_seconds`; the coverage is the scrape samples seen over those the history should hold |
| The OOM floor | the store of floors ([design-oom-floor-store.md](design-oom-floor-store.md)); an entry that cannot be read makes **that workload's** floor unreadable; a failed listing makes all of them unreadable |

The unit is a **container of a workload**, not a pod. Replicas are merged: the one with the longest history speaks
(requests, limits, coverage, history); the quantile, peaks, throttling and PSI are the largest; restarts the largest.
Static pods and pods that do not run are left out. The containers of one workload are judged together so the pod's QoS
class is right.

## On the screen

[src/kubik/recoload.nim](../src/kubik/recoload.nim) (the whole read path), [src/kubik/recoview.nim](../src/kubik/recoview.nim)
(the table), 2026-12-14. Read only: **nothing is written to the cluster** (the store of floors is given a `Send` that
refuses every method but GET).

- `kubik --prom=NAMESPACE/SERVICE:PORT[/PATH]` names a Prometheus or VictoriaMetrics that scrapes the ringstore agent;
  it is reached through the API server's service proxy. `--window=DAYS` (14), `--scrape=SECONDS` (30),
  `--state-namespace=NAME` (`kubik-system`).
- In the screen, `v` switches between the nodes and the recommendations; `j`/`k` move, `n`/`p` page, `r` reloads (the read
  blocks the screen while the queries run). `--plain --recommend` prints the table and the reasons of every row.
- A row is a container of a workload: `current > recommended` and a mark (`^` raise, `v` lower, `+` set, `x` remove,
  `=` keep, `?` no number). Raises come first, then lowerings.
- **No agent, no numbers.** Without `ringstore_info` on the server the view says so and shows nothing else. An OOM in the
  window raises the floor **in memory** for the advice and is counted as "not saved"; terminations of pods that no
  longer exist are counted, not assigned by name. With `--save-floors` the raised floors are also written to ConfigMaps in `--state-namespace` (see
  [the design of the store](design-oom-floor-store.md)); without it the note says so. `l` on a container with a floor lowers it
  to the peak measured since the floor was set, after a question (same flag).

## Not done

- The history is per instance (the uptime of a container), not per workload: after a rollout every replica is young, and
  the workload has no number for 7 days. Per-workload history needs the lanes of ringstore (its API source) and is not
  read yet. The stats of the ringstore API source (`ringstore.nim`) are not adapted to `ContainerStats` either.
- Trend and period (a leak, a monthly batch) are not looked at: the window is the only view.
- Startup spikes are not separated from the steady part yet (needs the start-time signal in the history).
- The advice about nodes (what is freed where) and the descheduler hints are separate work.
- The numbers of the policy are not validated against real workloads.
