## Lowering an OOM floor by the user's button (rule 3 of docs/design-oom-floor-store.md).
##
## The user says "the new code uses less". The new floor is **what was measured after the floor
## was set**: the largest working set of the live pods of the workload since `setAt`. Nothing is
## lowered without a measurement, and never to a number that is not below the floor. Two steps, so
## the screen can ask in between: `planLower` reads and measures (nothing is written), `lowerFloor`
## writes through `FloorStore.update`, which reads the document again and applies the rule to it.

import std/[tables, json, httpcore]
import ./[usage, topology, floorstore, floorclient, ringprom, jsonsafe]

const
  MinSecondsSinceFloor* = 86400            ## less than a day of data after the floor is no evidence

type
  LowerPlan* = object
    ok*: bool
    reason*: string                        ## when not `ok`: why, for the status line
    workload*: WorkloadRef
    container*: string
    floor*, measured*: int64               ## bytes
    sinceSeconds*: int                     ## how long ago the floor was set
    pods*: int                             ## live pods that were measured
  LowerOutcome* = enum
    loLowered, loNothing, loFailed
  LowerResult* = object
    outcome*: LowerOutcome
    message*: string

proc refuse(w: WorkloadRef, container, reason: string): LowerPlan =
  LowerPlan(ok: false, workload: w, container: container, reason: reason)

proc mib(b: int64): string = $(b div (1024 * 1024)) & " MiB"

proc planLower*(fetch: Fetch, prom: PromConfig, store: FloorStore, topo: Topology,
                w: WorkloadRef, container: string, now: int64): LowerPlan =
  let l = store.load(w)
  case l.state
  of lsUnreadable, lsNewerSchema: return refuse(w, container, "the stored floor cannot be read (" & l.detail & ")")
  of lsAbsent: return refuse(w, container, "there is no stored floor for this workload")
  of lsOk: discard
  if container notin l.doc.containers:
    return refuse(w, container, "there is no stored floor for container '" & container & "'")
  let c = l.doc.containers[container]
  let since = int(now - c.setAt)
  if since < MinSecondsSinceFloor:
    return refuse(w, container, "the floor was set less than a day ago: too little was measured since")
  var peaks: Table[PodRef, float]
  try: peaks = peakMemory(fetch, prom, since)
  except SourceError as e: return refuse(w, container, "could not measure: " & e.msg)
  var best = 0.0
  var pods = 0
  for p in topo.pods:
    if p.id.ns != w.namespace or p.ownerKind != w.kind or p.ownerName != w.name: continue
    let key = PodRef(ns: p.id.ns, pod: p.id.pod, container: container)
    if key in peaks:
      inc pods
      best = max(best, peaks[key])
  if pods == 0 or best <= 0:
    return refuse(w, container, "no measurement of the live pods since the floor was set")
  let measured = int64(best)
  if measured >= c.floorBytes:
    return refuse(w, container, "the peak since then, " & mib(measured) & ", is not below the floor, " & mib(c.floorBytes))
  LowerPlan(ok: true, workload: w, container: container, floor: c.floorBytes, measured: measured,
            sinceSeconds: since, pods: pods)

proc whoAmI*(send: Send): string =
  ## The user's name from `SelfSubjectReview` (Kubernetes 1.28+); "unknown" when it cannot be had,
  ## never a guess.
  try:
    let r = send(HttpPost, "/apis/authentication.k8s.io/v1/selfsubjectreviews",
                 $(%*{"apiVersion": "authentication.k8s.io/v1", "kind": "SelfSubjectReview"}))
    if r.code in [200, 201]:
      let name = at(parseJsonText(r.body), "status", "userInfo", "username").getStr
      if name.len > 0: return name
  except CatchableError: discard
  "unknown"

proc lowerFloor*(store: FloorStore, plan: LowerPlan, by: string, now: int64,
                 settings = Settings()): LowerResult =
  ## Writes the plan. The stored document is read again and `lowerByButton` is applied to it, so
  ## a floor that was raised or lowered by someone else in the meantime is not overwritten blindly.
  let measured = plan.measured
  let container = plan.container
  let r = store.update(plan.workload, proc (d: var FloorDoc): bool =
    lowerByButton(d, container, measured, by, now, settings))
  case r.outcome
  of uoWritten:
    LowerResult(outcome: loLowered, message: "lowered " & plan.workload.name & "/" & container & " floor from " &
                mib(plan.floor) & " to " & mib(plan.measured) & " (by " & by & ")")
  of uoUnchanged:
    LowerResult(outcome: loNothing, message: "nothing lowered: the stored floor is not above " & mib(plan.measured) & " any more")
  of uoRefused: LowerResult(outcome: loFailed, message: "not lowered: the stored floor cannot be read (" & r.detail & ")")
  of uoConflicts: LowerResult(outcome: loFailed, message: "not lowered: the floor kept changing, tried " & $r.tries & " times")
  of uoDenied: LowerResult(outcome: loFailed, message: "not lowered: " & r.detail)
  of uoFailed: LowerResult(outcome: loFailed, message: "not lowered: " & r.detail)

proc sinceText*(plan: LowerPlan): string =
  ## "13 d" for the question on the screen.
  $(plan.sinceSeconds div 86400) & " d"
