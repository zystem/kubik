import std/[tables, strutils]
import unittest2
import kubik/[usage, topology, floorstore, floorclient, recommend, collect]

const
  day = 86400
  window = 14 * day

proc cs(name: string, cpuReq, cpuLim: float, memReq, memLim: int64, restarts = 0, sidecar = false,
        runtime = ""): ContainerSpec =
  ContainerSpec(name: name, image: "img", cpuReq: cpuReq, cpuLim: cpuLim, memReq: float(memReq),
                memLim: float(memLim), restarts: restarts, sidecar: sidecar, runtime: runtime)

proc pod(ns, name, kind, owner: string, cs: seq[ContainerSpec], phase = "Running", mirror = false): PodInfo =
  PodInfo(id: PodRef(ns: ns, pod: name), phase: phase, ownerKind: kind, ownerName: owner,
          containers: cs, mirror: mirror)

proc stat(cpuQ, cpuPeak: float, memPeak: int64, history: int, coverage = 0.95): ContainerStats =
  ContainerStats(windowSeconds: window, historySeconds: history, coverage: coverage, hasCpu: true,
                 cpuQuantile: cpuQ, cpuPeak: cpuPeak, hasMem: true, memPeak: memPeak)

let noFloors = ListResult()

proc topo(pods: seq[PodInfo], hpas: seq[Hpa] = @[], read = true): Topology =
  Topology(pods: pods, hpas: hpas, hpasRead: read)

proc floorsOf(w: WorkloadRef, container: string, bytes: int64): ListResult =
  var d = newDoc(w)
  discard applyEvent(d, OomEvent(kind: "terminated", reason: "OOMKilled", container: container, uid: "u",
                                 lastAt: 10, memLimit: bytes, workingSet: bytes), Settings(margin: 1.0, marginMinBytes: 0), 11)
  result.items[configMapName(w)] = Loaded(state: lsOk, doc: d)

suite "one pod":
  test "each container becomes an input with its own numbers":
    let t = topo(@[pod("shop", "cart-1", "Deployment", "cart", @[
      cs("app", 0.5, 0, 256 * MiB, 512 * MiB, restarts = 2, runtime = "JVM options are set"),
      cs("side", 0.05, 0.05, 32 * MiB, 32 * MiB, sidecar = true)])])
    var stats: Table[PodRef, ContainerStats]
    stats[PodRef(ns: "shop", pod: "cart-1", container: "app")] = stat(0.3, 0.9, 200 * MiB, 10 * day)
    let c = buildInputs(t, stats, noFloors, window)
    check c.items.len == 2
    check c.notes.len == 0
    let app = c.items[0]                          # sorted: app, side
    check app.workload == WorkloadRef(namespace: "shop", kind: "Deployment", name: "cart")
    check app.container == "app" and app.replicas == 1 and not app.sidecar
    let i = app.input
    check i.id == PodRef(ns: "shop", pod: "cart-1", container: "app")
    check i.cpuReq == 0.5 and i.cpuLim == 0.0 and i.memReq == 256 * MiB and i.memLim == 512 * MiB
    check i.hasCpu and i.cpuQuantile == 0.3 and i.cpuPeak == 0.9 and i.hasMem and i.memPeak == 200 * MiB
    check i.historySeconds == 10 * day and i.coverage == 0.95 and i.windowSeconds == window
    check i.restarts == 2 and i.runtimeNote == "JVM options are set"
    check not i.hpaCpu and not i.hpaUnknown and i.floor == 0 and not i.floorUnreadable
    check c.items[1].container == "side" and c.items[1].sidecar

  test "a container with no numbers from the source has none, not zeroes":
    let c = buildInputs(topo(@[pod("a", "p", "Pod", "p", @[cs("c", 0.1, 0, 64 * MiB, 0)])]), initTable[PodRef, ContainerStats](), noFloors, window)
    let i = c.items[0].input
    check not i.hasCpu and not i.hasMem and i.historySeconds == 0 and i.windowSeconds == window
    check recommend(@[i])[0].cpuReq.verdict == vWithheld

  test "pods that do not run, and static pods, are left out; the static ones are counted":
    let t = topo(@[pod("a", "pending", "Pod", "pending", @[cs("c", 0, 0, 0, 0)], phase = "Pending"),
                   pod("kube-system", "etcd", "Node", "n1", @[cs("c", 0, 0, 0, 0)], mirror = true)])
    let c = buildInputs(t, initTable[PodRef, ContainerStats](), noFloors, window)
    check c.items.len == 0
    check c.notes.len == 1 and "1 static pod" in c.notes[0]

  test "a bad window is refused":
    expect ValueError: discard buildInputs(topo(@[]), initTable[PodRef, ContainerStats](), noFloors, 0)

