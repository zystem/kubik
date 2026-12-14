## The recommendations for requests and limits of the containers of a pod.
## Pure: no network, no clock. The caller gathers the numbers (from a source of
## usage, from the Kubernetes API, from the store of floors) into a
## `ContainerInput`, and this module decides. Every number comes with the
## reasons in plain words; where the data is too thin there is **no number**
## (`vWithheld`), never a small one. Rules and defaults: docs/recommendation-rules.md.

import std/[math, strutils]
import ./usage

const
  MiB* = 1024'i64 * 1024
  GiB* = 1024 * MiB

type
  CpuLimitPolicy* = enum
    clNone     ## recommend no CPU limit (the default: a limit does not reduce throttling)
    clKeep     ## keep a limit that is set, and raise it when the container is throttled
  MemLimitPolicy* = enum
    mlEqualRequest   ## memory limit = memory request (memory cannot be compressed)
    mlKeep           ## keep the limit; raise it only when the request would pass it

  Policy* = object
    cpuQuantile*: float = 0.95          ## the caller reads this quantile; here for the reasons
    cpuMargin*: float = 1.1
    memBuffer*: float = 1.15
    minCpu*: float = 0.01               ## cores
    minMem*: int64 = 32 * MiB
    minHistorySeconds*: int = 7 * 86400
    minCoverage*: float = 0.8
    deadband*: float = 0.10             ## a change smaller than this share is "keep"
    cpuLimit*: CpuLimitPolicy = clNone
    memLimit*: MemLimitPolicy = mlEqualRequest
    throttleThreshold*: float = 0.05    ## share of throttled periods
    psiThreshold*: float = 0.05         ## seconds waiting for CPU per second
    crashLoopRestarts*: int = 5
    largeDrop*: float = 0.25            ## below this share of the current value: say so

  ContainerInput* = object
    id*: PodRef                         ## namespace, pod, container
    cpuReq*, cpuLim*: float             ## cores; 0 = not set
    memReq*, memLim*: int64             ## bytes; 0 = not set
    historySeconds*: int                ## how long data of this container exists (0 = none)
    coverage*: float                    ## seen share of the samples that the window should hold, 0..1
    windowSeconds*: int                 ## the window the numbers below were read over
    hasCpu*: bool
    cpuQuantile*, cpuPeak*: float       ## cores
    hasMem*: bool
    memPeak*: int64                     ## bytes: the largest working set of the window
    hasThrottle*: bool
    throttleRatio*: float               ## the worst share of throttled periods, 0..1
    hasPsi*: bool
    psiCpuWaiting*: float               ## seconds waiting for CPU per second
    restarts*: int                      ## in the window
    floor*: int64                       ## the OOM floor (0 = none)
    floorUnreadable*: bool              ## the store of floors could not be read
    hpaCpu*, hpaMem*: bool              ## an HPA scales on this resource
    hpaUnknown*: bool                   ## the HPAs could not be listed: nobody knows if one scales on CPU
    runtimeNote*: string                ## e.g. "JVM: change -Xmx with the limit"

  Verdict* = enum
    vKeep      ## close enough, or nothing to change
    vRaise
    vLower
    vSet       ## there is no value now and one is recommended
    vUnset     ## remove the value
    vWithheld  ## no number: the reasons say why

  Advice* = object
    value*: float                       ## cores or bytes; meaningless for vWithheld and vUnset
    verdict*: Verdict
    why*: seq[string]

  Recommendation* = object
    id*: PodRef
    cpuReq*, cpuLim*, memReq*, memLim*: Advice
    warnings*: seq[string]              ## effects the user must see (QoS, large drops, runtimes)

# ---- words ----

proc fmtCpu*(c: float): string =
  if c <= 0: "none"
  elif c < 1: $int(round(c * 1000)) & "m"
  else: formatFloat(c, ffDecimal, 2).strip(leading = false, chars = {'0'}).strip(leading = false, chars = {'.'})

proc fmtMem*(b: float): string =
  if b <= 0: "none"
  elif b >= float(GiB): formatFloat(b / float(GiB), ffDecimal, 2) & " GiB"
  else: $int(round(b / float(MiB))) & " MiB"

proc days(seconds: int): string = formatFloat(float(seconds) / 86400.0, ffDecimal, 1) & " d"

proc roundUpCpu(c: float): float = ceil(c * 100.0 - 1e-9) / 100.0     # 10m steps
proc roundUpMem(b: float): float = float(((int64(ceil(b)) + MiB - 1) div MiB) * MiB)

