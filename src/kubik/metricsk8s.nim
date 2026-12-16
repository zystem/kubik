## Usage from the `metrics.k8s.io` API: metrics-server, or ringstore with its
## metrics API on. Current values only, no history.

import std/json
import ./[usage, jsonsafe]

proc quantity*(s: string): float =
  ## "250m" -> 0.25, "123456n" -> 0.000123456, "1024Ki" -> 1048576, "2" -> 2
  var v: float
  let n = parseDecimal(s, v)
  if n == 0: raise newException(SourceError, "not a quantity: " & s)
  let unit = s[n .. ^1]
  let k = case unit
    of "": 1.0
    of "n": 1e-9
    of "u": 1e-6
    of "m": 1e-3
    of "k": 1e3
    of "M": 1e6
    of "G": 1e9
    of "T": 1e12
    of "Ki": 1024.0
    of "Mi": 1048576.0
    of "Gi": 1073741824.0
    of "Ti": 1099511627776.0
    else: raise newException(SourceError, "unknown unit in quantity: " & s)
  v * k

proc newMetricsApiSource*(fetch: Fetch, name = "metrics.k8s.io"): Usage =
  result.name = name
  result.now = proc (): seq[PodUsage] =
    var r: Reply
    try: r = fetch("/apis/metrics.k8s.io/v1beta1/pods")
    except CatchableError as e: raise newException(SourceError, "request failed: " & e.msg)
    if r.code != 200:
      raise newException(SourceError, "HTTP " & $r.code & " for the metrics API: " &
                         r.body[0 ..< min(r.body.len, 200)])
    var j: JsonNode
    try: j = parseJsonText(r.body)
    except JsonParsingError, ValueError:
      raise newException(SourceError, "the metrics API did not answer with JSON")
    if kindOf(j{"items"}) != JArray:
      raise newException(SourceError, "the metrics API answer has no items")
    for item in j["items"]:
      var u = PodUsage(id: PodRef(ns: at(item, "metadata", "namespace").getStr,
                                  pod: at(item, "metadata", "name").getStr))
      var cpuSeen, memSeen, cpuMissing, memMissing = 0
      for c in elemsOf(item{"containers"}):
        if at(c, "usage", "cpu").isNil: inc cpuMissing
        else:
          u.cpu += quantity(at(c, "usage", "cpu").getStr)
          inc cpuSeen
        if at(c, "usage", "memory").isNil: inc memMissing
        else:
          u.mem += quantity(at(c, "usage", "memory").getStr)
          inc memSeen
      # a number only when every container gave it; a pod with no containers listed has none
      u.hasCpu = cpuSeen > 0 and cpuMissing == 0
      u.hasMem = memSeen > 0 and memMissing == 0
      if not u.hasCpu: u.cpu = 0.0
      if not u.hasMem: u.mem = 0.0
      result.add u
