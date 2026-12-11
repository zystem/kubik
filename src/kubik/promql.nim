## Usage from a server that speaks the Prometheus HTTP API: Prometheus itself,
## VictoriaMetrics (single node or the select part of the cluster version), or
## anything compatible. Reads `/api/v1/query` and `/api/v1/query_range`.
##
## The default queries read the cAdvisor series of the kubelet. Change them
## in `PromConfig` when your labels differ. `%SEL%` is replaced by extra label
## matchers (or nothing), `%WIN%` by the rate window.

import std/[algorithm, json, parseutils, strutils, tables, uri]
import ./usage

type
  Flavour* = enum fPrometheus, fVictoria
  PromConfig* = object
    flavour*: Flavour
    basePath*: string     ## put before `/api/v1/...`: "" or a proxy path, or "/select/0/prometheus"
    cpuQuery*, memQuery*: string
    rateWindow*: string

const
  DefaultCpuQuery* = "sum by (namespace, pod) (rate(container_cpu_usage_seconds_total{container!=\"\"%SEL%}[%WIN%]))"
  DefaultMemQuery* = "sum by (namespace, pod) (container_memory_working_set_bytes{container!=\"\"%SEL%})"

proc defaultConfig*(flavour: Flavour, basePath = ""): PromConfig =
  PromConfig(flavour: flavour, basePath: basePath.strip(leading = false, chars = {'/'}),
             cpuQuery: DefaultCpuQuery, memQuery: DefaultMemQuery, rateWindow: "2m")

proc quoteRegex(s: string): string =
  ## For a value inside "..." of a label matcher (RE2): every special character
  ## gets a backslash for the regex and another for the string literal.
  for c in s:
    if c in {'\\', '.', '+', '*', '?', '(', ')', '|', '[', ']', '{', '}', '^', '$', '"'}:
      result.add "\\\\"
    result.add c

proc selector(pods: seq[PodRef]): string =
  ## `,namespace=~"a|b",pod=~"x|y"`; the exact pairs are checked again on the reply
  if pods.len == 0: return ""
  var nss, names: seq[string]
  for p in pods:
    if quoteRegex(p.ns) notin nss: nss.add quoteRegex(p.ns)
    names.add quoteRegex(p.pod)
  nss.sort()
  "," & "namespace=~\"" & nss.join("|") & "\",pod=~\"" & names.join("|") & "\""

proc expand(q: string, sel, win: string): string =
  q.replace("%SEL%", sel).replace("%WIN%", win)

proc sourceFail(what: string): ref SourceError =
  newException(SourceError, what)

proc get(fetch: Fetch, cfg: PromConfig, apiPath, query: string, extra: string): JsonNode =
  let path = cfg.basePath & apiPath & "?query=" & encodeUrl(query, usePlus = false) & extra
  var r: Reply
  try:
    r = fetch(path)
  except CatchableError as e:
    raise sourceFail("request " & apiPath & " failed: " & e.msg)
  if r.code != 200:
    raise sourceFail("HTTP " & $r.code & " for " & apiPath & ": " & r.body[0 ..< min(r.body.len, 200)])
  try:
    result = parseJson(r.body)
  except JsonParsingError, ValueError:
    raise sourceFail("the answer of " & apiPath & " is not JSON: " & r.body[0 ..< min(r.body.len, 80)])
  if result{"status"}.getStr != "success":
    raise sourceFail(apiPath & ": " & result{"errorType"}.getStr("error") & ": " & result{"error"}.getStr)

proc number(n: JsonNode, v: var float): bool =
  ## "12.5" -> 12.5; "NaN" and "+Inf" are not values
  if n.kind != JString: return false
  if parseFloat(n.getStr, v) != n.getStr.len: return false
  v == v and abs(v) < 1e300

proc refOf(metric: JsonNode): PodRef =
  PodRef(ns: metric{"namespace"}.getStr, pod: metric{"pod"}.getStr)

proc results(j: JsonNode, kind: string): JsonNode =
  let d = j{"data"}
  if d.isNil or d{"resultType"}.getStr != kind or d{"result"}.kind != JArray:
    raise sourceFail("unexpected shape of the answer: wanted " & kind)
  d["result"]

proc newPromSource*(fetch: Fetch, cfg: PromConfig): Usage =
  let name = if cfg.flavour == fVictoria: "victoriametrics" else: "prometheus"
  result.name = name
  result.now = proc (): seq[PodUsage] =
    var byPod = initTable[PodRef, PodUsage]()
    for (isCpu, q) in [(true, cfg.cpuQuery), (false, cfg.memQuery)]:
      let j = get(fetch, cfg, "/api/v1/query", expand(q, "", cfg.rateWindow), "")
      for item in results(j, "vector"):
        var v: float
        let val = item{"value"}
        if val.kind != JArray or val.len != 2 or not number(val[1], v): continue
        let r = refOf(item{"metric"})
        if r.pod.len == 0: continue
        var u = byPod.getOrDefault(r, PodUsage(id: r))
        if isCpu: u.cpu = v else: u.mem = v
        byPod[r] = u
    for u in byPod.values: result.add u
    result.sort(proc (a, b: PodUsage): int =
      cmp((a.id.ns, a.id.pod), (b.id.ns, b.id.pod)))
  result.history = proc (q: HistoryQuery): seq[Series] =
    let tmpl = if q.metric == mCpu: cfg.cpuQuery else: cfg.memQuery
    let j = get(fetch, cfg, "/api/v1/query_range", expand(tmpl, selector(q.pods), cfg.rateWindow),
                "&start=" & $q.fromT & "&end=" & $q.toT & "&step=" & $max(1, q.step))
    var wanted = initTable[PodRef, bool]()
    for p in q.pods: wanted[p] = true
    for item in results(j, "matrix"):
      let r = refOf(item{"metric"})
      if q.pods.len > 0 and r notin wanted: continue    # same pod name in another namespace
      var s = Series(id: r)
      for pt in item{"values"}:
        var v: float
        if pt.kind == JArray and pt.len == 2 and number(pt[1], v):
          s.points.add (t: pt[0].getBiggestInt, v: v)
      if s.points.len > 0: result.add s
    result.sort(proc (a, b: Series): int = cmp((a.id.ns, a.id.pod), (b.id.ns, b.id.pod)))
