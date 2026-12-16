## Where things are: the nodes and the pods of the cluster, read from the
## Kubernetes API (`/api/v1/nodes`, `/api/v1/pods`, paged). Numbers of use come
## from a `Usage` source; this module knows capacity, requests, owners and the
## labels and taints that a descheduler strategy needs.

import std/[json, strutils, tables, uri]
import ./[usage, metricsk8s, jsonsafe]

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
  ContainerSpec* = object
    name*, image*: string
    cpuReq*, cpuLim*: float              ## cores; 0 = not set
    memReq*, memLim*: float              ## bytes; 0 = not set
    restarts*: int                       ## `restartCount` of the pod's status
    sidecar*: bool                       ## a restartable init container
    runtime*: string                     ## what the environment says about a JVM or a Go runtime; "" = nothing
  PodInfo* = object
    id*: PodRef
    uid*: string                         ## metadata.uid: an eviction names it, so a pod that took the name later is not hit
    terminating*: bool                   ## has a deletionTimestamp: already on its way out
    node*: string                        ## "" while not scheduled
    phase*: string
    ownerKind*, ownerName*: string       ## a ReplicaSet of a Deployment reads as the Deployment; none: Pod, own name
    cpuReq*, cpuLim*, memReq*, memLim*: float   ## effective request, limit; 0 = not set
    priority*: int
    labels*: Table[string, string]
    nodeSelector*: Table[string, string]
    tolerations*: seq[Toleration]
    mirror*: bool                        ## a static pod: cannot be evicted
    containers*: seq[ContainerSpec]      ## the containers and the sidecars, each with its own numbers
    localStorage*: bool                  ## an emptyDir or a hostPath volume: its data is lost when the pod moves
    claims*: seq[string]                 ## names of the PersistentVolumeClaims it mounts
  Hpa* = object
    ns*, targetKind*, targetName*: string
    cpu*, mem*: bool                     ## it scales on this resource (also per container)
  Requirement* = object                  ## one `matchExpressions` entry of a selector
    key*, op*: string                    ## In, NotIn, Exists, DoesNotExist
    values*: seq[string]
  Pdb* = object                          ## a PodDisruptionBudget
    ns*, name*: string
    matchLabels*: Table[string, string]
    expressions*: seq[Requirement]
    disruptionsAllowed*: int             ## how many pods may be evicted now
  Topology* = object
    nodes*: seq[NodeInfo]
    pods*: seq[PodInfo]
    hpas*: seq[Hpa]
    hpasRead*: bool                      ## false: the HorizontalPodAutoscalers could not be listed (see `notes`)
    pdbs*: seq[Pdb]
    pdbsRead*: bool                      ## false: the PodDisruptionBudgets could not be listed (see `notes`)
    notes*: seq[string]                  ## what could not be read (e.g. ReplicaSets); the screen shows it

proc str(n: JsonNode, key: string): string =
  if n.kind == JObject and n.hasKey(key) and n[key].kind == JString: n[key].getStr else: ""

proc field(n: JsonNode, keys: varargs[string]): JsonNode =
  # `result = n` first and `return newJNull()` later leaks `n` in Nim 2.4.0 with ORC:
  # readTopology leaked every document it read (found by the fuzz target f_topology,
  # 2026-12-16). A local variable does not.
  var cur = n
  for k in keys:
    if cur.kind != JObject or not cur.hasKey(k): return newJNull()
    cur = cur[k]
  cur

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
  try: result = parseJsonText(r.body)
  except JsonParsingError: raise newException(SourceError, "kubernetes API: not JSON for " & path.split('?')[0])

const MaxPages = 1000     ## pages of one list (500 items each): a server that never stops is an error

iterator pages(fetch: Fetch, path: string, limit = 500): JsonNode =
  ## The items of a list, page by page (`limit` and `continue`).
  var cont = ""
  var n = 0
  while true:
    inc n
    if n > MaxPages:
      raise newException(SourceError, "kubernetes API: more than " & $MaxPages & " pages for " & path)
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

proc controllerOf(meta: JsonNode): tuple[kind, name: string] =
  ## The controlling owner reference, if there is one.
  for o in elems(field(meta, "ownerReferences")):
    if o.hasKey("controller") and not o["controller"].getBool: continue
    return (str(o, "kind"), str(o, "name"))

type ReplicaSetOwners* = Table[string, string]   ## "namespace/name" of a ReplicaSet -> its Deployment

proc replicaSetOwners*(items: seq[JsonNode]): ReplicaSetOwners =
  ## Only a ReplicaSet whose controller is a Deployment is listed; a standalone
  ## one (or one of anything else) is not, and keeps its own identity.
  for rs in items:
    let meta = field(rs, "metadata")
    let c = controllerOf(meta)
    if c.kind == "Deployment":
      result[str(meta, "namespace") & "/" & str(meta, "name")] = c.name

