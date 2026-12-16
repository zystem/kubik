## Usage and signals from a server that speaks the Prometheus HTTP API
## (Prometheus, VictoriaMetrics, anything compatible) **when ringstore runs as an
## agent** and exposes its metrics to it. Only the `ringstore_*` names of the
## table agreed with ringstore (2026-12-14) are read; the cAdvisor series of the
## kubelet are not, because the server alone does not hold what the
## recommendations need (the rate of CPU in cores, throttling, PSI, the start
## time, the terminations).
##
## All the metrics are gauges. "No value" is "no series" (a signal that is off
## has no lines), never a zero: a missing answer gives `hasCpu = false`, an
## empty table, or a `Signals` that says what is not on.
##
## Peaks come from the `_max` series (the maximum of the slots in ringstore's
## expose window); a p95 is "of scrape samples", one slot for each scrape.
## Several replicas of ringstore expose the same series, so every query takes
## `max by (...)` over them, never `sum`.

import std/[algorithm, json, strutils, tables, uri]
import ./[usage, terminations, jsonsafe]
export terminations

type
  Flavour* = enum fPrometheus, fVictoria
  PromConfig* = object
    flavour*: Flavour
    basePath*: string     ## put before `/api/v1/...`: "" or a proxy path, or "/select/0/prometheus"

  Signal* = enum
    sgCrate = "crate", sgStart = "start", sgThrottle = "throttle",
    sgMemkinds = "memkinds", sgPsi = "psi", sgDiskio = "diskio", sgEvents = "events"
  Signals* = object
    present*: bool              ## `ringstore_info` was found: an agent exposes to this server
    version*: string
    enabled*: set[Signal]       ## `ringstore_signal_enabled == 1`
    known*: set[Signal]         ## a line was there (enabled or not)

const
  CpuCores* = "ringstore_container_cpu_cores"
  CpuCoresMax* = "ringstore_container_cpu_cores_max"
  MemWorkingSet* = "ringstore_container_memory_working_set_bytes"
  MemWorkingSetMax* = "ringstore_container_memory_working_set_bytes_max"
  PodMemWorkingSet* = "ringstore_pod_memory_working_set_bytes"
  InfoMetric* = "ringstore_info"
  SignalMetric* = "ringstore_signal_enabled"
  TerminationLabels = "namespace,pod,container,reason,exit_code,uid,qos,node"

proc defaultConfig*(flavour: Flavour, basePath = ""): PromConfig =
  PromConfig(flavour: flavour, basePath: basePath.strip(leading = false, chars = {'/'}))

# ---- the HTTP API ----

proc sourceFail(what: string): ref SourceError =
  newException(SourceError, what)

proc quoteRegex(s: string): string =
  ## For a value inside "..." of a label matcher (RE2): every special character
  ## gets a backslash for the regex and another for the string literal.
  for c in s:
    if c in {'\\', '.', '+', '*', '?', '(', ')', '|', '[', ']', '{', '}', '^', '$', '"'}:
      result.add "\\\\"
    result.add c

proc selector(pods: seq[PodRef], withContainer: bool): string =
  ## `namespace=~"a|b",pod=~"x|y"` (and `container=~"..."`); the exact triples are
  ## checked again on the reply.
  var nss, names, cons: seq[string]
  for p in pods:
    let (a, b, c) = (quoteRegex(p.ns), quoteRegex(p.pod), quoteRegex(p.container))
    if a notin nss: nss.add a
    if b notin names: names.add b
    if c notin cons: cons.add c
  nss.sort()
  result = "namespace=~\"" & nss.join("|") & "\",pod=~\"" & names.join("|") & "\""
  if withContainer: result.add ",container=~\"" & cons.join("|") & "\""

proc get(fetch: Fetch, cfg: PromConfig, apiPath, query, extra: string): JsonNode =
  let path = cfg.basePath & apiPath & "?query=" & encodeUrl(query, usePlus = false) & extra
  var r: Reply
  try:
    r = fetch(path)
  except CatchableError as e:
    raise sourceFail("request " & apiPath & " failed: " & e.msg)
  if r.code != 200:
    raise sourceFail("HTTP " & $r.code & " for " & apiPath & ": " & r.body[0 ..< min(r.body.len, 200)])
  try:
    result = parseJsonText(r.body)
  except JsonParsingError, ValueError:
    raise sourceFail("the answer of " & apiPath & " is not JSON: " & r.body[0 ..< min(r.body.len, 80)])
  if result{"status"}.getStr != "success":
    raise sourceFail(apiPath & ": " & result{"errorType"}.getStr("error") & ": " & result{"error"}.getStr)

