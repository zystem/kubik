## Where things are: the nodes and the pods of the cluster, read from the
## Kubernetes API (`/api/v1/nodes`, `/api/v1/pods`, paged). Numbers of use come
## from a `Usage` source; this module knows capacity, requests, owners and the
## labels and taints that a descheduler strategy needs.

import std/[json, strutils, tables, uri]
import ./[usage, metricsk8s]

type
  Taint* = object
    key*, value*, effect*: string
  Toleration* = object
    key*, op*, value*, effect*: string   ## an empty `key` with op Exists tolerates everything
  NodeInfo* = object
    name*: string
    cpu*, mem*: float                    ## allocatable: cores, bytes
    pods*: int                           ## allocatable pod count
    ready*, unschedulable*: bool
    labels*: Table[string, string]
    taints*: seq[Taint]
  PodInfo* = object
    id*: PodRef
    node*: string                        ## "" while not scheduled
    phase*: string
    ownerKind*, ownerName*: string       ## a ReplicaSet of a Deployment reads as the Deployment; none: Pod, own name
    cpuReq*, cpuLim*, memReq*, memLim*: float   ## effective request, limit; 0 = not set
    priority*: int
    labels*: Table[string, string]
    nodeSelector*: Table[string, string]
    tolerations*: seq[Toleration]
    mirror*: bool                        ## a static pod: cannot be evicted
  Topology* = object
    nodes*: seq[NodeInfo]
    pods*: seq[PodInfo]

proc str(n: JsonNode, key: string): string =
  if n.kind == JObject and n.hasKey(key) and n[key].kind == JString: n[key].getStr else: ""

proc field(n: JsonNode, keys: varargs[string]): JsonNode =
  result = n
  for k in keys:
    if result.kind != JObject or not result.hasKey(k): return newJNull()
    result = result[k]

proc elems(n: JsonNode): seq[JsonNode] =
  if n.kind == JArray: n.elems else: @[]

proc strTable(n: JsonNode): Table[string, string] =
  if n.kind == JObject:
    for k, v in n: result[k] = v.getStr

proc qty(n: JsonNode, key: string): float =
  let s = str(n, key)
  if s.len > 0: quantity(s) else: 0.0

proc get(fetch: Fetch, path: string): JsonNode =
  var r: Reply
  try: r = fetch(path)
  except CatchableError as e: raise newException(SourceError, "kubernetes API: " & e.msg)
  if r.code != 200:
    raise newException(SourceError, "kubernetes API: HTTP " & $r.code & " for " & path.split('?')[0] &
                       ": " & r.body[0 ..< min(r.body.len, 200)])
  try: result = parseJson(r.body)
  except JsonParsingError: raise newException(SourceError, "kubernetes API: not JSON for " & path.split('?')[0])

iterator pages(fetch: Fetch, path: string, limit = 500): JsonNode =
  ## The items of a list, page by page (`limit` and `continue`).
  var cont = ""
  while true:
    let q = path & "?limit=" & $limit & (if cont.len > 0: "&continue=" & encodeUrl(cont) else: "")
    let doc = get(fetch, q)
    if doc.kind != JObject or not doc.hasKey("items") or doc["items"].kind != JArray:
      raise newException(SourceError, "kubernetes API: unexpected answer for " & path)
    for it in doc["items"]: yield it
    cont = str(field(doc, "metadata"), "continue")
    if cont.len == 0: break

proc parseNode*(n: JsonNode): NodeInfo =
  let alloc = field(n, "status", "allocatable")
  result.name = str(field(n, "metadata"), "name")
  result.cpu = qty(alloc, "cpu")
  result.mem = qty(alloc, "memory")
  result.pods = (try: parseInt(str(alloc, "pods")) except ValueError: 0)
  result.unschedulable = field(n, "spec", "unschedulable").getBool
  result.labels = strTable(field(n, "metadata", "labels"))
  for c in elems(field(n, "status", "conditions")):
    if str(c, "type") == "Ready": result.ready = str(c, "status") == "True"
  for t in elems(field(n, "spec", "taints")):
    result.taints.add Taint(key: str(t, "key"), value: str(t, "value"), effect: str(t, "effect"))

proc deploymentOf(replicaSet: string): string =
  ## "web-7d9f8c6b5" -> "web"; a name without a hash stays a ReplicaSet (""): the hash has no dash.
  let i = replicaSet.rfind('-')
  if i > 0 and i < replicaSet.high and replicaSet[i + 1 .. ^1].allCharsInSet(Letters + Digits): replicaSet[0 ..< i] else: ""

proc parsePod*(p: JsonNode): PodInfo =
  let meta = field(p, "metadata")
  let spec = field(p, "spec")
  result.id = PodRef(ns: str(meta, "namespace"), pod: str(meta, "name"))
  result.node = str(spec, "nodeName")
  result.phase = str(field(p, "status"), "phase")
  result.priority = field(spec, "priority").getInt
  result.labels = strTable(field(meta, "labels"))
  result.nodeSelector = strTable(field(spec, "nodeSelector"))
  result.mirror = field(meta, "annotations").kind == JObject and field(meta, "annotations").hasKey("kubernetes.io/config.mirror")
  result.ownerKind = "Pod"
  result.ownerName = result.id.pod
  for o in elems(field(meta, "ownerReferences")):
    if o.hasKey("controller") and not o["controller"].getBool: continue
    let kind = str(o, "kind")
    let name = str(o, "name")
    if kind == "ReplicaSet" and deploymentOf(name).len > 0:
      result.ownerKind = "Deployment"
      result.ownerName = deploymentOf(name)
    else:
      result.ownerKind = kind
      result.ownerName = name
    break
  for t in elems(field(spec, "tolerations")):
    result.tolerations.add Toleration(key: str(t, "key"), op: (if str(t, "operator").len > 0: str(t, "operator") else: "Equal"),
                                     value: str(t, "value"), effect: str(t, "effect"))
  # effective request: the larger of (sum of containers) and (the largest init container)
  for (res, isMem) in [("cpu", false), ("memory", true)]:
    var sumReq, sumLim, initReq, initLim = 0.0
    var limitedAll = true
    for c in elems(field(spec, "containers")):
      sumReq += qty(field(c, "resources", "requests"), res)
      let l = qty(field(c, "resources", "limits"), res)
      sumLim += l
      if l == 0: limitedAll = false
    for c in elems(field(spec, "initContainers")):
      initReq = max(initReq, qty(field(c, "resources", "requests"), res))
      initLim = max(initLim, qty(field(c, "resources", "limits"), res))
    let req = max(sumReq, initReq)
    let lim = if limitedAll: max(sumLim, initLim) else: 0.0   # one container without a limit: the pod has none
    if isMem: (result.memReq, result.memLim) = (req, lim) else: (result.cpuReq, result.cpuLim) = (req, lim)

proc readTopology*(fetch: Fetch): Topology =
  ## Nodes and the pods that still count (not Succeeded, not Failed).
  for n in pages(fetch, "/api/v1/nodes"): result.nodes.add parseNode(n)
  for p in pages(fetch, "/api/v1/pods"):
    let pod = parsePod(p)
    if pod.phase notin ["Succeeded", "Failed"]: result.pods.add pod
