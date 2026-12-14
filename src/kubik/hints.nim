## Hints for the descheduler: which pods could be moved off a node that is too busy,
## to which node, and what the move would (not) break. Pure: it only reads the
## topology and the numbers of use, and **never evicts anything**.
##
## A node is *hot* when the use of CPU or memory is at or above a threshold. The pods
## that could leave it are taken until the estimate falls below the threshold. A pod
## is a candidate only if it can be recreated elsewhere (it has a controller that is not
## a DaemonSet, a Job or a node), is not a static or critical pod, and its
## PodDisruptionBudget allows one more disruption. A target node must be ready, take the
## pod's node selector and taints, have room for its requests and its pod count, and stay
## below a ceiling after the move. Loads are the **numbers of use**, not requests; a node with a pod
## that has no number is `incomplete`: it may send pods away (its load is at least what is
## known) but never receives one.
##
## What is **not** checked is said in every hint (`notChecked`): node affinity, pod
## (anti-)affinity, topology spread constraints, and the zone or node affinity of
## volumes. A hint is a hint, not a plan.

import std/[algorithm, strutils, tables]
import ./[usage, topology]

type
  HintPolicy* = object
    high*: array[2, float] = [0.80, 0.80]    ## CPU and memory use of a node at or above which it is hot
    ceiling*: float = 0.70                   ## a target stays at or below this after the move
    maxPerNode*: int = 5
    criticalPriority*: int = 2000000000      ## system-cluster-critical and above are never moved
  Advice* = enum
    haAdvised, haCaution                     ## a caution is listed, but the pod does not blink
  Hint* = object
    pod*: PodRef
    node*, target*: string
    owner*: string                           ## "Deployment/web"
    resource*: string                        ## "CPU" or "memory": what is too high on the node
    amount*: float                           ## what the pod uses of it (cores or bytes)
    before*, after*: float                   ## the use of that resource on the node, a share of it
    advice*: Advice
    why*: seq[string]
    cautions*: seq[string]
  HintResult* = object
    hints*: seq[Hint]
    notes*: seq[string]
    notChecked*: seq[string]

const notCheckedList = ["node affinity", "pod affinity and anti-affinity", "topology spread constraints",
                        "the zone or node affinity of volumes"]

type NodeState = object
  info: NodeInfo
  used: array[2, float]                      ## the use of the pods that have a number
  requests: array[2, float]
  pods: int
  incomplete: bool

proc tolerates(t: Taint, tols: seq[Toleration]): bool =
  for x in tols:
    if x.key.len == 0 and x.op == "Exists": return true
    if x.key != t.key: continue
    if x.effect.len > 0 and x.effect != t.effect: continue
    if x.op == "Exists" or (x.op == "Equal" and x.value == t.value): return true

proc canHost(n: NodeState, p: PodInfo): string =
  ## "" when the node could take the pod by its selector, taints, readiness and pod count; else the reason.
  if not n.info.ready: return "not ready"
  if n.info.unschedulable: return "cordoned"
  for k, v in p.nodeSelector:
    if n.info.labels.getOrDefault(k, "\0") != v: return "node selector " & k & "=" & v
  for t in n.info.taints:
    if t.effect in ["NoSchedule", "NoExecute"] and not t.tolerates(p.tolerations): return "taint " & t.key
  if n.info.pods > 0 and n.pods + 1 > n.info.pods: return "no room for another pod"

proc frac(n: NodeState, what: int): float =
  let cap = if what == 0: n.info.cpu else: n.info.mem
  if cap <= 0: 0.0 else: n.used[what] / cap

proc never(p: PodInfo, pol: HintPolicy): string =
  ## Why a pod must never be moved by an eviction; "" when it can be.
  if p.mirror: return "a static pod"
  if p.terminating: return "already terminating"
  case p.ownerKind
  of "Pod": return "no controller recreates it"
  of "DaemonSet": return "a DaemonSet pod comes back to the same node"
  of "Job", "CronJob": return "a Job pod: an eviction fails the batch"
  of "Node": return "a node-owned pod"
  else: discard
  if p.priority >= pol.criticalPriority: return "a critical pod"

