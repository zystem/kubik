import std/[strutils, tables]
import unittest2
import kubik/[usage, topology, hints, hintview]

const GiB = 1024.0 * 1024 * 1024

proc node(name: string, ready = true, cordoned = false, taints: seq[Taint] = @[], labels: Table[string, string] = initTable[string, string]()): NodeInfo =
  NodeInfo(name: name, cpu: 4, mem: 8 * GiB, pods: 110, ready: ready, unschedulable: cordoned, taints: taints, labels: labels)

proc pod(name, node: string, owner = "web", kind = "Deployment", cpuReq = 0.1, memReq = 0.1 * GiB, priority = 0): PodInfo =
  PodInfo(id: PodRef(ns: "app", pod: name), node: node, phase: "Running", ownerKind: kind, ownerName: owner,
          cpuReq: cpuReq, memReq: memReq, priority: priority, labels: {"app": owner}.toTable)

proc u(name: string, cpu, mem: float): PodUsage = PodUsage(id: PodRef(ns: "app", pod: name), cpu: cpu, mem: mem, hasCpu: true, hasMem: true)

proc topo(nodes: seq[NodeInfo], pods: seq[PodInfo], pdbs: seq[Pdb] = @[], pdbsRead = true): Topology =
  Topology(nodes: nodes, pods: pods, pdbs: pdbs, pdbsRead: pdbsRead, hpasRead: true)

# n1 uses 3.6 of 4 cores (90%): a 1.8, b 1.0, c 0.8; n2 has a little, n3 is cool
proc hot(): (Topology, seq[PodUsage]) =
  (topo(@[node("n1"), node("n2"), node("n3")],
        @[pod("a", "n1"), pod("b", "n1"), pod("c", "n1"), pod("d", "n2"), pod("e", "n3")]),
   @[u("a", 1.8, GiB), u("b", 1.0, GiB), u("c", 0.8, GiB), u("d", 0.4, GiB), u("e", 1.2, GiB)])

suite "a hot node":
  test "the smallest pod that closes the gap goes to the coolest node that can take it":
    let (t, use) = hot()
    let r = findHints(t, use)
    check r.hints.len == 1
    let h = r.hints[0]
    check h.pod.pod == "c" and h.node == "n1" and h.target == "n2"        # excess 0.4: c (0.8) is the smallest that covers it
    check h.resource == "CPU" and h.advice == haAdvised and h.owner == "Deployment/web"
    check abs(h.before - 0.9) < 1e-9 and abs(h.after - 0.7) < 1e-9
    check "n1 uses 90% of its CPU" in h.why[0] and "0.80 cores" in h.why[0]
    check "n2 stays at or below 70%" in h.why[1]
    check h.cautions.len == 0
    check r.notChecked.len == 4 and "pod affinity and anti-affinity" in r.notChecked

  test "no hot node, no hint":
    let (t, _) = hot()
    check findHints(t, @[u("a", 0.2, GiB), u("b", 0.2, GiB), u("c", 0.2, GiB), u("d", 0.2, GiB), u("e", 0.2, GiB)]).hints.len == 0

  test "a memory-hot node names the memory":
    let (t, _) = hot()
    let use = @[u("a", 0.1, 3.0 * GiB), u("b", 0.1, 2.5 * GiB), u("c", 0.1, 1.5 * GiB), u("d", 0.1, GiB), u("e", 0.1, GiB)]
    let r = findHints(t, use)
    check r.hints.len == 1 and r.hints[0].resource == "memory"
    check "MiB" in r.hints[0].why[0]

  test "several pods are taken until the estimate is below the threshold, at most maxPerNode":
    let t = topo(@[node("n1"), node("n2")],
                 @[pod("a", "n1"), pod("b", "n1"), pod("c", "n1"), pod("d", "n1"), pod("e", "n2")])
    let use = @[u("a", 0.9, GiB), u("b", 0.9, GiB), u("c", 0.9, GiB), u("d", 0.9, GiB), u("e", 0.1, GiB)]   # n1 at 90%
    let r = findHints(t, use)
    check r.hints.len == 1                                   # one pod brings it to 67.5%
    let r2 = findHints(t, use, HintPolicy(high: [0.30, 0.80], maxPerNode: 1))
    check r2.hints.len <= 1