proc podTotal(spec: JsonNode, section, res: string): float =
  ## What the scheduler adds up (resourcehelper.PodRequests): all containers,
  ## plus the restartable init containers (sidecars), which run beside them;
  ## an init container that runs alone counts with the sidecars started before
  ## it, and the pod needs the larger of the two. Pod-level resources replace
  ## the sum; overhead is added.
  var total = 0.0
  for c in elems(field(spec, "containers")):
    total += qty(field(c, "resources", section), res)
  var sidecars = 0.0
  var initPeak = 0.0
  for c in elems(field(spec, "initContainers")):
    let r = qty(field(c, "resources", section), res)
    if str(c, "restartPolicy") == "Always":
      total += r
      sidecars += r
      initPeak = max(initPeak, sidecars)
    else:
      initPeak = max(initPeak, r + sidecars)
  result = max(total, initPeak)
  let podLevel = field(spec, "resources", section)
  if podLevel.kind == JObject and podLevel.hasKey(res): result = qty(podLevel, res)
  result += qty(field(spec, "overhead"), res)

proc allLimited(spec: JsonNode, res: string): bool =
  ## A pod has a limit only when every container that keeps running (the
  ## containers and the sidecars) has one, or the pod itself has one.
  let podLevel = field(spec, "resources", "limits")
  if podLevel.kind == JObject and podLevel.hasKey(res): return true
  var any = false
  for c in elems(field(spec, "containers")):
    any = true
    if qty(field(c, "resources", "limits"), res) == 0: return false
  for c in elems(field(spec, "initContainers")):
    if str(c, "restartPolicy") == "Always" and qty(field(c, "resources", "limits"), res) == 0: return false
  any

proc runtimeNote(c: JsonNode): string =
  ## From the names of the environment variables only; no metric, no guess from the image.
  var jvm, go: seq[string]
  for e in elems(field(c, "env")):
    let n = str(e, "name")
    if n in ["JAVA_TOOL_OPTIONS", "JDK_JAVA_OPTIONS", "JAVA_OPTS"]: jvm.add n
    elif n in ["GOMEMLIMIT", "GOGC"]: go.add n
  if jvm.len > 0:
    result = "JVM options are set (" & jvm.join(", ") & "): change -Xmx or MaxRAMPercentage together with the memory limit"
  if go.len > 0:
    if result.len > 0: result.add "; "
    result.add "Go runtime settings are set (" & go.join(", ") & "): change them together with the memory limit"

proc containerSpecs(p: JsonNode): seq[ContainerSpec] =
  let spec = field(p, "spec")
  var restarts: Table[string, int]
  for key in ["containerStatuses", "initContainerStatuses"]:
    for s in elems(field(p, "status", key)):
      restarts[str(s, "name")] = field(s, "restartCount").getInt
  for (key, sidecarsOnly) in [("initContainers", true), ("containers", false)]:
    for c in elems(field(spec, key)):
      let sidecar = sidecarsOnly
      if sidecarsOnly and str(c, "restartPolicy") != "Always": continue   # an init container that ends
      let name = str(c, "name")
      result.add ContainerSpec(
        name: name, image: str(c, "image"), sidecar: sidecar,
        cpuReq: qty(field(c, "resources", "requests"), "cpu"), cpuLim: qty(field(c, "resources", "limits"), "cpu"),
        memReq: qty(field(c, "resources", "requests"), "memory"), memLim: qty(field(c, "resources", "limits"), "memory"),
        restarts: restarts.getOrDefault(name), runtime: runtimeNote(c))

proc parsePod*(p: JsonNode, replicaSets = ReplicaSetOwners()): PodInfo =
  let meta = field(p, "metadata")
  let spec = field(p, "spec")
  result.id = PodRef(ns: str(meta, "namespace"), pod: str(meta, "name"))
  result.uid = str(meta, "uid")
  result.terminating = str(meta, "deletionTimestamp").len > 0
  result.node = str(spec, "nodeName")
  result.phase = str(field(p, "status"), "phase")
  result.priority = field(spec, "priority").getInt
  result.labels = strTable(field(meta, "labels"))
  result.nodeSelector = strTable(field(spec, "nodeSelector"))
  result.mirror = field(meta, "annotations").kind == JObject and field(meta, "annotations").hasKey("kubernetes.io/config.mirror")
  result.ownerKind = "Pod"
  result.ownerName = result.id.pod
  let c = controllerOf(meta)
  if c.kind.len > 0:
    result.ownerKind = c.kind
    result.ownerName = c.name
    if c.kind == "ReplicaSet":
      let d = replicaSets.getOrDefault(result.id.ns & "/" & c.name)
      if d.len > 0: (result.ownerKind, result.ownerName) = ("Deployment", d)
  for t in elems(field(spec, "tolerations")):
    result.tolerations.add Toleration(key: str(t, "key"), op: (if str(t, "operator").len > 0: str(t, "operator") else: "Equal"),
                                     value: str(t, "value"), effect: str(t, "effect"))
  result.cpuReq = podTotal(spec, "requests", "cpu")
  result.memReq = podTotal(spec, "requests", "memory")
  result.cpuLim = if allLimited(spec, "cpu"): podTotal(spec, "limits", "cpu") else: 0.0
  result.memLim = if allLimited(spec, "memory"): podTotal(spec, "limits", "memory") else: 0.0
  result.containers = containerSpecs(p)
  for v in elems(field(spec, "volumes")):
    if v.hasKey("emptyDir") or v.hasKey("hostPath"): result.localStorage = true
    if v.hasKey("persistentVolumeClaim"): result.claims.add str(field(v, "persistentVolumeClaim"), "claimName")

