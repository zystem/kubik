import std/[json, strutils, tables, uri]
import unittest2
import kubik/[usage, floorstore, ringprom]

# ---- a stand-in for the Prometheus API: answers by a part of the query text ----

var
  asked: seq[string]          ## "path | decoded query"
  answers: seq[(string, (int, string))]   ## a part of the query -> reply

proc ask(path: string): Reply {.gcsafe.} =
  {.cast(gcsafe).}:
    let u = parseUri(path)
    var query = ""
    for k, v in decodeQuery(u.query):
      if k == "query": query = v
    asked.add u.path & " | " & query
    for (part, reply) in answers:
      if part in query: return reply
    return (200, """{"status":"success","data":{"resultType":"vector","result":[]}}""")

proc reset() =
  asked.setLen(0)
  answers.setLen(0)

proc on(part: string, body: string, code = 200) = answers.add (part, (code, body))

proc vec(items: varargs[(JsonNode, string)]): string =
  var arr = newJArray()
  for (labels, v) in items:
    arr.add %*{"metric": labels, "value": [1765000000, v]}
  $(%*{"status": "success", "data": {"resultType": "vector", "result": arr}})

proc ser(labels: JsonNode, pts: openArray[(int, string)]): JsonNode =
  var vals = newJArray()
  for (t, v) in pts: vals.add %*[t, v]
  %*{"metric": labels, "values": vals}

proc mat(items: varargs[JsonNode]): string =
  var arr = newJArray()
  for it in items: arr.add it
  $(%*{"status": "success", "data": {"resultType": "matrix", "result": arr}})

proc L(ns, pod: string, container = ""): JsonNode =
  result = %*{"namespace": ns, "pod": pod}
  if container.len > 0: result["container"] = %container

let cfg = defaultConfig(fPrometheus)
let fetch: Fetch = ask

suite "signals":
  setup: reset()

  test "what the agent collects":
    on "ringstore_info", vec((%*{"version": "0.3.0"}, "1"))
    on "ringstore_signal_enabled", vec((%*{"signal": "crate"}, "1"), (%*{"signal": "events"}, "1"),
                                       (%*{"signal": "psi"}, "0"), (%*{"signal": "future"}, "1"))
    let s = readSignals(fetch, cfg)
    check s.present
    check s.version == "0.3.0"
    check s.enabled == {sgCrate, sgEvents}
    check s.known == {sgCrate, sgEvents, sgPsi}     # a signal that is off is known, not enabled

  test "no ringstore_info: nothing of ringstore reaches this server":
    let s = readSignals(fetch, cfg)
    check not s.present
    check s.enabled == {}
    check asked.len == 1                            # it did not go on to ask the signals

suite "now":
  setup: reset()

  test "CPU is the sum of containers (max over replicas), memory is the pod's cgroup; a missing number is not a zero":
    on "sum by (namespace,pod)", vec((L("app", "a"), "1.5"), (L("app", "c"), "0.2"))
    on "ringstore_pod_memory_working_set_bytes", vec((L("app", "a"), "1000"), (L("app", "b"), "2000"))
    let u = newRingPromSource(fetch, cfg)
    check u.name == "prometheus+ringstore"
    let now = u.now()
    check now.len == 3
    check now[0].id == PodRef(ns: "app", pod: "a")
    check now[0].cpu == 1.5 and now[0].hasCpu and now[0].mem == 1000 and now[0].hasMem
    check now[1].id.pod == "b" and not now[1].hasCpu and now[1].hasMem      # no CPU line: unknown
    check now[2].id.pod == "c" and now[2].hasCpu and not now[2].hasMem
    check "sum by (namespace,pod)(max by (namespace,pod,container)(ringstore_container_cpu_cores" in asked[0]

  test "NaN, Inf and a series with no pod are skipped":
    on "sum by (namespace,pod)", vec((L("app", "a"), "NaN"), (L("app", "b"), "+Inf"), (L("app", ""), "1"),
                                     (L("app", "d"), "0.5"))
    let now = newRingPromSource(fetch, cfg).now()
    check now.len == 1
    check now[0].id.pod == "d"

  test "an error of the server is a SourceError":
    on "ringstore", "boom", 500
    expect SourceError: discard newRingPromSource(fetch, cfg).now()
    reset()
    on "ringstore", "<html>"
    expect SourceError: discard newRingPromSource(fetch, cfg).now()
    reset()
    on "ringstore", """{"status":"error","errorType":"bad_data","error":"parse error"}"""
    expect SourceError: discard newRingPromSource(fetch, cfg).now()
    reset()
    on "ringstore", mat(ser(L("app", "a"), [(1, "1")]))       # a matrix where a vector is wanted
    expect SourceError: discard newRingPromSource(fetch, cfg).now()
    let raising: Fetch = proc (p: string): Reply {.gcsafe.} = raise newException(IOError, "no route")
    expect SourceError: discard newRingPromSource(raising, cfg).now()

  test "VictoriaMetrics: the path prefix and the name":
    on "ringstore", vec()
    let v = defaultConfig(fVictoria, "/select/0/prometheus/")
    let u = newRingPromSource(fetch, v)
    check u.name == "victoriametrics+ringstore"
    discard u.now()
    check asked[0].startsWith("/select/0/prometheus/api/v1/query | ")