proc number(n: JsonNode, v: var float): bool =
  ## "12.5" -> 12.5; "NaN" and "+Inf" are not values
  if n.kind != JString: return false
  if parseDecimal(n.getStr, v) != n.getStr.len: return false
  v == v and abs(v) < 1e300

proc results(j: JsonNode, kind: string): JsonNode =
  let d = j{"data"}
  if d.isNil or d{"resultType"}.getStr != kind or kindOf(d{"result"}) != JArray:
    raise sourceFail("unexpected shape of the answer: wanted " & kind)
  d["result"]

proc refOf(metric: JsonNode): PodRef =
  PodRef(ns: metric{"namespace"}.getStr, pod: metric{"pod"}.getStr,
         container: metric{"container"}.getStr)

iterator instant(fetch: Fetch, cfg: PromConfig, expr: string): tuple[labels: JsonNode, v: float] =
  ## The numbers of an instant vector; a sample that is not a number is skipped.
  let j = get(fetch, cfg, "/api/v1/query", expr, "")
  for item in results(j, "vector"):
    var v: float
    let val = item{"value"}
    if kindOf(val) == JArray and val.len == 2 and number(val[1], v):
      yield (item{"metric"}, v)

# ---- signals ----

proc readSignals*(fetch: Fetch, cfg: PromConfig): Signals =
  ## What the agent says it collects. `present = false`: no `ringstore_info`, so
  ## nothing of ringstore reaches this server (the caller says so and does not
  ## show numbers it cannot get).
  for (labels, _) in instant(fetch, cfg, "max by (version)(" & InfoMetric & ")"):
    result.present = true
    if result.version.len == 0: result.version = labels{"version"}.getStr
  if not result.present: return
  for (labels, v) in instant(fetch, cfg, "max by (signal)(" & SignalMetric & ")"):
    for sg in Signal:
      if $sg == labels{"signal"}.getStr:
        result.known.incl sg
        if v == 1.0: result.enabled.incl sg

# ---- the Usage contract ----

proc podCpu(sel: string): string =
  "sum by (namespace,pod)(max by (namespace,pod,container)(" & CpuCores & "{" & sel & "}))"

proc buildQuery(metric: Metric, container: bool, sel: string): string =
  case metric
  of mCpu:
    if container: "max by (namespace,pod,container)(" & CpuCores & "{" & sel & "})"
    else: podCpu(sel)
  of mMem:
    if container: "max by (namespace,pod,container)(" & MemWorkingSet & "{" & sel & "})"
    else: "max by (namespace,pod)(" & PodMemWorkingSet & "{" & sel & "})"

proc newRingPromSource*(fetch: Fetch, cfg: PromConfig): Usage =
  ## The CPU (in cores, from `crate`) and the working set of pods, now and over time.
  ## A pod is the sum of its containers for CPU and the pod's own cgroup for memory;
  ## a request with `container` set reads that container only.
  result.name = (if cfg.flavour == fVictoria: "victoriametrics" else: "prometheus") & "+ringstore"
  result.now = proc (): seq[PodUsage] =
    var byPod = initTable[PodRef, PodUsage]()
    for (isCpu, q) in [(true, podCpu("")), (false, buildQuery(mMem, false, ""))]:
      for (labels, v) in instant(fetch, cfg, q):
        let r = refOf(labels)
        if r.pod.len == 0: continue
        var u = byPod.getOrDefault(r, PodUsage(id: r))
        if isCpu:
          u.cpu = v
          u.hasCpu = true
        else:
          u.mem = v
          u.hasMem = true
        byPod[r] = u
    for u in byPod.values: result.add u
    result.sort(proc (a, b: PodUsage): int =
      cmp((a.id.ns, a.id.pod, a.id.container), (b.id.ns, b.id.pod, b.id.container)))
  result.history = proc (q: HistoryQuery): seq[Series] =
    var wanted = initTable[PodRef, bool]()
    var podLevel, containerLevel: seq[PodRef]
    for p in q.pods:
      wanted[p] = true
      if p.container.len > 0: containerLevel.add p else: podLevel.add p
    for (isContainer, group) in [(false, podLevel), (true, containerLevel)]:
      if group.len == 0: continue
      let expr = buildQuery(q.metric, isContainer, selector(group, isContainer))
      let j = get(fetch, cfg, "/api/v1/query_range", expr,
                  "&start=" & $q.fromT & "&end=" & $q.toT & "&step=" & $max(1, q.step))
      for item in results(j, "matrix"):
        let r = refOf(item{"metric"})
        if r notin wanted: continue         # the same name in another namespace
        var s = Series(id: r)
        for pt in elemsOf(item{"values"}):
          var v: float
          if kindOf(pt) == JArray and pt.len == 2 and number(pt[1], v):
            s.points.add (t: pt[0].getBiggestInt, v: v)
        if s.points.len > 0: result.add s
    result.sort(proc (a, b: Series): int =
      cmp((a.id.ns, a.id.pod, a.id.container), (b.id.ns, b.id.pod, b.id.container)))

