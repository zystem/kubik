## History from ringstore, read through the Kubernetes API server as the
## aggregated group `ringstore.zystem.io/v1alpha1` (RBAC and the kubeconfig do
## the authentication; no client certificate is needed here). The bodies are
## text: `series` lists keys (fields by tab), `ranges` gives `UNIX VALUE` lines.
## Pod CPU is a counter of CPU seconds (`pcpu`); it is turned into cores here.
## "Now" is not read from here: it comes from another source (metrics.k8s.io
## answers from ringstore too).

import std/[algorithm, strutils, uri]
import ./[usage, jsonsafe]

const Group* = "/apis/ringstore.zystem.io/v1alpha1"

type SeriesKey* = object
  metric*, node*, ns*, pod*, container*: string

proc parseKeys*(body: string): seq[SeriesKey] =
  for line in body.splitLines:
    let f = line.split('\t')
    if f.len == 5 and f[0].len > 0:
      result.add SeriesKey(metric: f[0], node: f[1], ns: f[2], pod: f[3], container: f[4])

proc parseRange*(body: string): seq[Point] =
  ## `UNIX VALUE` lines; anything else (lane headers, blanks, NaN) is skipped.
  for line in body.splitLines:
    let f = line.splitWhitespace
    if f.len != 2: continue
    var v: float
    if parseDecimal(f[1], v) != f[1].len: continue
    try: result.add (t: parseBiggestInt(f[0]).int64, v: v)
    except ValueError: discard

proc cpuRate*(counter: seq[Point]): seq[Point] =
  ## Cores between neighbouring points; a counter that went back (a new pod
  ## or a restart) and equal times give no point.
  for i in 1 ..< counter.len:
    let dt = counter[i].t - counter[i - 1].t
    let dv = counter[i].v - counter[i - 1].v
    if dt > 0 and dv >= 0: result.add (t: counter[i].t, v: dv / float(dt))

proc keyQuery(k: SeriesKey, q: HistoryQuery): string =
  Group & "/ranges?key=" & encodeUrl(k.metric & "\t" & k.node & "\t" & k.ns & "\t" & k.pod & "\t" & k.container,
                                     usePlus = false) &
    "&from=" & $q.fromT & "&to=" & $q.toT

proc get(fetch: Fetch, path: string): string =
  var r: Reply
  try: r = fetch(path)
  except CatchableError as e: raise newException(SourceError, "ringstore: " & e.msg)
  if r.code != 200:
    raise newException(SourceError, "ringstore: HTTP " & $r.code & " for " & path.split('?')[0] &
                       ": " & r.body[0 ..< min(r.body.len, 200)])
  r.body

proc newRingstoreSource*(fetch: Fetch, current: Usage): Usage =
  ## `current` gives the numbers of now; the history is read from ringstore.
  ## A `PodRef` with a container name reads that container's series (`ccpu`,
  ## `cmem`); without one, the pod's own series (`pcpu`, `pmem`). CPU rates are
  ## computed per series, before anything is put together, so that a counter
  ## reset in one container or one node never leaks into another.
  result.name = "ringstore (" & current.name & " now)"
  result.now = current.now
  result.history = proc (q: HistoryQuery): seq[Series] {.gcsafe.} =
    let allKeys = parseKeys(get(fetch, Group & "/series"))
    for p in q.pods:
      let metric = (if p.container.len > 0: "c" else: "p") & (if q.metric == mCpu: "cpu" else: "mem")
      var pts: seq[Point]
      for k in allKeys:
        if k.metric != metric or k.ns != p.ns or k.pod != p.pod: continue
        if p.container.len > 0 and k.container != p.container: continue
        let raw = parseRange(get(fetch, keyQuery(k, q)))
        pts.add (if q.metric == mCpu: cpuRate(raw) else: raw)
      if pts.len == 0: continue
      pts.sort(proc (a, b: Point): int = cmp(a.t, b.t))
      result.add Series(id: p, points: pts)