suite "history":
  setup: reset()

  test "a pod: the CPU of the containers summed, the exact pods only":
    on "namespace=~", mat(ser(L("app", "a"), [(100, "1"), (110, "NaN"), (120, "2")]),
                          ser(L("other", "a"), [(100, "9")]),              # same name, other namespace
                          ser(L("app", "empty"), []))
    let u = newRingPromSource(fetch, cfg)
    let h = u.history(HistoryQuery(metric: mCpu, pods: @[PodRef(ns: "app", pod: "a"),
                                                         PodRef(ns: "app", pod: "empty")],
                                   fromT: 100, toT: 200, step: 10))
    check h.len == 1
    check h[0].id == PodRef(ns: "app", pod: "a")
    check h[0].points == @[(t: 100'i64, v: 1.0), (t: 120'i64, v: 2.0)]
    check asked.len == 1
    check "/api/v1/query_range | sum by (namespace,pod)(max by (namespace,pod,container)(ringstore_container_cpu_cores{namespace=~\"app\",pod=~\"a|empty\"}))" == asked[0]

  test "a container: its own series, with the container in the id":
    on "ringstore_container_memory_working_set_bytes", mat(ser(L("app", "a", "main"), [(100, "500")]),
                                                           ser(L("app", "a", "side"), [(100, "7")]))
    let h = newRingPromSource(fetch, cfg).history(
      HistoryQuery(metric: mMem, pods: @[PodRef(ns: "app", pod: "a", container: "main")],
                   fromT: 100, toT: 200, step: 10))
    check h.len == 1
    check h[0].id.container == "main"
    check "container=~\"main\"" in asked[0]

  test "pods and containers in one request make two queries":
    on "ringstore_pod_memory_working_set_bytes", mat(ser(L("app", "a"), [(100, "1")]))
    on "ringstore_container_memory_working_set_bytes", mat(ser(L("app", "b", "c"), [(100, "2")]))
    let h = newRingPromSource(fetch, cfg).history(
      HistoryQuery(metric: mMem, pods: @[PodRef(ns: "app", pod: "a"),
                                         PodRef(ns: "app", pod: "b", container: "c")],
                   fromT: 100, toT: 200, step: 0))
    check asked.len == 2
    check h.len == 2
    check h[0].id.pod == "a" and h[1].id.container == "c"

  test "names with regex characters are quoted":
    on "namespace=~", mat()
    discard newRingPromSource(fetch, cfg).history(
      HistoryQuery(metric: mMem, pods: @[PodRef(ns: "a.b", pod: "x(1)")], fromT: 1, toT: 2, step: 1))
    check "namespace=~\"a\\\\.b\"" in asked[0]
    check "pod=~\"x\\\\(1\\\\)\"" in asked[0]

suite "numbers for the recommendations":
  setup: reset()

  test "peaks come from the _max series over the window":
    on "ringstore_container_memory_working_set_bytes_max", vec(
      (L("shop", "cart-1", "app"), "734003200"), (L("shop", "cart-1", ""), "5"))
    let t = peakMemory(fetch, cfg, 1209600)
    check t.len == 1                                   # a series with no container is not a container
    check t[PodRef(ns: "shop", pod: "cart-1", container: "app")] == 734003200.0
    check "max_over_time(ringstore_container_memory_working_set_bytes_max[1209600s])" in asked[0]
    check "max by (namespace,pod,container)" in asked[0]

  test "CPU peak, quantile and samples":
    on "ringstore_container_cpu_cores_max", vec((L("a", "p", "c"), "3.5"))
    on "quantile_over_time", vec((L("a", "p", "c"), "0.4"))
    on "count_over_time", vec((L("a", "p", "c"), "40000"))
    check peakCpu(fetch, cfg, 86400)[PodRef(ns: "a", pod: "p", container: "c")] == 3.5
    check cpuQuantile(fetch, cfg, 0.95, 86400)[PodRef(ns: "a", pod: "p", container: "c")] == 0.4
    check cpuSamples(fetch, cfg, 86400)[PodRef(ns: "a", pod: "p", container: "c")] == 40000.0
    check "quantile_over_time(0.95,ringstore_container_cpu_cores[86400s])" in asked[1]
    check "count_over_time(ringstore_container_cpu_cores[86400s])" in asked[2]

  test "a bad window or quantile is refused before a query":
    expect SourceError: discard peakMemory(fetch, cfg, 0)
    expect SourceError: discard cpuQuantile(fetch, cfg, 1.5, 100)
    expect SourceError: discard cpuQuantile(fetch, cfg, -0.1, 100)
    check asked.len == 0

