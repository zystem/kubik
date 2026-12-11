## Asks a Prometheus-compatible server (through `kubectl proxy`) for the pods
## with the most CPU and the history of the first one. A check by hand, not a test.
##   probe <proxy base, e.g. http://127.0.0.1:8001> <path to the server's proxy> [vm|prom]
##   probe <proxy base> metrics        the metrics.k8s.io API (metrics-server or ringstore)
import std/[algorithm, os, strutils, times]
import kubeclient/config
import kubik/[usage, promql, fetch, metricsk8s]

let args = commandLineParams()
if args.len < 2:
  quit "usage: probe <apiBase> <basePath> [vm|prom]"
let flavour = if args.len > 2 and args[2] == "prom": fPrometheus else: fVictoria
let src = if args[1] == "metrics": newMetricsApiSource(viaKubeApi(devConfig(args[0])))
          else: newPromSource(viaKubeApi(devConfig(args[0])), defaultConfig(flavour, args[1]))
var u = src.now()
echo src.name, ": ", u.len, " pods"
u.sort(proc (a, b: PodUsage): int = cmp(b.cpu, a.cpu))
for p in u[0 ..< min(5, u.len)]:
  echo "  ", p.id.ns, "/", p.id.pod, "  cpu ", formatFloat(p.cpu, ffDecimal, 3), "  mem ", int(p.mem) div 1048576, " MiB"
if u.len > 0 and src.hasHistory:
  let now = int64(epochTime())
  let h = src.history(HistoryQuery(metric: mCpu, pods: @[u[0].id], fromT: now - 3600, toT: now, step: 60))
  for s in h:
    echo "history of ", s.id.pod, ": ", s.points.len, " points, first ", s.points[0], ", last ", s.points[^1]