proc withheld(why: varargs[string]): Advice = Advice(verdict: vWithheld, why: @why)

proc classify(current, rec, deadband: float): Verdict =
  if current <= 0: vSet
  elif abs(rec - current) <= current * deadband: vKeep
  elif rec > current: vRaise
  else: vLower

proc thin(c: ContainerInput, p: Policy): string =
  ## "" when the history is enough, else why it is not.
  if c.historySeconds < p.minHistorySeconds:
    return "only " & days(c.historySeconds) & " of history, " & days(p.minHistorySeconds) & " are needed"
  if c.coverage < p.minCoverage:
    return "only " & $int(round(c.coverage * 100)) & "% of the samples of the window were seen, " &
           $int(round(p.minCoverage * 100)) & "% are needed"

proc crashLooping(c: ContainerInput, p: Policy): bool = c.restarts >= p.crashLoopRestarts

# ---- the four numbers ----

proc cpuRequest(c: ContainerInput, p: Policy): Advice =
  if not c.hasCpu:
    return withheld("no CPU data (is the signal 'crate' on?)")
  let t = thin(c, p)
  if t.len > 0: return withheld(t)
  if c.hpaCpu:
    return withheld("an HPA scales on CPU: a new request moves its scaling point")
  if c.hpaUnknown:
    return withheld("the HPAs could not be listed, so kubik cannot tell if one scales on CPU")
  let rec = roundUpCpu(max(p.minCpu, c.cpuQuantile * p.cpuMargin))
  result = Advice(value: rec, verdict: classify(c.cpuReq, rec, p.deadband))
  result.why.add "p" & $int(round(p.cpuQuantile * 100)) & " " & fmtCpu(c.cpuQuantile) & " over " &
                 days(c.windowSeconds) & " x " & formatFloat(p.cpuMargin, ffDecimal, 2) &
                 " (" & $int(round(c.coverage * 100)) & "% of the samples seen)"
  if result.verdict == vLower and crashLooping(c, p):
    return withheld("restarted " & $c.restarts & " times in the window: its use is too low to trust")
  if c.hasPsi and c.psiCpuWaiting > p.psiThreshold:
    result.why.add "it waits " & formatFloat(c.psiCpuWaiting, ffDecimal, 2) &
                   " s of each second for CPU: the node is busy, an honest request matters"

proc cpuLimit(c: ContainerInput, p: Policy, reqRec: float): Advice =
  let throttled = if c.hasThrottle: "throttled in up to " & $int(round(c.throttleRatio * 100)) &
                                    "% of the periods" else: "no throttling data (signal 'throttle' off)"
  case p.cpuLimit
  of clNone:
    if c.cpuLim <= 0: return Advice(verdict: vKeep, why: @["no limit, as the policy says"])
    return Advice(verdict: vUnset, why: @[
      "the policy is no CPU limit; " & throttled &
      "; a limit gives predictability, not less throttling"])
  of clKeep:
    if c.cpuLim <= 0: return Advice(verdict: vKeep, why: @["no limit is set"])
    var rec = c.cpuLim
    var why = @[throttled]
    if c.hasThrottle and c.throttleRatio > p.throttleThreshold and c.hasCpu:
      rec = max(rec, roundUpCpu(c.cpuPeak * p.cpuMargin))
      why.add "above the threshold of " & $int(round(p.throttleThreshold * 100)) & "%: the limit follows the peak " & fmtCpu(c.cpuPeak)
    if reqRec > rec:
      rec = reqRec
      why.add "never below the request"
    Advice(value: rec, verdict: classify(c.cpuLim, rec, p.deadband), why: why)

proc memRequest(c: ContainerInput, p: Policy): Advice =
  let floorWhy = "OOM floor " & fmtMem(float(c.floor)) & " (never lower)"
  var statsOk = c.hasMem
  var problem = if c.hasMem: "" else: "no memory data"
  if statsOk:
    problem = thin(c, p)
    statsOk = problem.len == 0
  if statsOk and c.hpaMem:
    statsOk = false
    problem = "an HPA scales on memory: a new request moves its scaling point"
  if not statsOk:
    # not enough to lower or to size; a known floor above the request is still a danger
    if not c.floorUnreadable and c.floor > c.memReq:
      return Advice(value: float(c.floor), verdict: vRaise,
                    why: @[floorWhy & " is above the request", problem])
    return withheld(problem)
  var rec = max(max(roundUpMem(float(c.memPeak) * p.memBuffer), float(c.floor)), float(p.minMem))
  var why = @["peak " & fmtMem(float(c.memPeak)) & " over " & days(c.windowSeconds) & " x " &
              formatFloat(p.memBuffer, ffDecimal, 2) &
              " (" & $int(round(c.coverage * 100)) & "% of the samples seen)"]
  if c.floor > 0: why.add floorWhy
  if c.floorUnreadable:
    rec = max(rec, float(c.memReq))
    why.add "the store of floors could not be read: no value below the current request"
  result = Advice(value: rec, verdict: classify(float(c.memReq), rec, p.deadband), why: why)
  if result.verdict == vLower and crashLooping(c, p):
    return withheld("restarted " & $c.restarts & " times in the window: its use is too low to trust")

