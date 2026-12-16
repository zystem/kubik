## The OOM floor of a container, and every decision about it: the document that
## kubik keeps in a ConfigMap (design: docs/design-oom-floor-store.md).
##
## This module is pure: no network, no clock (the time is a parameter), no
## files. It holds the document, its JSON form and the rules. The client that
## reads and writes the ConfigMap is another module.
##
## The rules, in short:
##  * a cgroup OOM raises the floor, never lowers it, and one event counts once;
##  * the floor goes down only by the user's button, or after a quiet period
##    that has coverage;
##  * an unknown newer `schema` is refused, never rewritten.

import std/[json, strutils, tables, algorithm, math]
import ./jsonsafe

const
  SchemaVersion* = 1
  MaxDocBytes* = 256 * 1024         ## a guard: the ConfigMap limit is 1 MiB
  DataKey* = "floor.json"
  NamePrefix* = "oomfloor-"

type
  FloorError* = object of CatchableError
  FloorSchemaError* = object of FloorError   ## a `schema` that this kubik does not know

  FloorSource* = enum
    fsOom = "oom", fsButton = "button", fsQuiet = "quiet"
  DecisionKind* = enum
    dkRaise = "raise", dkLowerButton = "lower-button", dkLowerQuiet = "lower-quiet",
    dkNewVersion = "new-version-seen"

  Settings* = object
    margin*: float = 1.2                 ## the factor over a limit or a working set
    marginMinBytes*: int64 = 100 * 1024 * 1024   ## and at least this much over it
    quietDays*: int = 30
    minCoverage*: float = 0.8            ## share of the quiet period that was observed
    logMax*: int = 50

  WorkloadRef* = object
    namespace*, kind*, name*: string

  Decision* = object
    at*: int64
    by*: string                          ## "kubik", or the name of the user
    kind*: DecisionKind
    oldBytes*, newBytes*: int64
    reason*: string

  Evidence* = object
    eventUid*: string                    ## the uid of the pod that was killed
    eventLastAt*: int64
    memLimit*, workingSet*: int64        ## 0 = not known
    margin*: float
    marginMinBytes*: int64

  ContainerFloor* = object
    floorBytes*: int64
    setAt*: int64
    source*: FloorSource
    evidence*: Evidence
    image*: string                       ## the image when the floor was set
    seenImage*: string                   ## the newest image already reported as new
    appliedUntil*: int64                 ## `lastAt` of the newest event applied
    appliedUids*: seq[string]            ## uids applied with `lastAt == appliedUntil`
    log*: seq[Decision]

  FloorDoc* = object
    schema*: int
    workload*: WorkloadRef
    containers*: OrderedTable[string, ContainerFloor]

  OomEvent* = object                     ## one record of ringstore `events`
    kind*, reason*: string               ## "terminated" / "evicted"; "OOMKilled", ...
    container*, uid*: string
    lastAt*: int64
    memLimit*, workingSet*: int64        ## 0 = "-" (none)

  ApplyResult* = enum
    arIgnored      ## not a cgroup OOM (an eviction, another reason)
    arNoData       ## an OOM with neither a limit nor a working set: no floor can be computed
    arStale        ## already applied (or older than what was applied)
    arAdvanced     ## applied; the floor did not change
    arRaised       ## applied; the floor went up

  QuietEvidence* = object
    maxWorkingSet*: int64                ## the largest working set of the period
    reachedFloor*: bool                  ## some sample reached the floor
    coverage*: float                     ## observed share of the period, 0..1

  QuietResult* = enum
    qrNoFloor, qrTooSoon, qrReached, qrNoEvidence, qrNotLower, qrLowered

# ---- SHA-256: only to make the name of the ConfigMap (no new dependency) ----