suite "terminations":
  setup: reset()

  let oomLabels = %*{"namespace": "shop", "pod": "cart-1", "container": "app", "reason": "OOMKilled",
                     "exit_code": "137", "uid": "u1", "qos": "Burstable"}
  let evLabels = %*{"namespace": "shop", "pod": "cart-2", "reason": "Evicted", "uid": "u2", "node": "n1"}

  test "records are joined by their labels; a line with no timestamp is not a record":
    on "ringstore_container_termination_timestamp_seconds", vec((oomLabels, "1765000100"), (evLabels, "1765000200"))
    on "ringstore_container_termination_first_timestamp_seconds", vec((oomLabels, "1765000050"))
    on "ringstore_container_terminations_count", vec((oomLabels, "3"))
    on "ringstore_container_terminations_missed_count", vec((oomLabels, "1"))
    on "ringstore_container_termination_working_set_bytes", vec((oomLabels, "524288000"))
    on "ringstore_container_termination_memory_limit_bytes", vec((oomLabels, "536870912"))
    on "ringstore_container_restart_count", vec((oomLabels, "7"),
      (%*{"namespace": "x", "pod": "y", "container": "z", "reason": "Error", "exit_code": "1", "uid": "u9"}, "2"))
    let ts = readTerminations(fetch, cfg)
    check ts.len == 2
    check ts[0].uid == "u1"
    check ts[0].container == "app" and ts[0].reason == "OOMKilled" and ts[0].exitCode == 137
    check ts[0].lastAt == 1765000100 and ts[0].firstAt == 1765000050
    check ts[0].count == 3 and ts[0].missed == 1 and ts[0].restartCount == 7
    check ts[0].workingSet == 524288000 and ts[0].memLimit == 536870912 and ts[0].memRequest == 0
    check ts[0].qos == "Burstable" and not ts[0].evicted
    check ts[1].uid == "u2" and ts[1].evicted and ts[1].container == "" and ts[1].node == "n1"

  test "a record goes into the floor once; an eviction sets none":
    on "ringstore_container_termination_timestamp_seconds", vec((oomLabels, "1765000100"), (evLabels, "1765000200"))
    on "ringstore_container_termination_working_set_bytes", vec((oomLabels, "524288000"))
    on "ringstore_container_termination_memory_limit_bytes", vec((oomLabels, "536870912"))
    var doc = newDoc(WorkloadRef(namespace: "shop", kind: "Deployment", name: "cart"))
    let s = Settings()
    var results: seq[ApplyResult]
    for round in 1 .. 2:                                 # the same records read twice
      for t in readTerminations(fetch, cfg):
        results.add applyEvent(doc, t.toOomEvent, s, 1765000300)
    check results == @[arRaised, arIgnored, arStale, arIgnored]
    check doc.containers["app"].floorBytes == withMargin(536870912, s)

  test "no records, or an error of the server":
    check readTerminations(fetch, cfg).len == 0
    reset()
    on "ringstore", "x", 503
    expect SourceError: discard readTerminations(fetch, cfg)

suite "all the numbers of a container":
  setup: reset()

  test "stats, history from the uptime, and the coverage from the samples":
    let c = L("shop", "cart-1", "app")
    on "quantile_over_time", vec((c, "0.3"))
    on "count_over_time", vec((c, "27360"))
    on "cpu_cores_max", vec((c, "0.9"))
    on "working_set_bytes_max", vec((c, "734003200"), (L("shop", "cart-1", "side"), "100"))
    on "time() - ringstore_container_start_time_seconds", vec((c, "864000"))     # 10 days
    on "throttled_periods_ratio", vec((c, "0.12"))
    on "pressure_cpu_waiting_ratio", vec((c, "0.07"))
    let t = containerStats(fetch, cfg, 14 * 86400, 30)
    check t.len == 2
    let s = t[PodRef(ns: "shop", pod: "cart-1", container: "app")]
    check s.hasCpu and s.cpuQuantile == 0.3 and s.cpuPeak == 0.9
    check s.hasMem and s.memPeak == 734003200
    check s.historySeconds == 864000
    check abs(s.coverage - 0.95) < 1e-9                  # 27360 of 864000 / 30 = 28800
    check s.hasThrottle and s.throttleRatio == 0.12 and s.hasPsi and s.psiCpuWaiting == 0.07
    check s.windowSeconds == 14 * 86400
    # a container that has memory only: no CPU is not a zero, and no uptime is no history
    let side = t[PodRef(ns: "shop", pod: "cart-1", container: "side")]
    check side.hasMem and not side.hasCpu and not side.hasThrottle and not side.hasPsi
    check side.historySeconds == 0 and side.coverage == 0.0

  test "the history is capped by the window, the coverage by one":
    let c = L("a", "p", "c")
    on "quantile_over_time", vec((c, "1"))
    on "count_over_time", vec((c, "999999999"))
    on "time() - ringstore_container_start_time_seconds", vec((c, "99999999"))
    let s = containerStats(fetch, cfg, 86400, 30)[PodRef(ns: "a", pod: "p", container: "c")]
    check s.historySeconds == 86400 and s.coverage == 1.0

  test "a bad scrape interval is refused; a server error is a SourceError":
    expect SourceError: discard containerStats(fetch, cfg, 86400, 0)
    on "ringstore", "boom", 500
    expect SourceError: discard containerStats(fetch, cfg, 86400, 30)
