import std/[json, httpcore, strutils, tables, uri]
import unittest2
import kubik/[usage, topology, floorstore, ringprom, recommend, collect, recoview, recoload]

const
  MiB = 1024'i64 * 1024
  day = 86400
  promBase = "/api/v1/namespaces/vm/services/vm:8428/proxy"

var
  calls: seq[string]
  promAnswers: seq[(string, string)]
  configMaps = """{"items":[],"metadata":{}}"""
  configMapsCode = 200
  promCode = 200

proc vec(items: varargs[(JsonNode, string)]): string =
  var arr = newJArray()
  for (labels, v) in items: arr.add %*{"metric": labels, "value": [1765000000, v]}
  $(%*{"status": "success", "data": {"resultType": "vector", "result": arr}})

proc L(ns, pod, container: string): JsonNode = %*{"namespace": ns, "pod": pod, "container": container}

proc mux(p: string): Reply {.gcsafe.} =
  {.cast(gcsafe).}:
    calls.add p
    let u = parseUri(p)
    if p.startsWith(promBase & "/api/v1/"):
      if promCode != 200: return (promCode, "boom")
      var q = ""
      for k, v in decodeQuery(u.query):
        if k == "query": q = v
      for (part, body) in promAnswers:
        if part in q: return (200, body)
      return (200, """{"status":"success","data":{"resultType":"vector","result":[]}}""")
    if p.startsWith("/api/v1/namespaces/kubik-system/configmaps"): return (configMapsCode, configMaps)
    (404, "")

var
  writes: seq[(string, string, string)]     # method, path, body of what the send saw
  getCm = (404, "")                         # the answer to a GET of one ConfigMap
  postCodes: seq[int]                       # answers to successive POSTs; empty: 201

proc sendMux(m: HttpMethod, p, body: string): Reply {.gcsafe.} =
  {.cast(gcsafe).}:
    writes.add ($m, p, body)
    case m
    of HttpGet: getCm
    of HttpPost:
      if postCodes.len > 0:
        let c = postCodes[0]
        postCodes.delete 0
        (c, """{"message":"x"}""")
      else: (201, """{"metadata":{"resourceVersion":"1"}}""")
    else: (200, """{"metadata":{"resourceVersion":"2"}}""")

proc on(part, body: string) = promAnswers.add (part, body)

proc reset() =
  writes.setLen(0)
  getCm = (404, "")
  postCodes.setLen(0)
  calls.setLen(0)
  promAnswers.setLen(0)
  configMaps = """{"items":[],"metadata":{}}"""
  configMapsCode = 200
  promCode = 200

let
  app = L("shop", "cart-1", "app")
  opts = defaultOptions(PromConfig(basePath: promBase))
  topo = Topology(hpasRead: true, pods: @[
    PodInfo(id: PodRef(ns: "shop", pod: "cart-1"), node: "n1", phase: "Running", ownerKind: "Deployment", ownerName: "cart",
            containers: @[ContainerSpec(name: "app", image: "img", cpuReq: 1.0, memReq: float(1024 * MiB), memLim: float(1024 * MiB))])])

proc healthy() =
  on "ringstore_info", vec((%*{"version": "0.3.1"}, "1"))
  on "ringstore_signal_enabled", vec((%*{"signal": "crate"}, "1"))
  on "quantile_over_time", vec((app, "0.3"))
  on "count_over_time", vec((app, "36000"))
  on "cpu_cores_max", vec((app, "0.9"))
  on "working_set_bytes_max", vec((app, "629145600"))          # 600 MiB
  on "time() - ringstore_container_start_time_seconds", vec((app, "864000"))   # 10 days