const k256 = [
  0x428a2f98'u32, 0x71374491'u32, 0xb5c0fbcf'u32, 0xe9b5dba5'u32, 0x3956c25b'u32, 0x59f111f1'u32, 0x923f82a4'u32, 0xab1c5ed5'u32,
  0xd807aa98'u32, 0x12835b01'u32, 0x243185be'u32, 0x550c7dc3'u32, 0x72be5d74'u32, 0x80deb1fe'u32, 0x9bdc06a7'u32, 0xc19bf174'u32,
  0xe49b69c1'u32, 0xefbe4786'u32, 0x0fc19dc6'u32, 0x240ca1cc'u32, 0x2de92c6f'u32, 0x4a7484aa'u32, 0x5cb0a9dc'u32, 0x76f988da'u32,
  0x983e5152'u32, 0xa831c66d'u32, 0xb00327c8'u32, 0xbf597fc7'u32, 0xc6e00bf3'u32, 0xd5a79147'u32, 0x06ca6351'u32, 0x14292967'u32,
  0x27b70a85'u32, 0x2e1b2138'u32, 0x4d2c6dfc'u32, 0x53380d13'u32, 0x650a7354'u32, 0x766a0abb'u32, 0x81c2c92e'u32, 0x92722c85'u32,
  0xa2bfe8a1'u32, 0xa81a664b'u32, 0xc24b8b70'u32, 0xc76c51a3'u32, 0xd192e819'u32, 0xd6990624'u32, 0xf40e3585'u32, 0x106aa070'u32,
  0x19a4c116'u32, 0x1e376c08'u32, 0x2748774c'u32, 0x34b0bcb5'u32, 0x391c0cb3'u32, 0x4ed8aa4a'u32, 0x5b9cca4f'u32, 0x682e6ff3'u32,
  0x748f82ee'u32, 0x78a5636f'u32, 0x84c87814'u32, 0x8cc70208'u32, 0x90befffa'u32, 0xa4506ceb'u32, 0xbef9a3f7'u32, 0xc67178f2'u32]

proc rotr(x: uint32, n: int): uint32 {.inline.} = (x shr n) or (x shl (32 - n))