proc memLimit(c: ContainerInput, p: Policy, req: Advice): Advice =
  let current = float(c.memLim)
  case p.memLimit
  of mlEqualRequest:
    if req.verdict == vWithheld:
      return withheld("no request to set it equal to")
    result = Advice(value: req.value, verdict: classify(current, req.value, p.deadband),
                    why: @["limit = request: memory cannot be compressed, a burst above it is a kill"])
    if c.memLim > 0 and result.verdict == vKeep: result.value = current
  of mlKeep:
    if req.verdict != vWithheld and c.memLim > 0 and req.value > current:
      return Advice(value: req.value, verdict: vRaise, why: @["the request would pass the limit"])
    return Advice(verdict: vKeep, why: @["kept as it is"])

# ---- QoS ----

proc qosOf*(cs: openArray[tuple[cpuReq, cpuLim: float, memReq, memLim: int64]]): string =
  ## The class of a pod: Guaranteed when every container has CPU and memory limits equal to its
  ## requests; BestEffort when nothing is set anywhere; else Burstable.
  var any = false
  var all = true
  for c in cs:
    if c.cpuReq > 0 or c.cpuLim > 0 or c.memReq > 0 or c.memLim > 0: any = true
    if not (c.cpuLim > 0 and c.memLim > 0 and abs(c.cpuReq - c.cpuLim) < 1e-9 and c.memReq == c.memLim):
      all = false
  if cs.len == 0 or not any: "BestEffort" elif all: "Guaranteed" else: "Burstable"

proc after(a: Advice, current: float): float =
  case a.verdict
  of vWithheld, vKeep: current
  of vUnset: 0.0
  else: a.value

# ---- the pod ----

proc recommend*(cs: seq[ContainerInput], p: Policy = Policy()): seq[Recommendation] =
  ## One recommendation for each container, in order; warnings carry what changes for the pod.
  var before, afterQ: seq[tuple[cpuReq, cpuLim: float, memReq, memLim: int64]]
  for c in cs:
    let creq = cpuRequest(c, p)
    let mreq = memRequest(c, p)
    var r = Recommendation(id: c.id, cpuReq: creq, memReq: mreq)
    let reqForLimit = if creq.verdict == vWithheld: c.cpuReq else: creq.after(c.cpuReq)
    r.cpuLim = cpuLimit(c, p, reqForLimit)
    r.memLim = memLimit(c, p, mreq)
    for (name, adv, current) in [("CPU request", r.cpuReq, c.cpuReq), ("CPU limit", r.cpuLim, c.cpuLim),
                                 ("memory request", r.memReq, float(c.memReq)),
                                 ("memory limit", r.memLim, float(c.memLim))]:
      if adv.verdict == vLower and current > 0 and adv.value < current * p.largeDrop:
        r.warnings.add name & " drops by more than " & $int(round((1.0 - p.largeDrop) * 100)) & "%: check it before you apply it"
    if c.runtimeNote.len > 0 and r.memLim.verdict in {vRaise, vLower, vSet, vUnset}:
      r.warnings.add c.runtimeNote
    before.add (c.cpuReq, c.cpuLim, c.memReq, c.memLim)
    afterQ.add (r.cpuReq.after(c.cpuReq), r.cpuLim.after(c.cpuLim),
                int64(r.memReq.after(float(c.memReq))), int64(r.memLim.after(float(c.memLim))))
    result.add r
  let qb = qosOf(before)
  let qa = qosOf(afterQ)
  if qb != qa and cs.len > 0:
    let w = "the pod's QoS class changes from " & qb & " to " & qa &
            (if qa == "Burstable": ": it is killed earlier than a Guaranteed pod when the node is full" else: "")
    for r in result.mitems: r.warnings.add w
