import std/strutils
import unittest2
import kubik/[usage, recommend]

const day = 86400

proc base(): ContainerInput =
  ## A container with 14 days of good data, request 1 core and 1 GiB, limit = request for memory.
  ContainerInput(id: PodRef(ns: "shop", pod: "cart-1", container: "app"),
                 cpuReq: 1.0, cpuLim: 0.0, memReq: GiB, memLim: GiB,
                 historySeconds: 14 * day, windowSeconds: 14 * day, coverage: 0.95,
                 hasCpu: true, cpuQuantile: 0.3, cpuPeak: 0.9,
                 hasMem: true, memPeak: 600 * MiB)

proc one(c: ContainerInput, p = Policy()): Recommendation = recommend(@[c], p)[0]

proc anyWhy(a: Advice, part: string): bool =
  for w in a.why:
    if part in w: return true

suite "CPU request":
  test "p95 with the margin, in steps of 10m, with the reasons":
    let r = one(base()).cpuReq
    check r.verdict == vLower
    check abs(r.value - 0.33) < 1e-9
    check anyWhy(r, "p95 300m over 14.0 d")
    check anyWhy(r, "95% of the samples seen")

  test "a change inside the deadband is kept; no value now is a set":
    var c = base()
    c.cpuReq = 0.34
    check one(c).cpuReq.verdict == vKeep
    c.cpuReq = 0
    check one(c).cpuReq.verdict == vSet

  test "higher use raises the request":
    var c = base()
    c.cpuQuantile = 2.0
    let r = one(c).cpuReq
    check r.verdict == vRaise
    check abs(r.value - 2.2) < 1e-9

  test "the minimum is 10m":
    var c = base()
    c.cpuQuantile = 0.0005
    check abs(one(c).cpuReq.value - 0.01) < 1e-9

  test "thin data gives no number, with the reason":
    var c = base()
    c.hasCpu = false
    check one(c).cpuReq.verdict == vWithheld
    check anyWhy(one(c).cpuReq, "'crate'")
    c = base()
    c.historySeconds = 3 * day
    check one(c).cpuReq.verdict == vWithheld
    check anyWhy(one(c).cpuReq, "only 3.0 d of history")
    c = base()
    c.coverage = 0.4
    check one(c).cpuReq.verdict == vWithheld
    check anyWhy(one(c).cpuReq, "40% of the samples")

  test "an HPA on CPU holds the request back":
    var c = base()
    c.hpaCpu = true
    check one(c).cpuReq.verdict == vWithheld
    check anyWhy(one(c).cpuReq, "HPA")

  test "HPAs that could not be listed: no CPU request, said why":
    var c = base()
    c.hpaUnknown = true
    check one(c).cpuReq.verdict == vWithheld
    check anyWhy(one(c).cpuReq, "could not be listed")
    check one(c).memReq.verdict != vWithheld         # memory is not held back by it

  test "a crash loop blocks a lowering, not a raise":
    var c = base()
    c.restarts = 9
    check one(c).cpuReq.verdict == vWithheld
    check anyWhy(one(c).cpuReq, "restarted 9 times")
    c.cpuQuantile = 2.0
    check one(c).cpuReq.verdict == vRaise

  test "waiting for CPU is said next to the number":
    var c = base()
    c.hasPsi = true
    c.psiCpuWaiting = 0.4
    check anyWhy(one(c).cpuReq, "waits 0.40 s")

suite "CPU limit":
  test "the default policy is no limit; a limit that is set is removed, and why":
    var c = base()
    check one(c).cpuLim.verdict == vKeep              # none, none
    c.cpuLim = 0.5
    c.hasThrottle = true
    c.throttleRatio = 0.12
    let r = one(c).cpuLim
    check r.verdict == vUnset
    check anyWhy(r, "12% of the periods")
    check anyWhy(r, "not less throttling")

  test "keep policy: throttled above the threshold raises the limit to the peak":
    var c = base()
    c.cpuLim = 0.5
    c.hasThrottle = true
    c.throttleRatio = 0.2
    let r = one(c, Policy(cpuLimit: clKeep)).cpuLim
    check r.verdict == vRaise
    check abs(r.value - 0.99) < 1e-9
    c.throttleRatio = 0.01
    check one(c, Policy(cpuLimit: clKeep)).cpuLim.verdict == vKeep

  test "keep policy without throttling data keeps the limit and says so":
    var c = base()
    c.cpuLim = 0.5
    let r = one(c, Policy(cpuLimit: clKeep)).cpuLim
    check r.verdict == vKeep
    check anyWhy(r, "no throttling data")

  test "a limit is never below the request":
    var c = base()
    c.cpuLim = 0.5
    c.cpuQuantile = 2.0
    let r = one(c, Policy(cpuLimit: clKeep)).cpuLim
    check r.verdict == vRaise
    check r.value >= 2.2 - 1e-9