proc sha256Hex*(data: string): string =
  var h = [0x6a09e667'u32, 0xbb67ae85'u32, 0x3c6ef372'u32, 0xa54ff53a'u32,
           0x510e527f'u32, 0x9b05688c'u32, 0x1f83d9ab'u32, 0x5be0cd19'u32]
  var msg = newSeq[byte](data.len)
  for i, c in data: msg[i] = byte(c)
  let bitLen = uint64(data.len) * 8
  msg.add 0x80'u8
  while msg.len mod 64 != 56: msg.add 0'u8
  for i in countdown(7, 0): msg.add byte((bitLen shr (i * 8)) and 0xff'u64)
  var w: array[64, uint32]
  for blk in 0 ..< msg.len div 64:
    for i in 0 .. 15:
      let o = blk * 64 + i * 4
      w[i] = (uint32(msg[o]) shl 24) or (uint32(msg[o + 1]) shl 16) or
             (uint32(msg[o + 2]) shl 8) or uint32(msg[o + 3])
    for i in 16 .. 63:
      let a0 = rotr(w[i - 15], 7) xor rotr(w[i - 15], 18) xor (w[i - 15] shr 3)
      let a1 = rotr(w[i - 2], 17) xor rotr(w[i - 2], 19) xor (w[i - 2] shr 10)
      w[i] = w[i - 16] + a0 + w[i - 7] + a1
    var a = h[0]; var b = h[1]; var c = h[2]; var d = h[3]
    var e = h[4]; var f = h[5]; var g = h[6]; var hh = h[7]
    for i in 0 .. 63:
      let big1 = rotr(e, 6) xor rotr(e, 11) xor rotr(e, 25)
      let ch = (e and f) xor ((not e) and g)
      let t1 = hh + big1 + ch + k256[i] + w[i]
      let big0 = rotr(a, 2) xor rotr(a, 13) xor rotr(a, 22)
      let maj = (a and b) xor (a and c) xor (b and c)
      let t2 = big0 + maj
      hh = g; g = f; f = e; e = d + t1; d = c; c = b; b = a; a = t1 + t2
    h[0] += a; h[1] += b; h[2] += c; h[3] += d
    h[4] += e; h[5] += f; h[6] += g; h[7] += hh
  for v in h: result.add toHex(BiggestInt(v), 8).toLowerAscii

# ---- identity ----

proc configMapName*(w: WorkloadRef): string =
  ## An address, never parsed: the names of a workload may be long, and the
  ## full identity is inside the document.
  NamePrefix & sha256Hex(w.namespace & "/" & w.kind & "/" & w.name)[0 ..< 16]

proc newDoc*(w: WorkloadRef): FloorDoc =
  FloorDoc(schema: SchemaVersion, workload: w)

# ---- the numbers ----

proc withMargin*(bytes: int64, s: Settings): int64 =
  ## `bytes` times the margin, and at least `marginMinBytes` more. 0 stays 0.
  if bytes <= 0: return 0
  let factor = max(1.0, s.margin)
  max(int64(ceil(float(bytes) * factor)), bytes + max(0'i64, s.marginMinBytes))

proc floorTarget*(ev: OomEvent, s: Settings): int64 =
  ## The larger of (limit with the margin) and (the last working set before the kill).
  max(withMargin(ev.memLimit, s), ev.workingSet)

proc floorOf*(doc: FloorDoc, container: string): int64 =
  if container in doc.containers: doc.containers[container].floorBytes else: 0

proc atLeastFloor*(doc: FloorDoc, container: string, recommended: int64): int64 =
  ## A recommendation is never below the floor.
  max(recommended, floorOf(doc, container))

# ---- the rules ----

proc pushLog(c: var ContainerFloor, d: Decision, s: Settings) =
  c.log.add d
  let keep = max(1, s.logMax)
  if c.log.len > keep:
    c.log = c.log[c.log.len - keep .. ^1]

proc isApplied(c: ContainerFloor, ev: OomEvent): bool =
  ev.lastAt < c.appliedUntil or (ev.lastAt == c.appliedUntil and ev.uid in c.appliedUids)

proc applyEvent*(doc: var FloorDoc, ev: OomEvent, s: Settings, now: int64,
                 image = ""): ApplyResult =
  ## Apply one record of `events`. Idempotent: the pair (uid, lastAt) counts once.
  ## Events must come oldest first (see `applyEvents`). A node eviction sets no floor.
  if ev.kind != "terminated" or ev.reason != "OOMKilled" or ev.container.len == 0:
    return arIgnored
  let target = floorTarget(ev, s)
  if target <= 0: return arNoData
  var c = doc.containers.getOrDefault(ev.container)
  if isApplied(c, ev): return arStale
  if ev.lastAt > c.appliedUntil:
    c.appliedUntil = ev.lastAt
    c.appliedUids = @[ev.uid]
  else:
    c.appliedUids.add ev.uid
  result = arAdvanced
  if target > c.floorBytes:
    pushLog(c, Decision(at: now, by: "kubik", kind: dkRaise, oldBytes: c.floorBytes,
                        newBytes: target, reason: ev.reason), s)
    c.floorBytes = target
    c.setAt = now
    c.source = fsOom
    c.evidence = Evidence(eventUid: ev.uid, eventLastAt: ev.lastAt, memLimit: ev.memLimit,
                          workingSet: ev.workingSet, margin: s.margin,
                          marginMinBytes: s.marginMinBytes)
    if image.len > 0:
      c.image = image
      c.seenImage = image
    result = arRaised
  doc.containers[ev.container] = c

proc applyEvents*(doc: var FloorDoc, events: seq[OomEvent], s: Settings, now: int64,
                  image = ""): int =
  ## Sorts by `lastAt`, applies all; returns how many raised a floor.
  var sorted = events
  sorted.sort(proc(a, b: OomEvent): int = cmp(a.lastAt, b.lastAt))
  for ev in sorted:
    if applyEvent(doc, ev, s, now, image) == arRaised: inc result

proc lowerByButton*(doc: var FloorDoc, container: string, measured: int64, by: string,
                    now: int64, s: Settings, image = ""): bool =
  ## The user says "the new code uses less": the floor becomes `measured` (what was
  ## measured after that moment). False when that is not lower than the floor.
  if container notin doc.containers:
    raise newException(FloorError, "no floor for container '" & container & "'")
  if by.len == 0:
    raise newException(FloorError, "the name of the user is required")
  if measured <= 0:
    raise newException(FloorError, "the measured value must be positive")
  var c = doc.containers[container]
  if measured >= c.floorBytes: return false
  pushLog(c, Decision(at: now, by: by, kind: dkLowerButton, oldBytes: c.floorBytes,
                      newBytes: measured, reason: "the user: new code uses less"), s)
  c.floorBytes = measured
  c.setAt = now
  c.source = fsButton
  if image.len > 0:
    c.image = image
    c.seenImage = image
  doc.containers[container] = c
  true

proc lowerIfQuiet*(doc: var FloorDoc, container: string, q: QuietEvidence, now: int64,
                   s: Settings): QuietResult =
  ## Lowers after a quiet period that has evidence. The period starts at the later of
  ## the time the floor was set and the newest OOM applied.
  if container notin doc.containers: return qrNoFloor
  var c = doc.containers[container]
  let since = max(c.setAt, c.appliedUntil)
  if now - since < int64(s.quietDays) * 86400: return qrTooSoon
  if q.reachedFloor or q.maxWorkingSet >= c.floorBytes: return qrReached
  if q.coverage < s.minCoverage or q.maxWorkingSet <= 0: return qrNoEvidence
  let target = withMargin(q.maxWorkingSet, s)
  if target >= c.floorBytes: return qrNotLower
  pushLog(c, Decision(at: now, by: "kubik", kind: dkLowerQuiet, oldBytes: c.floorBytes,
                      newBytes: target, reason: "no OOM and no sample at the floor"), s)
  c.floorBytes = target
  c.setAt = now
  c.source = fsQuiet
  doc.containers[container] = c
  qrLowered

proc noteVersion*(doc: var FloorDoc, container, image: string, now: int64,
                  s: Settings): bool =
  ## A new image changes nothing by itself: it is written once, and the screen asks
  ## "measure again?". True when something was written.
  if container notin doc.containers or image.len == 0: return false
  var c = doc.containers[container]
  if image == c.image or image == c.seenImage: return false
  pushLog(c, Decision(at: now, by: "kubik", kind: dkNewVersion, oldBytes: c.floorBytes,
                      newBytes: c.floorBytes, reason: image), s)
  c.seenImage = image
  doc.containers[container] = c
  true

# ---- JSON ----

proc fail(msg: string) {.noreturn.} = raise newException(FloorError, msg)

proc reqObj(n: JsonNode, key, ctx: string): JsonNode =
  if n.kind != JObject or not n.hasKey(key) or n[key].kind != JObject:
    fail(ctx & ": '" & key & "' must be an object")
  n[key]

proc reqStr(n: JsonNode, key, ctx: string): string =
  if n.kind != JObject or not n.hasKey(key) or n[key].kind != JString:
    fail(ctx & ": '" & key & "' must be a string")
  n[key].getStr

proc optStr(n: JsonNode, key, ctx: string): string =
  if n.kind == JObject and n.hasKey(key):
    if n[key].kind != JString: fail(ctx & ": '" & key & "' must be a string")
    return n[key].getStr

proc reqInt(n: JsonNode, key, ctx: string): int64 =
  if n.kind != JObject or not n.hasKey(key) or n[key].kind != JInt:
    fail(ctx & ": '" & key & "' must be an integer")
  let v = n[key].getBiggestInt
  if v < 0: fail(ctx & ": '" & key & "' must not be negative")
  int64(v)

proc reqFloat(n: JsonNode, key, ctx: string): float =
  if n.kind != JObject or not n.hasKey(key) or n[key].kind notin {JInt, JFloat}:
    fail(ctx & ": '" & key & "' must be a number")
  n[key].getFloat

proc toJson(d: Decision): JsonNode =
  result = newJObject()
  result["at"] = %d.at
  result["by"] = %d.by
  result["kind"] = %($d.kind)
  result["old"] = %d.oldBytes
  result["new"] = %d.newBytes
  result["reason"] = %d.reason

proc toJson(e: Evidence): JsonNode =
  result = newJObject()
  result["eventUid"] = %e.eventUid
  result["eventLastAt"] = %e.eventLastAt
  result["memLimit"] = %e.memLimit
  result["workingSet"] = %e.workingSet
  result["margin"] = %e.margin
  result["marginMinBytes"] = %e.marginMinBytes

proc toJson(c: ContainerFloor): JsonNode =
  result = newJObject()
  result["floorBytes"] = %c.floorBytes
  result["setAt"] = %c.setAt
  result["source"] = %($c.source)
  result["evidence"] = toJson(c.evidence)
  result["image"] = %c.image
  result["seenImage"] = %c.seenImage
  result["appliedUntil"] = %c.appliedUntil
  result["appliedUids"] = %c.appliedUids
  var log = newJArray()
  for d in c.log: log.add toJson(d)
  result["log"] = log

proc encode*(doc: FloorDoc): string =
  ## The text for `data["floor.json"]`. Refuses a document above `MaxDocBytes`.
  var root = newJObject()
  root["schema"] = %doc.schema
  var w = newJObject()
  w["namespace"] = %doc.workload.namespace
  w["kind"] = %doc.workload.kind
  w["name"] = %doc.workload.name
  root["workload"] = w
  var cs = newJObject()
  for name, c in doc.containers: cs[name] = toJson(c)
  root["containers"] = cs
  result = $root
  if result.len > MaxDocBytes:
    fail("the document is " & $result.len & " bytes, above the limit of " & $MaxDocBytes)

proc parseKind(s, ctx: string, T: typedesc[enum]): T =
  try: parseEnum[T](s)
  except ValueError: fail(ctx & ": unknown value '" & s & "'")

proc decodeDecision(n: JsonNode, ctx: string): Decision =
  # Every field is read into a variable first, and the object is built last: an
  # exception in the middle of an object constructor leaks the fields that were
  # already made (found by the fuzz target f_floor, 2026-12-16).
  let at = reqInt(n, "at", ctx)
  let by = reqStr(n, "by", ctx)
  let kind = parseKind(reqStr(n, "kind", ctx), ctx & ".kind", DecisionKind)
  let oldBytes = reqInt(n, "old", ctx)
  let newBytes = reqInt(n, "new", ctx)
  let reason = optStr(n, "reason", ctx)
  result = Decision(at: at, by: by, kind: kind, oldBytes: oldBytes, newBytes: newBytes,
                    reason: reason)

proc decodeContainer(n: JsonNode, ctx: string): ContainerFloor =
  let ev = reqObj(n, "evidence", ctx)
  let ectx = ctx & ".evidence"
  # Fields first, objects last: see decodeDecision.
  let eventUid = optStr(ev, "eventUid", ectx)
  let eventLastAt = reqInt(ev, "eventLastAt", ectx)
  let memLimit = reqInt(ev, "memLimit", ectx)
  let workingSet = reqInt(ev, "workingSet", ectx)
  let margin = reqFloat(ev, "margin", ectx)
  let marginMinBytes = reqInt(ev, "marginMinBytes", ectx)
  let floorBytes = reqInt(n, "floorBytes", ctx)
  let setAt = reqInt(n, "setAt", ctx)
  let source = parseKind(reqStr(n, "source", ctx), ctx & ".source", FloorSource)
  let image = optStr(n, "image", ctx)
  let seenImage = optStr(n, "seenImage", ctx)
  let appliedUntil = reqInt(n, "appliedUntil", ctx)
  result = ContainerFloor(
    floorBytes: floorBytes, setAt: setAt, source: source,
    evidence: Evidence(eventUid: eventUid, eventLastAt: eventLastAt, memLimit: memLimit,
                       workingSet: workingSet, margin: margin, marginMinBytes: marginMinBytes),
    image: image, seenImage: seenImage, appliedUntil: appliedUntil)
  if n.hasKey("appliedUids"):
    if n["appliedUids"].kind != JArray: fail(ctx & ": 'appliedUids' must be an array")
    for u in n["appliedUids"].elems:
      if u.kind != JString: fail(ctx & ": 'appliedUids' must hold strings")
      result.appliedUids.add u.getStr
  if n.hasKey("log"):
    if n["log"].kind != JArray: fail(ctx & ": 'log' must be an array")
    for i, d in n["log"].elems:
      result.log.add decodeDecision(d, ctx & ".log[" & $i & "]")

proc decode*(text: string): FloorDoc =
  ## Raises `FloorSchemaError` for a `schema` newer than ours (the caller must read
  ## nothing from it and never rewrite it), `FloorError` for anything else wrong.
  if text.len > MaxDocBytes: fail("the document is above the limit of " & $MaxDocBytes)
  var root: JsonNode
  try: root = parseJsonText(text)
  except CatchableError as e: fail("not JSON: " & e.msg)
  if root.kind != JObject or not root.hasKey("schema") or root["schema"].kind != JInt:
    fail("'schema' must be an integer")
  let schema = root["schema"].getInt
  if schema > SchemaVersion:
    raise newException(FloorSchemaError, "schema " & $schema & " is newer than " & $SchemaVersion)
  if schema < 1: fail("schema " & $schema & " is not known")
  let w = reqObj(root, "workload", "doc")
  let wns = reqStr(w, "namespace", "workload")
  let wkind = reqStr(w, "kind", "workload")
  let wname = reqStr(w, "name", "workload")
  result = FloorDoc(schema: schema, workload: WorkloadRef(namespace: wns, kind: wkind, name: wname))
  if result.workload.namespace.len == 0 or result.workload.kind.len == 0 or
     result.workload.name.len == 0:
    fail("workload: namespace, kind and name must not be empty")
  # The value is made before the table is touched: `t[key] = f()` copies the key
  # first, and when `f()` raises that copy leaks (the fuzz target f_floor found it,
  # Nim 2.4.0, 2026-12-16).
  for name, c in reqObj(root, "containers", "doc"):
    if c.kind != JObject: fail("containers." & name & " must be an object")
    let floor = decodeContainer(c, "containers." & name)
    result.containers[name] = floor
