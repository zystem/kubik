## What the screen shows, made from the topology and the numbers of use: for each
## node, the pods that run on it as strips (CPU and memory), and how much of the
## node is used. Pure: no network and no terminal.
##
## A pod whose use is not known (the source gave no number) is **not drawn and not
## counted as zero**; it is counted in `noCpu` / `noMem`, and the screen says how
## many there are.

import std/[algorithm, tables]
import ./[usage, topology, strips]

type
  NodeView* = object
    name*: string
    ready*: bool
    capacity*: array[2, float]           ## allocatable CPU in cores, memory in bytes
    used*: array[2, float]               ## the share used by the pods that have a number, not clamped
    pods*: array[2, seq[Pod]]            ## biggest first
    podCount*: int                       ## pods scheduled on the node
    noCpu*, noMem*: int                  ## pods with no number of that kind

proc nodeViews*(topo: Topology, now: seq[PodUsage], evict: seq[PodRef] = @[]): seq[NodeView] =
  ## `evict`: the pods that the descheduler hints advise to move; their strips blink.
  var byPod = initTable[(string, string), PodUsage]()
  for u in now: byPod[(u.id.ns, u.id.pod)] = u
  var flagged = initTable[(string, string), bool]()
  for e in evict: flagged[(e.ns, e.pod)] = true
  var index = initTable[string, int]()
  for n in topo.nodes:
    index[n.name] = result.len
    result.add NodeView(name: n.name, ready: n.ready, capacity: [n.cpu, n.mem])
  for p in topo.pods:
    if p.node.len == 0 or p.node notin index: continue
    var v = result[index[p.node]]
    inc v.podCount
    let u = byPod.getOrDefault((p.id.ns, p.id.pod), PodUsage(id: p.id))
    let requests = [p.cpuReq, p.memReq]
    let value = [u.cpu, u.mem]
    for what in 0 .. 1:
      let has = if what == 0: u.hasCpu else: u.hasMem
      if not has:
        if what == 0: inc v.noCpu else: inc v.noMem
        continue
      v.pods[what].add Pod(name: p.id.pod, value: value[what],
                           fill: if requests[what] > 0: clamp(value[what] / requests[what], 0.0, 1.0) else: 0.0,
                           evict: (p.id.ns, p.id.pod) in flagged)
      v.used[what] += value[what]
    result[index[p.node]] = v
  for v in result.mitems:
    for what in 0 .. 1:
      v.pods[what].sort(proc (a, b: Pod): int = cmp(b.value, a.value))
      if v.capacity[what] > 0: v.used[what] = v.used[what] / v.capacity[what]
  result.sort(proc (a, b: NodeView): int = cmp(a.name, b.name))

proc noData*(vs: seq[NodeView]): tuple[cpu, mem: int] =
  for v in vs:
    result.cpu += v.noCpu
    result.mem += v.noMem