suite "the whole path":
  setup: reset()

  test "stats, floors and the engine give a recommendation with its reasons":
    healthy()
    let r = loadRecommendations(mux, topo, opts, 1765000000)
    check r.error == ""
    check r.recs.len == 1 and r.collected.items.len == 1
    let a = r.recs[0]
    check a.cpuReq.verdict == vLower and abs(a.cpuReq.value - 0.33) < 1e-9
    check a.memReq.verdict == vLower
    check a.memReq.value >= float(690 * MiB) and a.memReq.value <= float(691 * MiB)
    check a.cpuLim.verdict == vKeep                         # no limit, as the policy says
    let rows = recoRows(r.collected, r.recs)
    check rows.len == 1 and rows[0].workload == "shop/Deployment/cart"

  test "an OOM in the window raises the floor in memory, once, and says it is not saved":
    healthy()
    let t = %*{"namespace": "shop", "pod": "cart-1", "container": "app", "reason": "OOMKilled", "exit_code": "137", "uid": "u1", "qos": "Burstable"}
    on "termination_timestamp_seconds", vec((t, "1764999000"))
    on "termination_memory_limit_bytes", vec((t, "536870912"))
    on "termination_working_set_bytes", vec((t, "524288000"))
    let r = loadRecommendations(mux, topo, opts, 1765000000)
    check r.unsaved == 1
    check r.collected.items[0].input.floor == withMargin(536870912, Settings())
    check r.recs[0].memReq.value >= float(withMargin(536870912, Settings()))
    var said = false
    for n in r.notes:
      if "not saved" in n: said = true
    check said
    for c in calls: check not c.contains("PUT") and not c.contains("POST")     # only reads were made

  test "a stored floor is respected; the same event is not counted again":
    healthy()
    var d = newDoc(WorkloadRef(namespace: "shop", kind: "Deployment", name: "cart"))
    discard applyEvent(d, OomEvent(kind: "terminated", reason: "OOMKilled", container: "app", uid: "u1", lastAt: 1764999000,
                                   memLimit: 900 * MiB, workingSet: 800 * MiB), Settings(margin: 1.0, marginMinBytes: 0), 1764999100)
    let name = configMapName(WorkloadRef(namespace: "shop", kind: "Deployment", name: "cart"))
    configMaps = $(%*{"items": [{"metadata": {"name": name, "resourceVersion": "5"}, "data": {"floor.json": encode(d)}}], "metadata": {}})
    let t = %*{"namespace": "shop", "pod": "cart-1", "container": "app", "reason": "OOMKilled", "exit_code": "137", "uid": "u1", "qos": "Burstable"}
    on "termination_timestamp_seconds", vec((t, "1764999000"))
    on "termination_memory_limit_bytes", vec((t, "900") )
    let r = loadRecommendations(mux, topo, opts, 1765000000)
    check r.unsaved == 0                                     # already in the store: stale
    check r.collected.items[0].input.floor == 900 * MiB
    check r.recs[0].memReq.value >= float(900 * MiB)

  test "terminations of pods that are gone are counted, never guessed":
    healthy()
    let t = %*{"namespace": "shop", "pod": "cart-9-gone", "container": "app", "reason": "OOMKilled", "exit_code": "137", "uid": "u9", "qos": "Burstable"}
    on "termination_timestamp_seconds", vec((t, "1764999000"))
    on "termination_memory_limit_bytes", vec((t, "536870912"))
    let r = loadRecommendations(mux, topo, opts, 1765000000)
    check r.unsaved == 0
    var said = false
    for n in r.notes:
      if "1 termination(s) of pods that no longer exist" in n: said = true
    check said

  test "an unreadable store of floors: no lowering of memory, and a note":
    healthy()
    configMapsCode = 403
    let r = loadRecommendations(mux, topo, opts, 1765000000)
    check r.error == ""
    check r.recs[0].memReq.value == float(1024 * MiB)
    check r.recs[0].memReq.verdict == vKeep
    var said = false
    for n in r.notes:
      if "store of OOM floors could not be read" in n: said = true
    check said

proc oom() =
  healthy()
  let t = %*{"namespace": "shop", "pod": "cart-1", "container": "app", "reason": "OOMKilled", "exit_code": "137", "uid": "u1", "qos": "Burstable"}
  on "termination_timestamp_seconds", vec((t, "1764999000"))
  on "termination_memory_limit_bytes", vec((t, "536870912"))
  on "termination_working_set_bytes", vec((t, "524288000"))