# ---- numbers for the recommendations: one number for each container ----

proc containerScalar*(fetch: Fetch, cfg: PromConfig, expr: string): Table[PodRef, float] =
  ## Runs an instant query that is `by (namespace,pod,container)` and returns the numbers.
  for (labels, v) in instant(fetch, cfg, expr):
    let r = refOf(labels)
    if r.pod.len > 0 and r.container.len > 0: result[r] = v

proc windowOf(seconds: int): string =
  if seconds <= 0: raise sourceFail("the window must be positive")
  $seconds & "s"

proc peakMemory*(fetch: Fetch, cfg: PromConfig, windowSeconds: int): Table[PodRef, float] =
  ## The largest working set of each container over the window (from the `_max` series).
  ## A container that has ended is still there while the server keeps its samples.
  containerScalar(fetch, cfg, "max by (namespace,pod,container)(max_over_time(" &
                  MemWorkingSetMax & "[" & windowOf(windowSeconds) & "]))")

proc peakCpu*(fetch: Fetch, cfg: PromConfig, windowSeconds: int): Table[PodRef, float] =
  containerScalar(fetch, cfg, "max by (namespace,pod,container)(max_over_time(" &
                  CpuCoresMax & "[" & windowOf(windowSeconds) & "]))")

proc cpuQuantile*(fetch: Fetch, cfg: PromConfig, q: float, windowSeconds: int): Table[PodRef, float] =
  ## The quantile of the CPU samples of the scrapes (not of every slot of ringstore).
  if q < 0.0 or q > 1.0: raise sourceFail("the quantile must be between 0 and 1")
  containerScalar(fetch, cfg, "max by (namespace,pod,container)(quantile_over_time(" &
                  $q & "," & CpuCores & "[" & windowOf(windowSeconds) & "]))")

proc cpuSamples*(fetch: Fetch, cfg: PromConfig, windowSeconds: int): Table[PodRef, float] =
  ## How many scrape samples each container has in the window: the coverage is this
  ## divided by `windowSeconds / scrapeInterval`.
  containerScalar(fetch, cfg, "max by (namespace,pod,container)(count_over_time(" &
                  CpuCores & "[" & windowOf(windowSeconds) & "]))")

# ---- the terminations ----

const families = [
  ("ringstore_container_termination_timestamp_seconds", 0),
  ("ringstore_container_termination_first_timestamp_seconds", 1),
  ("ringstore_container_terminations_count", 2),
  ("ringstore_container_terminations_missed_count", 3),
  ("ringstore_container_termination_working_set_bytes", 4),
  ("ringstore_container_termination_memory_limit_bytes", 5),
  ("ringstore_container_termination_memory_request_bytes", 6),
  ("ringstore_container_restart_count", 7)]

