## Puts together the input of the recommendation engine: the containers of the live
## pods (topology), what a source knows of each (`ContainerStats`), the OOM floors,
## and the HPAs. Pure: the caller reads the sources and passes the results.
##
## The unit is a **container of a workload** (for example `app` of the Deployment
## `cart`), not a pod: replicas are merged, so one recommendation is shown for a
## workload. The numbers of the replicas are merged as follows: the replica that has
## the longest history is the representative (its requests, limits, coverage and
## history are used); the quantile, the peaks, the throttling and the PSI are the
## largest over the replicas that have the number; restarts the largest. A rollout
## makes every replica young, so a workload may have no number for a while: that is
## said, never guessed (the history of a workload across its pods is not read yet).

import std/[algorithm, tables]
import ./[usage, topology, floorstore, floorclient, recommend]

type
  WorkloadContainer* = object
    workload*: WorkloadRef
    container*: string
    replicas*: int                       ## live pods that were merged
    sidecar*: bool
    input*: ContainerInput               ## `input.id` is the representative pod
  Collected* = object
    items*: seq[WorkloadContainer]
    notes*: seq[string]                  ## what the user must know about the data (unreadable sources, skipped pods)

proc merge(into: var ContainerInput, other: ContainerInput) =
  into.cpuQuantile = max(into.cpuQuantile, other.cpuQuantile)
  into.cpuPeak = max(into.cpuPeak, other.cpuPeak)
  into.memPeak = max(into.memPeak, other.memPeak)
  into.throttleRatio = max(into.throttleRatio, other.throttleRatio)
  into.psiCpuWaiting = max(into.psiCpuWaiting, other.psiCpuWaiting)
  into.restarts = max(into.restarts, other.restarts)
  into.hasCpu = into.hasCpu or other.hasCpu
  into.hasMem = into.hasMem or other.hasMem
  into.hasThrottle = into.hasThrottle or other.hasThrottle
  into.hasPsi = into.hasPsi or other.hasPsi
  into.runtimeNote = if into.runtimeNote.len > 0: into.runtimeNote else: other.runtimeNote

proc buildInputs*(topo: Topology, stats: Table[PodRef, ContainerStats], floors: ListResult,
                  windowSeconds: int): Collected =
  ## One entry for each (workload, container) of the live pods. Static (mirror) pods
  ## and pods that do not run are left out.
  if windowSeconds <= 0: raise newException(ValueError, "the window must be positive")
  if floors.error.len > 0:
    result.notes.add "The store of OOM floors could not be read (" & floors.error &
                     "): no memory request is recommended below the current one."
  if not topo.hpasRead:
    result.notes.add "The HPAs could not be listed: no CPU request is recommended, because one may scale on CPU."
  var skippedMirror = 0
  var groups = initOrderedTable[string, WorkloadContainer]()
  for pod in topo.pods:
    if pod.phase != "Running": continue
    if pod.mirror:
      inc skippedMirror
      continue
    let w = WorkloadRef(namespace: pod.id.ns, kind: pod.ownerKind, name: pod.ownerName)
    let hpa = topo.hpaOf(pod)
    let loaded = if floors.error.len > 0: Loaded(state: lsUnreadable) else: floors.find(w)
    for c in pod.containers:
      let id = PodRef(ns: pod.id.ns, pod: pod.id.pod, container: c.name)
      let s = stats.getOrDefault(id, ContainerStats(windowSeconds: windowSeconds))
      var inp = ContainerInput(
        id: id, cpuReq: c.cpuReq, cpuLim: c.cpuLim, memReq: int64(c.memReq), memLim: int64(c.memLim),
        historySeconds: s.historySeconds, coverage: s.coverage, windowSeconds: windowSeconds,
        hasCpu: s.hasCpu, cpuQuantile: s.cpuQuantile, cpuPeak: s.cpuPeak,
        hasMem: s.hasMem, memPeak: s.memPeak,
        hasThrottle: s.hasThrottle, throttleRatio: s.throttleRatio,
        hasPsi: s.hasPsi, psiCpuWaiting: s.psiCpuWaiting,
        restarts: c.restarts, hpaCpu: hpa.cpu, hpaMem: hpa.mem, hpaUnknown: not topo.hpasRead,
        runtimeNote: c.runtime)
      case loaded.state
      of lsOk:
        if c.name in loaded.doc.containers: inp.floor = loaded.doc.containers[c.name].floorBytes
      of lsAbsent: discard
      of lsUnreadable, lsNewerSchema: inp.floorUnreadable = true
      let key = w.namespace & "/" & w.kind & "/" & w.name & "/" & c.name
      if key notin groups:
        groups[key] = WorkloadContainer(workload: w, container: c.name, replicas: 1,
                                        sidecar: c.sidecar, input: inp)
      else:
        var g = groups[key]
        inc g.replicas
        # the replica with the longest history speaks for the rest; the others add their peaks
        if inp.historySeconds > g.input.historySeconds:
          var rep = inp
          rep.merge(g.input)
          g.input = rep
        else:
          g.input.merge(inp)
        groups[key] = g
  for g in groups.values: result.items.add g
  result.items.sort(proc (a, b: WorkloadContainer): int =
    cmp((a.workload.namespace, a.workload.kind, a.workload.name, a.container),
        (b.workload.namespace, b.workload.kind, b.workload.name, b.container)))
  if skippedMirror > 0:
    result.notes.add $skippedMirror & " static pod(s) left out: they cannot be changed through the API."

proc recommendations*(c: Collected, p: Policy = Policy()): seq[Recommendation] =
  ## The advice for each item, with the QoS check done for the pods of one workload.
  ## Containers of one workload are judged together, so the QoS class is that of the pod.
  var i = 0
  while i < c.items.len:
    var j = i
    while j < c.items.len and c.items[j].workload == c.items[i].workload: inc j
    var group: seq[ContainerInput]
    for k in i ..< j: group.add c.items[k].input
    result.add recommend(group, p)
    i = j