suite "which pods may go":
  test "static, DaemonSet, Job, bare, node-owned and critical pods never":
    var ps = @[pod("a", "n1", owner = "ds", kind = "DaemonSet"), pod("b", "n1", owner = "j", kind = "Job"),
               pod("c", "n1", owner = "c", kind = "Pod"), pod("d", "n1", priority = 2000001000), pod("e", "n1", owner = "n", kind = "Node")]
    var st = pod("f", "n1")
    st.mirror = true
    ps.add st
    ps.add pod("z", "n2")
    let t = topo(@[node("n1"), node("n2")], ps)
    let use = @[u("a", 0.7, GiB), u("b", 0.7, GiB), u("c", 0.7, GiB), u("d", 0.7, GiB), u("e", 0.7, GiB), u("f", 0.7, GiB), u("z", 0.1, GiB)]
    check findHints(t, use).hints.len == 0

  test "a PodDisruptionBudget that allows none blocks that pod; another is taken":
    let (t0, use) = hot()
    var t = t0
    t.pdbs = @[Pdb(ns: "app", name: "one", matchLabels: {"app": "web"}.toTable, disruptionsAllowed: 0)]
    check findHints(t, use).hints.len == 0                   # the budget selects all of them
    t.pdbs = @[Pdb(ns: "app", name: "other", matchLabels: {"app": "other"}.toTable, disruptionsAllowed: 0)]
    check findHints(t, use).hints.len == 1                   # it selects none of them
    t.pdbs = @[Pdb(ns: "app", name: "exp", expressions: @[Requirement(key: "app", op: "In", values: @["web"])], disruptionsAllowed: 1)]
    check findHints(t, use).hints.len == 1                   # one disruption is allowed

  test "a pod with no number cannot be chosen":
    let (t, use) = hot()
    let use2 = @[u("a", 2.0, GiB), u("b", 1.4, GiB), PodUsage(id: PodRef(ns: "app", pod: "c")),   # c has no number
                 u("d", 0.4, GiB), u("e", 1.2, GiB)]
    let r = findHints(t, use2)                               # n1 is at least 85%: a or b may go, c is never chosen
    check r.hints.len == 1 and r.hints[0].pod.pod in ["a", "b"]
    # without a number for c the node may even be below the threshold: that is not a hint
    check findHints(t, @[u("a", 1.8, GiB), u("b", 1.0, GiB), PodUsage(id: PodRef(ns: "app", pod: "c")), u("d", 0.4, GiB), u("e", 1.2, GiB)]).hints.len == 0

