import std/[json, strutils, uri]
import unittest2
import kubik/[usage, promql]

proc fake(answers: seq[(string, int, string)], seen: var seq[string]): Fetch =
  ## the first answer whose key is in the decoded path wins
  let a = answers
  let s = addr seen
  result = proc (path: string): Reply {.gcsafe.} =
    let p = decodeUrl(path, decodePlus = false)
    {.cast(gcsafe).}: s[].add p
    for (key, code, body) in a:
      if key in p: return (code, body)
    (404, "no such path")

const
  cpuNow = """{"status":"success","data":{"resultType":"vector","result":[
    {"metric":{"namespace":"kube-system","pod":"cilium-1"},"value":[1700000000,"0.25"]},
    {"metric":{"namespace":"app","pod":"web-0"},"value":[1700000000,"1.5"]},
    {"metric":{"namespace":"app","pod":"nan-0"},"value":[1700000000,"NaN"]},
    {"metric":{"namespace":"app"},"value":[1700000000,"9"]}]}}"""
  memNow = """{"status":"success","data":{"resultType":"vector","result":[
    {"metric":{"namespace":"app","pod":"web-0"},"value":[1700000000,"1048576"]},
    {"metric":{"namespace":"kube-system","pod":"cilium-1"},"value":[1700000000,"2097152"]}]}}"""
  rangeCpu = """{"status":"success","data":{"resultType":"matrix","result":[
    {"metric":{"namespace":"app","pod":"web-0"},"values":[[1700000000,"0.5"],[1700000010,"NaN"],[1700000020,"0.75"]]},
    {"metric":{"namespace":"other","pod":"web-0"},"values":[[1700000000,"9"]]}]}}"""

suite "prometheus-compatible source":
  test "now merges CPU and memory per pod and drops NaN and unnamed series":
    var seen: seq[string]
    let src = newPromSource(fake(@[("container_cpu_usage_seconds_total", 200, cpuNow),
                                   ("container_memory_working_set_bytes", 200, memNow)], seen),
                            defaultConfig(fPrometheus))
    check src.name == "prometheus"
    let u = src.now()
    check u.len == 2                           # nan-0 has no value at all, the unnamed series no pod
    check u[0].id == PodRef(ns: "app", pod: "web-0")
    check u[0].cpu == 1.5 and u[0].mem == 1048576.0
    check u[1].id == PodRef(ns: "kube-system", pod: "cilium-1")
    check u[1].cpu == 0.25 and u[1].mem == 2097152.0
    check seen.len == 2
    check seen[0].startsWith("/api/v1/query?query=sum by (namespace, pod) (rate(container_cpu_usage_seconds_total{container!=\"\"}[2m]))")

  test "history asks for the pods of the node and keeps only those pairs":
    var seen: seq[string]
    let src = newPromSource(fake(@[("query_range", 200, rangeCpu)], seen),
                            defaultConfig(fVictoria, "/select/0/prometheus/"))
    check src.name == "victoriametrics"
    check src.hasHistory
    let s = src.history(HistoryQuery(metric: mCpu, fromT: 1700000000, toT: 1700000100, step: 10,
      pods: @[PodRef(ns: "app", pod: "web-0"), PodRef(ns: "app", pod: "db.1")]))
    check seen.len == 1
    check seen[0].startsWith("/select/0/prometheus/api/v1/query_range?query=")
    check "namespace=~\"app\",pod=~\"web-0|db\\\\.1\"" in seen[0]
    check seen[0].endsWith("&start=1700000000&end=1700000100&step=10")
    check s.len == 1                            # the pod of namespace "other" is dropped
    check s[0].id == PodRef(ns: "app", pod: "web-0")
    check s[0].points == @[(t: 1700000000'i64, v: 0.5), (t: 1700000020'i64, v: 0.75)]

  test "memory history uses the memory query":
    var seen: seq[string]
    let src = newPromSource(fake(@[("query_range", 200, rangeCpu)], seen), defaultConfig(fPrometheus))
    discard src.history(HistoryQuery(metric: mMem, fromT: 1, toT: 2, step: 0))
    check "container_memory_working_set_bytes" in seen[0]
    check seen[0].endsWith("&step=1")           # a step is at least one second

  test "errors say what went wrong":
    var seen: seq[string]
    let bad = newPromSource(fake(@[("query", 500, "boom")], seen), defaultConfig(fPrometheus))
    expect SourceError: discard bad.now()
    try: discard bad.now()
    except SourceError as e: check "HTTP 500" in e.msg and "boom" in e.msg
    let err = newPromSource(fake(@[("query", 200,
      """{"status":"error","errorType":"bad_data","error":"parse error"}""")], seen), defaultConfig(fPrometheus))
    try: discard err.now()
    except SourceError as e: check "bad_data" in e.msg and "parse error" in e.msg
    let junk = newPromSource(fake(@[("query", 200, "<html>")], seen), defaultConfig(fPrometheus))
    try: discard junk.now()
    except SourceError as e: check "not JSON" in e.msg
    let shape = newPromSource(fake(@[("query", 200,
      """{"status":"success","data":{"resultType":"matrix","result":[]}}""")], seen), defaultConfig(fPrometheus))
    try: discard shape.now()
    except SourceError as e: check "unexpected shape" in e.msg

  test "a transport that raises is a SourceError":
    let f: Fetch = proc (p: string): Reply {.gcsafe.} = raise newException(IOError, "connection refused")
    let src = newPromSource(f, defaultConfig(fPrometheus))
    try: discard src.now()
    except SourceError as e: check "connection refused" in e.msg