proc readTerminations*(fetch: Fetch, cfg: PromConfig): seq[Termination] =
  ## The records that the agent still exposes (its expose window). A record is
  ## known by the timestamp of its last termination: the other lines are added to it.
  ## An eviction has no `container` label.
  var byKey = initOrderedTable[string, Termination]()
  for (name, idx) in families:
    for (l, v) in instant(fetch, cfg, "max by (" & TerminationLabels & ")(" & name & ")"):
      let ns = l{"namespace"}.getStr
      let pod = l{"pod"}.getStr
      if pod.len == 0: continue
      let key = [ns, pod, l{"container"}.getStr, l{"reason"}.getStr, l{"exit_code"}.getStr,
                 l{"uid"}.getStr].join("\t")
      if idx != 0 and key notin byKey: continue       # a line with no timestamp: not a record
      var t = byKey.getOrDefault(key)
      if idx == 0:
        var code = 0
        try: code = parseInt(l{"exit_code"}.getStr)
        except ValueError: discard
        t = Termination(ns: ns, pod: pod, container: l{"container"}.getStr,
                        reason: l{"reason"}.getStr, uid: l{"uid"}.getStr,
                        qos: l{"qos"}.getStr, node: l{"node"}.getStr, exitCode: code,
                        evicted: l{"container"}.getStr.len == 0)
      case idx
      of 0: t.lastAt = clampInt64(v)
      of 1: t.firstAt = clampInt64(v)
      of 2: t.count = clampInt(v)
      of 3: t.missed = clampInt(v)
      of 4: t.workingSet = clampInt64(v)
      of 5: t.memLimit = clampInt64(v)
      of 6: t.memRequest = clampInt64(v)
      else: t.restartCount = clampInt(v)
      byKey[key] = t
  for t in byKey.values: result.add t
  result.sort(proc (a, b: Termination): int = cmp((a.lastAt, a.uid), (b.lastAt, b.uid)))

# ---- all the numbers of one container, for the recommendations ----

proc scalarOver(fetch: Fetch, cfg: PromConfig, agg, metric: string, w: int): Table[PodRef, float] =
  containerScalar(fetch, cfg, "max by (namespace,pod,container)(" & agg & "(" & metric & "[" &
                  windowOf(w) & "]))")

proc containerStats*(fetch: Fetch, cfg: PromConfig, windowSeconds, scrapeSeconds: int,
                     quantile = 0.95): Table[PodRef, ContainerStats] =
  ## Everything the engine needs about each container: CPU quantile and peak, memory peak,
  ## throttling, PSI, how long the instance has run (`start_time`), and the coverage:
  ## the scrape samples seen over the samples that `min(window, uptime)` should hold.
  ## A signal that is off has no series, so its `has*` stays false (no invented zero).
  if scrapeSeconds <= 0: raise sourceFail("the scrape interval must be positive")
  let cpuQ = cpuQuantile(fetch, cfg, quantile, windowSeconds)
  let cpuPeak = peakCpu(fetch, cfg, windowSeconds)
  let memPeak = peakMemory(fetch, cfg, windowSeconds)
  let samples = cpuSamples(fetch, cfg, windowSeconds)
  let uptime = containerScalar(fetch, cfg, "max by (namespace,pod,container)(time() - ringstore_container_start_time_seconds)")
  let throttle = scalarOver(fetch, cfg, "max_over_time", "ringstore_container_cpu_throttled_periods_ratio", windowSeconds)
  let psi = scalarOver(fetch, cfg, "max_over_time", "ringstore_container_pressure_cpu_waiting_ratio", windowSeconds)
  var keys: Table[PodRef, bool]
  for tbl in [cpuQ, cpuPeak, memPeak, samples]:
    for k in tbl.keys: keys[k] = true
  for k in keys.keys:
    var s = ContainerStats(windowSeconds: windowSeconds)
    if k in cpuQ:
      s.hasCpu = true
      s.cpuQuantile = cpuQ[k]
    if k in cpuPeak: s.cpuPeak = cpuPeak[k]
    if k in memPeak:
      s.hasMem = true
      s.memPeak = clampInt64(memPeak[k])
    if k in throttle:
      s.hasThrottle = true
      s.throttleRatio = throttle[k]
    if k in psi:
      s.hasPsi = true
      s.psiCpuWaiting = psi[k]
    let up = clampInt(uptime.getOrDefault(k, 0.0))
    s.historySeconds = min(max(up, 0), windowSeconds)
    let span = if s.historySeconds > 0: s.historySeconds else: windowSeconds
    let expected = float(span) / float(scrapeSeconds)
    s.coverage = if expected > 0: min(1.0, samples.getOrDefault(k, 0.0) / expected) else: 0.0
    result[k] = s
