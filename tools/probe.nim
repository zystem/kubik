import std/[algorithm, os, sequtils, strutils, times]
## with the most CPU and the history of the first one. A check by hand, not a test.
##   probe <proxy base, e.g. http://127.0.0.1:8001> <path to the server's proxy> [vm|prom]
##   probe <proxy base> metrics        the metrics.k8s.io API (metrics-server or ringstore)
import std/[algorithm, os, strutils, times]
import kubeclient/config
import kubik/[usage, promql, fetch, metricsk8s, topology]

let args = commandLineParams()
if args.len < 2:
  quit "usage: probe <apiBase> <basePath> [vm|prom]"
if args[1] == "topology":
  let t = readTopology(viaKubeApi(devConfig(args[0])))
  echo t.nodes.len, " nodes, ", t.pods.len, " pods"
  for n in t.nodes:
    var onNode, reqCpu, reqMem = 0.0
    for p in t.pods:
      if p.node == n.name: onNode += 1; reqCpu += p.cpuReq; reqMem += p.memReq
    echo "  ", n.name, " ready=", n.ready, " cpu ", n.cpu, " mem ", int(n.mem) div 1048576, " MiB, ",
         int(onNode), " pods, requests ", formatFloat(reqCpu, ffDecimal, 2), " cpu ", int(reqMem) div 1048576, " MiB, taints ", n.taints.len
  var owners: seq[string]
  for p in t.pods: owners.add p.ownerKind
  owners.sort()
  echo "owners: ", owners.deduplicate(isSorted = true).mapIt(it & " " & $owners.count(it)).join(", ")
  quit 0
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
