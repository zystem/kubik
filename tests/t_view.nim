import unittest2
import kubik/[usage, topology, view]

const GiB = 1024.0 * 1024 * 1024

proc node(name: string, cpu, mem: float, ready = true): NodeInfo =
  NodeInfo(name: name, cpu: cpu, mem: mem, ready: ready)

proc pod(ns, name, node: string, cpuReq, memReq: float): PodInfo =
  PodInfo(id: PodRef(ns: ns, pod: name), node: node, phase: "Running", cpuReq: cpuReq, memReq: memReq)

proc use(ns, name: string, cpu, mem: float, hasCpu = true, hasMem = true): PodUsage =
  PodUsage(id: PodRef(ns: ns, pod: name), cpu: cpu, mem: mem, hasCpu: hasCpu, hasMem: hasMem)

suite "the nodes of the screen":
  test "pods go to their nodes, biggest first, with the share used":
    let t = Topology(nodes: @[node("n2", 4, 8 * GiB), node("n1", 2, 4 * GiB, ready = false)],
                     pods: @[pod("a", "small", "n1", 0.1, 0.1 * GiB), pod("a", "big", "n1", 1.0, GiB),
                             pod("b", "other", "n2", 0, 0), pod("c", "pending", "", 0, 0)])
    let vs = nodeViews(t, @[use("a", "small", 0.1, 0.5 * GiB), use("a", "big", 0.9, 2 * GiB),
                            use("b", "other", 2.0, 4 * GiB), use("c", "pending", 9, 9 * GiB)])
    check vs.len == 2
    check vs[0].name == "n1" and not vs[0].ready and vs[1].name == "n2"          # by name
    check vs[0].podCount == 2
    check vs[0].pods[0].len == 2 and vs[0].pods[0][0].name == "big" and vs[0].pods[0][1].name == "small"
    check abs(vs[0].used[0] - 0.5) < 1e-9                                       # (0.9 + 0.1) / 2
    check abs(vs[0].used[1] - 0.625) < 1e-9                                     # 2.5 GiB of 4
    check abs(vs[1].used[0] - 0.5) < 1e-9 and abs(vs[1].used[1] - 0.5) < 1e-9
    check vs[0].pods[0][0].fill == 0.9                                          # use over request
    check vs[1].pods[0][0].fill == 0.0                                          # no request: no share
    check vs[0].capacity == [2.0, 4 * GiB]

  test "a pod with no number is neither drawn nor a zero; it is counted":
    let t = Topology(nodes: @[node("n1", 4, 8 * GiB)],
                     pods: @[pod("a", "x", "n1", 0, 0), pod("a", "y", "n1", 0, 0), pod("a", "z", "n1", 0, 0)])
    let vs = nodeViews(t, @[use("a", "x", 1, GiB), use("a", "y", 0, 2 * GiB, hasCpu = false),
                            use("a", "z", 0, 0, hasCpu = false, hasMem = false)])
    check vs[0].podCount == 3
    check vs[0].pods[0].len == 1 and vs[0].pods[1].len == 2
    check vs[0].noCpu == 2 and vs[0].noMem == 1
    check vs.noData == (cpu: 2, mem: 1)

  test "a pod of another node, or a pod on an unknown node, is not shown":
    let t = Topology(nodes: @[node("n1", 4, 8 * GiB)], pods: @[pod("a", "x", "gone", 0, 0)])
    check nodeViews(t, @[use("a", "x", 1, GiB)])[0].podCount == 0

  test "no usage at all: every pod is counted as having no data":
    let t = Topology(nodes: @[node("n1", 4, 8 * GiB)], pods: @[pod("a", "x", "n1", 0, 0)])
    let vs = nodeViews(t, @[])
    check vs[0].noCpu == 1 and vs[0].noMem == 1 and vs[0].used == [0.0, 0.0]

  test "a node with no capacity does not divide by zero":
    let t = Topology(nodes: @[node("n1", 0, 0)], pods: @[pod("a", "x", "n1", 0, 0)])
    check nodeViews(t, @[use("a", "x", 1, GiB)])[0].used == [1.0, GiB]

suite "blinking pods":
  test "the pods named by the hints are flagged, in both strips":
    let t = Topology(nodes: @[node("n1", 4, 8 * GiB)], pods: @[pod("a", "x", "n1", 0, 0), pod("a", "y", "n1", 0, 0)])
    let vs = nodeViews(t, @[use("a", "x", 1, GiB), use("a", "y", 1, GiB)], evict = @[PodRef(ns: "a", pod: "y")])
    for what in 0 .. 1:
      for p in vs[0].pods[what]: check p.evict == (p.name == "y")