suite "which node may take it":
  test "taints, selectors, cordon, readiness and incomplete data exclude a target":
    let taint = @[Taint(key: "dedicated", value: "db", effect: "NoSchedule")]
    var (t, use) = hot()
    t.nodes[1] = node("n2", taints = taint)
    t.nodes[2] = node("n3", ready = false)
    check findHints(t, use).hints.len == 0                   # n2 is tainted, n3 is not ready
    check "no node can take them" in findHints(t, use).notes[0]
    t.nodes[1] = node("n2", cordoned = true)
    check findHints(t, use).hints.len == 0
    t.nodes[1] = node("n2")
    t.nodes[2] = node("n3")
    for p in t.pods.mitems:
      if p.id.pod == "c": p.nodeSelector = {"disk": "ssd"}.toTable
      if p.id.pod == "b": p.nodeSelector = {"disk": "ssd"}.toTable
      if p.id.pod == "a": p.nodeSelector = {"disk": "ssd"}.toTable
    check findHints(t, use).hints.len == 0                   # no node has disk=ssd
    t.nodes[2] = node("n3", labels = {"disk": "ssd"}.toTable)
    check findHints(t, use).hints[0].target == "n3"
    # a toleration lifts the taint
    t.nodes[1] = node("n2", taints = taint)
    t.nodes[2] = node("n3", ready = false)
    for p in t.pods.mitems:
      p.nodeSelector = initTable[string, string]()
      if p.id.pod == "c": p.tolerations = @[Toleration(key: "dedicated", op: "Equal", value: "db", effect: "NoSchedule")]
    check findHints(t, use).hints[0].target == "n2"

  test "a target with a pod that has no number never receives":
    let (t, use) = hot()
    var use2 = use
    use2[3] = PodUsage(id: PodRef(ns: "app", pod: "d"))      # n2 is incomplete
    check findHints(t, use2).hints[0].target == "n3"

  test "the ceiling and the requests limit the target":
    let (t, use) = hot()
    var use2 = use
    use2[3] = u("d", 2.4, GiB)                               # n2 at 60%: with c (0.8) it would be 80% > 70%
    use2[4] = u("e", 2.4, GiB)
    check findHints(t, use2).hints.len == 0
    var t2 = t
    for p in t2.pods.mitems:
      if p.id.pod in ["d", "e"]: p.cpuReq = 3.95             # no room for the request of c
    check findHints(t2, use).hints.len == 0

  test "an earlier move counts: two hot nodes do not both fill the same target":
    let t = topo(@[node("n1"), node("n2"), node("n3")],
                 @[pod("a", "n1"), pod("b", "n2"), pod("c", "n3")])
    let use = @[u("a", 3.4, GiB), u("b", 3.4, GiB), u("c", 0.1, GiB)]     # n1, n2 at 85%; n3 at 2.5%
    let r = findHints(t, use)
    check r.hints.len <= 1                                   # each pod is 3.4 cores: n3 would pass 70% with either one

suite "cautions":
  test "the only replica, a StatefulSet, local storage, a claim, and unread budgets are cautions":
    let (t0, use) = hot()
    var t = t0
    for p in t.pods.mitems:
      if p.id.pod == "c": p.ownerName = "solo"
    var r = findHints(t, use)
    check r.hints[0].advice == haCaution and "the only replica" in r.hints[0].cautions[0]
    t = t0
    for p in t.pods.mitems:
      if p.id.pod == "c":
        p.ownerKind = "StatefulSet"
        p.localStorage = true
        p.claims = @["data"]
    r = findHints(t, use)
    check r.hints[0].advice == haCaution
    let c = r.hints[0].cautions.join("|")
    check "StatefulSet" in c and "emptyDir or hostPath" in c and "PersistentVolumeClaim" in c
    t = t0
    t.pdbsRead = false
    r = findHints(t, use)
    check r.hints[0].advice == haCaution and "could not be checked" in r.hints[0].cautions[^1]
    check "PodDisruptionBudgets could not be read" in r.notes[0]

  test "a node that is not ready is never a source":
    let (t0, use) = hot()
    var t = t0
    t.nodes[0] = node("n1", ready = false)
    check findHints(t, use).hints.len == 0

suite "text":
  test "the table and the reasons; a caution is marked and has its reasons":
    let (t, use) = hot()
    var t2 = t
    for p in t2.pods.mitems:
      if p.id.pod == "c": p.ownerName = "solo"
    let r = findHints(t2, use)
    let lines = renderHints(r.hints, 120, 0, 10, 0, plain = true)
    check lines.len == 2
    check "POD" in lines[0] and "FROM" in lines[0]
    check lines[1].startsWith("> ~ ")                       # a caution
    check "app/c" in lines[1] and "n1" in lines[1] and "n2" in lines[1] and "CPU 90% > 70%" in lines[1]
    let d = hintDetail(r.hints[0], r.notChecked, 80).join("\n")
    check "with caution" in d and "the only replica" in d and "not checked: node affinity" in d
    check '\e' notin lines.join("")
    check "\e[7m" in renderHints(r.hints, 120, 0, 10, 0, plain = false)[1]