suite "memory":
  test "the peak with the buffer, rounded up to a MiB":
    let r = one(base()).memReq
    check r.verdict == vLower
    check r.value >= float(690 * MiB) and r.value <= float(691 * MiB)
    check anyWhy(r, "peak 600 MiB over 14.0 d")

  test "the OOM floor wins, and is said":
    var c = base()
    c.floor = 900 * MiB
    let r = one(c).memReq
    check r.value == float(900 * MiB)
    check anyWhy(r, "OOM floor 900 MiB")

  test "the number is never below the floor even when the use is far below":
    var c = base()
    c.memPeak = 50 * MiB
    c.floor = 700 * MiB
    check one(c).memReq.value == float(700 * MiB)

  test "thin data: a floor above the request is a raise, otherwise no number":
    var c = base()
    c.hasMem = false
    c.floor = 2 * GiB
    var r = one(c).memReq
    check r.verdict == vRaise
    check r.value == float(2 * GiB)
    c.floor = 0
    r = one(c).memReq
    check r.verdict == vWithheld
    c = base()
    c.coverage = 0.1
    check one(c).memReq.verdict == vWithheld

  test "an unreadable store of floors never lowers the request":
    var c = base()
    c.floorUnreadable = true
    var r = one(c).memReq
    check r.value == float(GiB)
    check r.verdict == vKeep
    check anyWhy(r, "could not be read")
    c.hasMem = false
    c.floor = 2 * GiB                                 # not trusted: the store was not read
    check one(c).memReq.verdict == vWithheld

  test "a crash loop blocks a lowering of memory":
    var c = base()
    c.restarts = 6
    check one(c).memReq.verdict == vWithheld

  test "the limit equals the request: it is set when missing, and kept when equal":
    var c = base()
    c.memLim = 0
    let r = one(c)
    check r.memLim.verdict == vSet
    check r.memLim.value == r.memReq.value
    c = base()
    c.memReq = 700 * MiB
    c.memLim = 700 * MiB
    c.memPeak = 600 * MiB                             # the request would be about 690 MiB: inside the deadband
    let k = one(c)
    check k.memReq.verdict == vKeep
    check k.memLim.verdict == vKeep
    check k.memLim.value == float(700 * MiB)

  test "no request recommended: no limit recommended":
    var c = base()
    c.hasMem = false
    check one(c).memLim.verdict == vWithheld

  test "keep policy raises the limit only when the request would pass it":
    var c = base()
    c.memLim = 600 * MiB
    c.memReq = 500 * MiB
    c.memPeak = 700 * MiB
    let r = one(c, Policy(memLimit: mlKeep))
    check r.memReq.verdict == vRaise
    check r.memLim.verdict == vRaise
    check r.memLim.value == r.memReq.value
    c = base()
    check one(c, Policy(memLimit: mlKeep)).memLim.verdict == vKeep

suite "the pod":
  test "QoS classes":
    check qosOf([(1.0, 1.0, GiB, GiB)]) == "Guaranteed"
    check qosOf([(1.0, 1.0, GiB, GiB), (0.5, 0.0, GiB, GiB)]) == "Burstable"
    check qosOf([(0.0, 0.0, 0'i64, 0'i64)]) == "BestEffort"
    check qosOf([(1.0, 2.0, GiB, GiB)]) == "Burstable"
    check qosOf(newSeq[tuple[cpuReq, cpuLim: float, memReq, memLim: int64]]()) == "BestEffort"

  test "taking the CPU limit off a Guaranteed pod is said on every container":
    var a = base()
    a.cpuReq = 0.5
    a.cpuLim = 0.5
    a.memReq = GiB
    a.memLim = GiB
    var b = a
    b.id.container = "sidecar"
    let rs = recommend(@[a, b])
    check rs.len == 2
    for r in rs:
      check r.cpuLim.verdict == vUnset
      var found = false
      for w in r.warnings:
        if "from Guaranteed to Burstable" in w: found = true
      check found

  test "no QoS warning when the class stays":
    let r = one(base())
    for w in r.warnings: check "QoS" notin w

  test "a large drop is a warning":
    var c = base()
    c.cpuReq = 4.0
    let r = one(c)
    var found = false
    for w in r.warnings:
      if "CPU request drops by more than 75%" in w: found = true
    check found

  test "the runtime note comes only when the memory limit moves":
    var c = base()
    c.runtimeNote = "JVM: change -Xmx with the limit"
    c.memReq = 700 * MiB                            # inside the deadband: the limit stays
    c.memLim = 700 * MiB
    check one(c).memLim.verdict == vKeep
    for w in one(c).warnings: check "JVM" notin w
    c.memLim = 0                                    # no limit: one is set
    var found = false
    for w in one(c).warnings:
      if "JVM" in w: found = true
    check found

suite "words":
  test "numbers for people":
    check fmtCpu(0.31) == "310m"
    check fmtCpu(2.0) == "2"
    check fmtCpu(1.5) == "1.5"
    check fmtCpu(0) == "none"
    check fmtMem(float(512 * MiB)) == "512 MiB"
    check fmtMem(float(3 * GiB div 2)) == "1.50 GiB"
    check fmtMem(0) == "none"
