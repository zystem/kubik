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

## Not done

- Reading the numbers into `ContainerInput` (the source, the topology, the floors, the HPA objects, the pod spec for
  runtimes) is not written; this module only decides.
- Trend and period (a leak, a monthly batch) are not looked at: the window is the only view.
- Startup spikes are not separated from the steady part yet (needs the start-time signal in the history).
- The advice about nodes (what is freed where) and the descheduler hints are separate work.
- The numbers of the policy are not validated against real workloads.
