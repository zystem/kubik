# Architecture

Kind: explanation. Written 2026-12-17 from the modules in `src/kubik/`; it describes the code as it is, not a plan.

## The idea

Kubik is one program (`src/kubik.nim`) that reads the cluster on a timer, turns the numbers into rows of cells (strips),
and draws them in the terminal, or prints one frame as text (`--plain`). It writes in two cases only, both switched on by
a flag and, for an eviction, confirmed by a key.

## The parts

| Part | Modules | Does |
|---|---|---|
| Transport | `fetch`, the `kubeclient` package | HTTPS (TLS 1.2/1.3 by BearSSL) to the API server with a token, a client certificate or a kubeconfig; certificates are verified, there is no option to skip it |
| Topology | `topology` | nodes, pods, owners, PodDisruptionBudgets, read in pages (at most 1000) |
| Usage | `metricsk8s` (metrics.k8s.io), `ringprom` and `ringstore`, `ringevents` (Prometheus or VictoriaMetrics, terminations) | the CPU and memory of each pod, and its history |
| Reading JSON | `jsonsafe` | one reader for every answer (yyjson), with limits on depth and on the length of a number; the std `parseJson` is not used |
| View | `strips`, `view`, `recoview`, `hintview` | cells, strips, the screen and the plain text |
| Recommendations | `recommend`, `recoload`, `collect` | requests and limits from the history, with the reasons |
| OOM floors | `floorstore` (the rules and the document), `floorclient` (ConfigMaps), `floorlower` | the lowest memory that survived; kept in ConfigMaps of `--state-namespace` |
| Hints | `hints` | pods that the descheduler could move, with cautions |
| Eviction | `evict` | one pod, a `policy/v1` Eviction with the uid as precondition, after a key |

## Data flow of one frame

1. Read the topology and the usage (and the history with `--prom`).
2. Build the node views and, if asked, the hints and the recommendations (pure functions of what was read).
3. Draw. The screen reads keys; `h` hints, `e` evict (asks first), the lowering of a floor asks first too.
4. Wait `--refresh` seconds (default 15, at least 2) and start again.

A read that fails shows the error on the status line and the next frame tries again. Nothing is kept on disk.

## What is checked, and how

Tests in `tests/` (JUnit XML), fuzz targets for every parser of untrusted input in `fuzz/`
([docs/fuzzing.md](fuzzing.md)), the weekly OpenSSF Scorecard ([docs/scorecard.md](scorecard.md)). Not shown here: a
diagram of every message; the interfaces are listed in [connecting.md](connecting.md) and in the reference pages.