proc said(r: RecoResult, part: string): bool =
  for n in r.notes:
    if part in n: return true

suite "saving the floors":
  setup: reset()

  test "a raised floor is created in the ConfigMap, once, with the event inside":
    oom()
    var o = opts
    o.send = sendMux
    let r = loadRecommendations(mux, topo, o, 1765000000)
    check r.saved == 1 and r.unsaved == 0
    check r.said("saved to ConfigMaps in 'kubik-system'")
    var posts = 0
    for (m, path, body) in writes:
      if m == "POST":
        inc posts
        check path == "/api/v1/namespaces/kubik-system/configmaps"
        let cm = parseJson(body)
        let doc = decode(cm["data"]["floor.json"].getStr)
        check doc.containers["app"].floorBytes == withMargin(536870912, Settings())
        check cm["metadata"]["labels"]["kubik.zystem.io/kind"].getStr == "oom-floor"
    check posts == 1
    for (m, _, _) in writes: check m in ["GET", "POST"]      # no delete, no patch

  test "a conflict is read again and applied again":
    oom()
    postCodes = @[409]
    var o = opts
    o.send = sendMux
    let r = loadRecommendations(mux, topo, o, 1765000000)
    check r.saved == 1 and r.unsaved == 0

  test "no right to write: nothing is saved, and the note says what is needed":
    oom()
    postCodes = @[403]
    var o = opts
    o.send = sendMux
    let r = loadRecommendations(mux, topo, o, 1765000000)
    check r.saved == 0 and r.unsaved == 1
    check r.said("get, list, create and update")
    check r.collected.items[0].input.floor == withMargin(536870912, Settings())   # still used in memory

  test "somebody stored it already: nothing is written":
    oom()
    var d = newDoc(WorkloadRef(namespace: "shop", kind: "Deployment", name: "cart"))
    discard applyEvent(d, OomEvent(kind: "terminated", reason: "OOMKilled", container: "app", uid: "u1", lastAt: 1764999000,
                                   memLimit: 536870912, workingSet: 524288000), Settings(), 1764999100)
    getCm = (200, $(%*{"metadata": {"name": "x", "resourceVersion": "7"}, "data": {"floor.json": encode(d)}}))
    var o = opts
    o.send = sendMux
    let r = loadRecommendations(mux, topo, o, 1765000000)
    check r.saved == 0 and r.unsaved == 0
    for (m, _, _) in writes: check m == "GET"

  test "without a send nothing is written and the note says how to":
    oom()
    let r = loadRecommendations(mux, topo, opts, 1765000000)
    check r.saved == 0 and r.unsaved == 1
    check r.said("--save-floors")
    check writes.len == 0

suite "when it cannot":
  setup: reset()

  test "no ringstore agent: no recommendations, and the reason":
    let r = loadRecommendations(mux, topo, opts, 1765000000)
    check r.recs.len == 0
    check "no ringstore agent" in r.error

  test "a failing server is an error, not an empty answer":
    promCode = 500
    check loadRecommendations(mux, topo, opts, 1765000000).error.len > 0

  test "a signal that is off is said":
    healthy()
    promAnswers.insert(("ringstore_signal_enabled", vec((%*{"signal": "crate"}, "0"), (%*{"signal": "throttle"}, "1"))), 0)   # first match wins
    let r = loadRecommendations(mux, topo, opts, 1765000000)
    var said = false
    for n in r.notes:
      if "'crate' is off" in n: said = true
    check said

  test "the read-only send refuses to write":
    var reached = false
    let send = readOnlySend(proc (p: string): Reply {.gcsafe.} =
      {.cast(gcsafe).}: reached = true
      (200, "{}"))
    check send(HttpPut, "/x", "{}").code == 405
    check send(HttpPost, "/x", "{}").code == 405
    check not reached
    check send(HttpGet, "/x", "").code == 200