proc parseHpa*(h: JsonNode): Hpa =
  let meta = field(h, "metadata")
  result.ns = str(meta, "namespace")
  result.targetKind = str(field(h, "spec", "scaleTargetRef"), "kind")
  result.targetName = str(field(h, "spec", "scaleTargetRef"), "name")
  for m in elems(field(h, "spec", "metrics")):
    let name = case str(m, "type")
      of "Resource": str(field(m, "resource"), "name")
      of "ContainerResource": str(field(m, "containerResource"), "name")
      else: ""
    if name == "cpu": result.cpu = true
    elif name == "memory": result.mem = true

proc hpaOf*(t: Topology, p: PodInfo): tuple[cpu, mem: bool] =
  ## Does an HPA scale the workload of this pod on CPU or memory?
  for h in t.hpas:
    if h.ns == p.id.ns and h.targetKind == p.ownerKind and h.targetName == p.ownerName:
      if h.cpu: result.cpu = true
      if h.mem: result.mem = true

proc parsePdb*(d: JsonNode): Pdb =
  let meta = field(d, "metadata")
  result.ns = str(meta, "namespace")
  result.name = str(meta, "name")
  let sel = field(d, "spec", "selector")
  result.matchLabels = strTable(field(sel, "matchLabels"))
  for e in elems(field(sel, "matchExpressions")):
    var r = Requirement(key: str(e, "key"), op: str(e, "operator"))
    for v in elems(field(e, "values")): r.values.add v.getStr
    result.expressions.add r
  result.disruptionsAllowed = field(d, "status", "disruptionsAllowed").getInt

proc selects*(d: Pdb, p: PodInfo): bool =
  ## Does the budget's selector match the pod's labels (same namespace)? An empty selector selects every pod.
  if d.ns != p.id.ns: return false
  for k, v in d.matchLabels:
    if p.labels.getOrDefault(k, "\0") != v: return false
  for e in d.expressions:
    let has = e.key in p.labels
    let val = p.labels.getOrDefault(e.key)
    case e.op
    of "In": (if not (has and val in e.values): return false)
    of "NotIn": (if has and val in e.values: return false)
    of "Exists": (if not has: return false)
    of "DoesNotExist": (if has: return false)
    else: return false                    # an operator we do not know: do not claim a match
  true

proc readTopology*(fetch: Fetch): Topology =
  ## Nodes and the pods that still count (not Succeeded, not Failed). The
  ## Deployment of a pod comes from the ReplicaSet's own owner reference; if
  ## the ReplicaSets cannot be listed, pods keep the ReplicaSet as their owner
  ## and a note says so.
  for n in pages(fetch, "/api/v1/nodes"): result.nodes.add parseNode(n)
  var rs: ReplicaSetOwners
  try:
    var items: seq[JsonNode]
    for r in pages(fetch, "/apis/apps/v1/replicasets"): items.add r
    rs = replicaSetOwners(items)
  except SourceError as e:
    result.notes.add "ReplicaSets not read, pods are grouped by ReplicaSet: " & e.msg
  try:
    for h in pages(fetch, "/apis/autoscaling/v2/horizontalpodautoscalers"): result.hpas.add parseHpa(h)
    result.hpasRead = true
  except SourceError as e:
    result.notes.add "HorizontalPodAutoscalers not read, a recommendation cannot tell if an HPA scales a workload: " & e.msg
  try:
    for d in pages(fetch, "/apis/policy/v1/poddisruptionbudgets"): result.pdbs.add parsePdb(d)
    result.pdbsRead = true
  except SourceError as e:
    result.notes.add "PodDisruptionBudgets not read, an eviction cannot be checked against them: " & e.msg
  for p in pages(fetch, "/api/v1/pods"):
    let pod = parsePod(p, rs)
    if pod.phase notin ["Succeeded", "Failed"]: result.pods.add pod