suite "replicas":
  test "the oldest replica speaks, the peaks are the largest":
    var stats: Table[PodRef, ContainerStats]
    proc id(p: string): PodRef = PodRef(ns: "app", pod: p, container: "web")
    stats[id("web-a")] = stat(0.2, 0.5, 500 * MiB, 3 * day, 0.9)
    stats[id("web-b")] = stat(0.3, 0.8, 400 * MiB, 10 * day, 0.97)
    stats[id("web-c")] = stat(0.7, 1.5, 700 * MiB, 1 * day, 0.5)
    stats[id("web-c")].hasThrottle = true
    stats[id("web-c")].throttleRatio = 0.2
    let spec = @[cs("web", 0.5, 0, GiB, GiB)]
    let t = topo(@[pod("app", "web-a", "Deployment", "web", spec), pod("app", "web-b", "Deployment", "web", spec),
                   pod("app", "web-c", "Deployment", "web", spec)])
    let c = buildInputs(t, stats, noFloors, window)
    check c.items.len == 1
    let g = c.items[0]
    check g.replicas == 3
    check g.input.id.pod == "web-b"                       # the longest history
    check g.input.historySeconds == 10 * day and g.input.coverage == 0.97
    check g.input.cpuQuantile == 0.7 and g.input.cpuPeak == 1.5 and g.input.memPeak == 700 * MiB
    check g.input.hasThrottle and g.input.throttleRatio == 0.2

  test "a standalone ReplicaSet and a Deployment of a similar name stay apart":
    let spec = @[cs("c", 0.1, 0, 64 * MiB, 0)]
    let c = buildInputs(topo(@[pod("app", "batch-blue-1", "ReplicaSet", "batch-blue", spec),
                               pod("app", "batch-2", "Deployment", "batch", spec)]),
                        initTable[PodRef, ContainerStats](), noFloors, window)
    check c.items.len == 2

suite "floors and HPAs":
  let w = WorkloadRef(namespace: "shop", kind: "Deployment", name: "cart")
  let spec = @[cs("app", 0.5, 0, 256 * MiB, 256 * MiB)]
  let t = topo(@[pod("shop", "cart-1", "Deployment", "cart", spec)])

  test "a floor is read for its container; none is none":
    let c = buildInputs(t, initTable[PodRef, ContainerStats](), floorsOf(w, "app", 900 * MiB), window)
    check c.items[0].input.floor == 900 * MiB
    check not c.items[0].input.floorUnreadable
    let o = buildInputs(t, initTable[PodRef, ContainerStats](), floorsOf(w, "other", 900 * MiB), window)
    check o.items[0].input.floor == 0

  test "an unreadable or newer entry makes only that workload's floor unreadable":
    var f: ListResult
    f.items[configMapName(w)] = Loaded(state: lsNewerSchema, detail: "schema 2")
    let other = pod("shop", "x-1", "Deployment", "x", spec)
    let c = buildInputs(topo(@[pod("shop", "cart-1", "Deployment", "cart", spec), other]),
                        initTable[PodRef, ContainerStats](), f, window)
    check c.items[0].input.floorUnreadable          # cart
    check not c.items[1].input.floorUnreadable      # x

  test "a failed listing makes every floor unreadable, with a note":
    let f = ListResult(error: "listing: HTTP 403")
    let c = buildInputs(t, initTable[PodRef, ContainerStats](), f, window)
    check c.items[0].input.floorUnreadable
    check c.notes.len == 1 and "HTTP 403" in c.notes[0]

  test "an HPA on CPU is passed on; HPAs that could not be listed are unknown, with a note":
    let h = topo(@[pod("shop", "cart-1", "Deployment", "cart", spec)],
                 @[Hpa(ns: "shop", targetKind: "Deployment", targetName: "cart", cpu: true)])
    let c = buildInputs(h, initTable[PodRef, ContainerStats](), noFloors, window)
    check c.items[0].input.hpaCpu and not c.items[0].input.hpaUnknown
    let u = buildInputs(topo(t.pods, read = false), initTable[PodRef, ContainerStats](), noFloors, window)
    check u.items[0].input.hpaUnknown
    check u.notes.len == 1 and "HPAs could not be listed" in u.notes[0]

suite "the advice":
  test "the pod's containers are judged together: a Guaranteed pod that loses its CPU limit is said":
    let spec = @[cs("app", 0.5, 0.5, GiB, GiB), cs("side", 0.1, 0.1, 64 * MiB, 64 * MiB, sidecar = true)]
    var stats: Table[PodRef, ContainerStats]
    stats[PodRef(ns: "a", pod: "p-1", container: "app")] = stat(0.3, 0.6, 400 * MiB, 10 * day)
    stats[PodRef(ns: "a", pod: "p-1", container: "side")] = stat(0.05, 0.1, 30 * MiB, 10 * day)
    let rs = buildInputs(topo(@[pod("a", "p-1", "Deployment", "p", spec)]), stats, noFloors, window).recommendations()
    check rs.len == 2
    for r in rs:
      var found = false
      for w in r.warnings:
        if "from Guaranteed to Burstable" in w: found = true
      check found
    check rs[0].id.container == "app"

  test "a known floor lifts the memory even when the history is short":
    let w = WorkloadRef(namespace: "a", kind: "Deployment", name: "p")
    let spec = @[cs("app", 0.5, 0, 256 * MiB, 256 * MiB)]
    let c = buildInputs(topo(@[pod("a", "p-1", "Deployment", "p", spec)]), initTable[PodRef, ContainerStats](),
                        floorsOf(w, "app", GiB), window)
    let r = c.recommendations()[0]
    check r.memReq.verdict == vRaise and r.memReq.value == float(GiB)