proc findHints*(topo: Topology, now: seq[PodUsage], pol: HintPolicy = HintPolicy()): HintResult =
  result.notChecked = @notCheckedList
  var usage = initTable[(string, string), PodUsage]()
  for u in now: usage[(u.id.ns, u.id.pod)] = u
  var nodes = initOrderedTable[string, NodeState]()
  for n in topo.nodes: nodes[n.name] = NodeState(info: n)
  var replicas = initCountTable[string]()
  for p in topo.pods:
    if p.phase != "Running": continue
    replicas.inc p.id.ns & "/" & p.ownerKind & "/" & p.ownerName
    if p.node notin nodes: continue
    var s = nodes[p.node]
    inc s.pods
    s.requests[0] += p.cpuReq
    s.requests[1] += p.memReq
    let u = usage.getOrDefault((p.id.ns, p.id.pod))
    if u.hasCpu: s.used[0] += u.cpu else: s.incomplete = true
    if u.hasMem: s.used[1] += u.mem else: s.incomplete = true
    nodes[p.node] = s
  if not topo.pdbsRead:
    result.notes.add "PodDisruptionBudgets could not be read: no hint is checked against them (all are cautions)."
  # the hottest nodes first
  var hot: seq[tuple[name: string, what: int, over: float]]
  for name, s in nodes:
    if not s.info.ready: continue
    for what in 0 .. 1:
      if s.frac(what) >= pol.high[what]: hot.add (name, what, s.frac(what))
  hot.sort(proc (a, b: tuple[name: string, what: int, over: float]): int = cmp(b.over, a.over))
  var moved = initTable[(string, string), bool]()
  var stuck = 0
  for h in hot:
    var moves = 0
    while nodes[h.name].frac(h.what) >= pol.high[h.what] and moves < pol.maxPerNode:
      let src = nodes[h.name]
      let excess = src.used[h.what] - pol.high[h.what] * (if h.what == 0: src.info.cpu else: src.info.mem)
      # the pods of this node that could go, with their use of the hot resource
      var cands: seq[tuple[p: PodInfo, use: float]]
      for p in topo.pods:
        if p.node != h.name or p.phase != "Running" or (p.id.ns, p.id.pod) in moved: continue
        if never(p, pol).len > 0: continue
        let u = usage.getOrDefault((p.id.ns, p.id.pod))
        let has = if h.what == 0: u.hasCpu else: u.hasMem
        if not has: continue
        var blocked = false
        for d in topo.pdbs:
          if d.selects(p) and d.disruptionsAllowed < 1: blocked = true
        if blocked: continue
        cands.add (p, if h.what == 0: u.cpu else: u.mem)
      if cands.len == 0: break
      cands.sort(proc (a, b: tuple[p: PodInfo, use: float]): int = cmp(a.use, b.use))
      # the smallest pod that closes the gap alone, else the largest
      var pick = cands[^1]
      for c in cands:
        if c.use >= excess: (pick = c; break)
      moved[(pick.p.id.ns, pick.p.id.pod)] = true
      # the best target: the lowest load after the move
      var best = ""
      var bestLoad = 2.0
      for name, t in nodes:
        if name == h.name or t.incomplete: continue
        if canHost(t, pick.p).len > 0: continue
        let u = usage.getOrDefault((pick.p.id.ns, pick.p.id.pod))
        let cpuAfter = (t.used[0] + u.cpu) / max(t.info.cpu, 1e-9)
        let memAfter = (t.used[1] + u.mem) / max(t.info.mem, 1e-9)
        if max(cpuAfter, memAfter) > pol.ceiling: continue
        if t.requests[0] + pick.p.cpuReq > t.info.cpu or t.requests[1] + pick.p.memReq > t.info.mem: continue
        if max(cpuAfter, memAfter) < bestLoad: (best = name; bestLoad = max(cpuAfter, memAfter))
      if best.len == 0:
        inc stuck
        continue
      inc moves
      let u = usage.getOrDefault((pick.p.id.ns, pick.p.id.pod))
      let before = src.frac(h.what)
      var s = nodes[h.name]
      s.used[0] -= u.cpu; s.used[1] -= u.mem
      s.requests[0] -= pick.p.cpuReq; s.requests[1] -= pick.p.memReq
      dec s.pods
      nodes[h.name] = s
      var t = nodes[best]
      t.used[0] += u.cpu; t.used[1] += u.mem
      t.requests[0] += pick.p.cpuReq; t.requests[1] += pick.p.memReq
      inc t.pods
      nodes[best] = t
      let resName = if h.what == 0: "CPU" else: "memory"
      var hint = Hint(pod: pick.p.id, node: h.name, target: best, owner: pick.p.ownerKind & "/" & pick.p.ownerName,
                      resource: resName, amount: pick.use, before: before, after: nodes[h.name].frac(h.what), advice: haAdvised)
      hint.why.add "node " & h.name & " uses " & $int(before * 100 + 0.5) & "% of its " & resName & "; the pod uses " &
                   (if h.what == 0: formatFloat(pick.use, ffDecimal, 2) & " cores" else: $int(pick.use / 1048576 + 0.5) & " MiB")
      hint.why.add "after the move it is at " & $int(hint.after * 100 + 0.5) & "%, and " & best & " stays at or below " & $int(pol.ceiling * 100) & "%"
      # what makes it a caution
      let key = pick.p.id.ns & "/" & pick.p.ownerKind & "/" & pick.p.ownerName
      if replicas.getOrDefault(key) < 2:
        hint.cautions.add "the only replica: the workload is down while it restarts"
      if pick.p.ownerKind == "StatefulSet":
        hint.cautions.add "a StatefulSet pod: it keeps its identity and volumes and restarts on another node"
      if pick.p.localStorage:
        hint.cautions.add "it has an emptyDir or hostPath volume: that data is lost"
      if pick.p.claims.len > 0:
        hint.cautions.add "it mounts a PersistentVolumeClaim: the volume may tie it to a node or a zone"
      if not topo.pdbsRead:
        hint.cautions.add "its PodDisruptionBudget could not be checked"
      if hint.cautions.len > 0: hint.advice = haCaution
      result.hints.add hint
  if stuck > 0:
    result.notes.add $stuck & " pod(s) on hot nodes could move, but no node can take them."
