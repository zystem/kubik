import std/[json, strutils, tables]
import unittest2
import kubik/[usage, topology]

const nodes = """{"items":[
 {"metadata":{"name":"n1","labels":{"topology.kubernetes.io/zone":"a"}},
  "spec":{"taints":[{"key":"dedicated","value":"db","effect":"NoSchedule"}]},
  "status":{"allocatable":{"cpu":"3920m","memory":"7900Mi","pods":"110"},
            "conditions":[{"type":"Ready","status":"True"}]}},
 {"metadata":{"name":"n2"},"spec":{"unschedulable":true},
  "status":{"allocatable":{"cpu":"4","memory":"8Gi","pods":"110"},"conditions":[{"type":"Ready","status":"False"}]}}]}"""

const podsPage1 = """{"metadata":{"continue":"abc=="},"items":[
 {"metadata":{"name":"web-7d9f8c6b5-x1","namespace":"app","labels":{"app":"web"},
   "ownerReferences":[{"kind":"ReplicaSet","name":"web-7d9f8c6b5","controller":true}]},
  "spec":{"nodeName":"n1","priority":100,"nodeSelector":{"disk":"ssd"},
    "tolerations":[{"key":"dedicated","operator":"Equal","value":"db","effect":"NoSchedule"},{"operator":"Exists"}],
    "initContainers":[{"name":"i","resources":{"requests":{"cpu":"1","memory":"64Mi"}}}],
    "containers":[
      {"name":"a","resources":{"requests":{"cpu":"250m","memory":"128Mi"},"limits":{"cpu":"500m","memory":"256Mi"}}},
      {"name":"b","resources":{"requests":{"cpu":"100m"},"limits":{"cpu":"200m","memory":"64Mi"}}}]},
  "status":{"phase":"Running"}},
 {"metadata":{"name":"done","namespace":"app"},"spec":{"nodeName":"n1","containers":[]},"status":{"phase":"Succeeded"}}]}"""

const podsPage2 = """{"metadata":{},"items":[
 {"metadata":{"name":"agent-abcde","namespace":"kube-system","annotations":{"kubernetes.io/config.mirror":"x"},
   "ownerReferences":[{"kind":"DaemonSet","name":"agent","controller":true}]},
  "spec":{"nodeName":"n2","containers":[{"name":"c"}]},"status":{"phase":"Running"}},
 {"metadata":{"name":"lonely","namespace":"app"},"spec":{"containers":[{"name":"c"}]},"status":{"phase":"Pending"}}]}"""

const replicaSets = """{"items":[
 {"metadata":{"name":"web-7d9f8c6b5","namespace":"app","ownerReferences":[{"kind":"Deployment","name":"web","controller":true}]}},
 {"metadata":{"name":"batch-blue","namespace":"app"}}]}"""

const hpas = """{"items":[
 {"metadata":{"name":"web","namespace":"app"},"spec":{"scaleTargetRef":{"kind":"Deployment","name":"web"},
   "metrics":[{"type":"Resource","resource":{"name":"cpu"}},{"type":"Pods","pods":{"metric":{"name":"qps"}}}]}},
 {"metadata":{"name":"agent","namespace":"kube-system"},"spec":{"scaleTargetRef":{"kind":"DaemonSet","name":"agent"},
   "metrics":[{"type":"ContainerResource","containerResource":{"name":"memory","container":"c"}}]}}]}"""

var asked: seq[string]

suite "topology":
  test "nodes and pods, two pages, finished pods dropped":
    asked.setLen 0
    let t = readTopology(proc (p: string): Reply {.gcsafe.} =
      {.cast(gcsafe).}: asked.add p
      if p.startsWith("/api/v1/nodes"): (200, nodes)
      elif p.startsWith("/apis/apps/v1/replicasets"): (200, replicaSets)
      elif p.startsWith("/apis/autoscaling/v2/"): (200, hpas)
      elif p.startsWith("/apis/policy/v1/"): (200, """{"items":[]}""")
      elif "continue=abc%3D%3D" in p: (200, podsPage2)
      else: (200, podsPage1))
    check asked.len == 6 and asked[5].contains("continue=abc%3D%3D")
    check t.nodes.len == 2
    check t.nodes[0].cpu == 3.92 and t.nodes[0].mem == 7900.0 * 1048576 and t.nodes[0].pods == 110
    check t.nodes[0].ready and not t.nodes[0].unschedulable
    check t.nodes[0].taints == @[Taint(key: "dedicated", value: "db", effect: "NoSchedule")]
    check t.nodes[0].labels["topology.kubernetes.io/zone"] == "a"
    check not t.nodes[1].ready and t.nodes[1].unschedulable
    check t.pods.len == 3                       # "done" is Succeeded
    let web = t.pods[0]
    check web.id == PodRef(ns: "app", pod: "web-7d9f8c6b5-x1") and web.node == "n1"
    check web.ownerKind == "Deployment" and web.ownerName == "web"
    check web.priority == 100 and web.nodeSelector["disk"] == "ssd" and web.labels["app"] == "web"
    check web.tolerations.len == 2 and web.tolerations[1].op == "Exists"
    check abs(web.cpuReq - 1.0) < 1e-9          # the init container is larger than 250m + 100m
    check abs(web.memReq - 128.0 * 1048576) < 1
    check abs(web.cpuLim - 0.7) < 1e-9
    check abs(web.memLim - 320.0 * 1048576) < 1   # 256Mi + 64Mi: every container has a limit
    check not web.mirror
    check t.pods[2].cpuLim == 0.0 and t.pods[2].memLim == 0.0   # no limits at all
    check t.pods[1].mirror and t.pods[1].ownerKind == "DaemonSet"
    check t.pods[2].node == "" and t.pods[2].ownerKind == "Pod" and t.pods[2].ownerName == "lonely"

  test "errors":
    expect SourceError: discard readTopology(proc (p: string): Reply {.gcsafe.} = (403, "forbidden"))
    expect SourceError: discard readTopology(proc (p: string): Reply {.gcsafe.} = (200, "[]"))
    expect SourceError: discard readTopology(proc (p: string): Reply {.gcsafe.} = (200, "<html>"))

proc podWith(spec: string, extra = ""): PodInfo =
  parsePod(parseJson("""{"metadata":{"name":"p","namespace":"app"""" & extra & """},"spec":""" & spec & "}"))

suite "effective requests":
  test "a sidecar runs beside the application":
    let p = podWith("""{"containers":[{"name":"app","resources":{"requests":{"cpu":"500m"}}}],
      "initContainers":[{"name":"side","restartPolicy":"Always","resources":{"requests":{"cpu":"200m"}}}]}""")
    check abs(p.cpuReq - 0.7) < 1e-9

  test "an init container runs with the sidecars started before it":
    let p = podWith("""{"containers":[{"name":"app","resources":{"requests":{"cpu":"100m"}}}],
      "initContainers":[
        {"name":"side","restartPolicy":"Always","resources":{"requests":{"cpu":"200m"}}},
        {"name":"mig","resources":{"requests":{"cpu":"1"}}}]}""")
    check abs(p.cpuReq - 1.2) < 1e-9            # 1 + the sidecar 0.2 beats 0.1 + 0.2

  test "overhead is added, pod-level resources replace the sum":
    let o = podWith("""{"overhead":{"cpu":"250m","memory":"120Mi"},
      "containers":[{"name":"a","resources":{"requests":{"cpu":"500m","memory":"100Mi"}}}]}""")
    check abs(o.cpuReq - 0.75) < 1e-9
    check abs(o.memReq - 220.0 * 1048576) < 1
    let l = podWith("""{"resources":{"requests":{"cpu":"2"}},
      "containers":[{"name":"a","resources":{"requests":{"cpu":"500m"}}}]}""")
    check abs(l.cpuReq - 2.0) < 1e-9

  test "a sidecar without a limit means the pod has none":
    let p = podWith("""{"containers":[{"name":"app","resources":{"limits":{"cpu":"1"}}}],
      "initContainers":[{"name":"side","restartPolicy":"Always"}]}""")
    check p.cpuLim == 0.0

suite "owners":
  test "a Deployment comes from the ReplicaSet's owner reference, not from its name":
    var owners: ReplicaSetOwners
    owners["app/web-7d9f8c6b5"] = "web"
    let own = ""","ownerReferences":[{"kind":"ReplicaSet","name":"web-7d9f8c6b5","controller":true}]"""
    let a = parsePod(parseJson("""{"metadata":{"name":"p","namespace":"app"""" & own & """},"spec":{}}"""), owners)
    check a.ownerKind == "Deployment" and a.ownerName == "web"
    let standalone = ""","ownerReferences":[{"kind":"ReplicaSet","name":"batch-blue","controller":true}]"""
    let b = parsePod(parseJson("""{"metadata":{"name":"q","namespace":"app"""" & standalone & """},"spec":{}}"""), owners)
    check b.ownerKind == "ReplicaSet" and b.ownerName == "batch-blue"

  test "when the ReplicaSets cannot be listed, pods keep the ReplicaSet and a note says so":
    let t = readTopology(proc (p: string): Reply {.gcsafe.} =
      if p.startsWith("/api/v1/nodes"): (200, """{"items":[]}""")
      elif p.startsWith("/apis/apps/v1/replicasets"): (403, "forbidden")
      elif p.startsWith("/apis/autoscaling/v2/"): (200, """{"items":[]}""")
      elif p.startsWith("/apis/policy/v1/"): (200, """{"items":[]}""")
      elif "continue=" in p: (200, podsPage2)
      else: (200, podsPage1))
    check t.notes.len == 1 and "ReplicaSets not read" in t.notes[0]
    check t.pods[0].ownerKind == "ReplicaSet" and t.pods[0].ownerName == "web-7d9f8c6b5"

suite "containers and HPAs":
  test "each container has its own numbers, restarts and runtime notes; sidecars are included":
    let p = parsePod(parseJson("""{"metadata":{"name":"p","namespace":"app"},
      "spec":{"containers":[
        {"name":"app","image":"reg/app:1","env":[{"name":"JAVA_TOOL_OPTIONS","value":"-Xmx512m"},{"name":"X","value":"y"}],
         "resources":{"requests":{"cpu":"250m","memory":"128Mi"},"limits":{"memory":"256Mi"}}},
        {"name":"go","image":"reg/go:2","env":[{"name":"GOMEMLIMIT","value":"200MiB"}]}],
       "initContainers":[
        {"name":"side","restartPolicy":"Always","resources":{"requests":{"cpu":"50m"}}},
        {"name":"mig","resources":{"requests":{"cpu":"2"}}}]},
      "status":{"containerStatuses":[{"name":"app","restartCount":7},{"name":"go","restartCount":0}],
                "initContainerStatuses":[{"name":"side","restartCount":2},{"name":"mig","restartCount":0}]}}"""))
    check p.containers.len == 3                       # mig ends: not a container to size
    check p.containers[0].name == "side" and p.containers[0].sidecar and p.containers[0].restarts == 2
    let app = p.containers[1]
    check app.name == "app" and app.image == "reg/app:1" and not app.sidecar
    check abs(app.cpuReq - 0.25) < 1e-9 and app.cpuLim == 0.0
    check abs(app.memReq - 128.0 * 1048576) < 1 and abs(app.memLim - 256.0 * 1048576) < 1
    check app.restarts == 7
    check "JVM options are set (JAVA_TOOL_OPTIONS)" in app.runtime
    check "GOMEMLIMIT" in p.containers[2].runtime and p.containers[2].runtime.startsWith("Go runtime")
    check p.containers[0].runtime == ""

  test "an HPA on CPU or memory, per workload":
    let t = readTopology(proc (p: string): Reply {.gcsafe.} =
      if p.startsWith("/api/v1/nodes"): (200, nodes)
      elif p.startsWith("/apis/apps/v1/replicasets"): (200, replicaSets)
      elif p.startsWith("/apis/autoscaling/v2/"): (200, hpas)
      elif p.startsWith("/apis/policy/v1/"): (200, """{"items":[]}""")
      elif "continue=" in p: (200, podsPage2)
      else: (200, podsPage1))
    check t.hpasRead and t.hpas.len == 2
    check t.hpas[0].cpu and not t.hpas[0].mem          # the Pods metric is not CPU
    check t.hpas[1].mem and not t.hpas[1].cpu          # a ContainerResource counts
    check hpaOf(t, t.pods[0]) == (cpu: true, mem: false)    # web, a Deployment
    check hpaOf(t, t.pods[1]) == (cpu: false, mem: true)    # agent, a DaemonSet in kube-system
    check hpaOf(t, t.pods[2]) == (cpu: false, mem: false)

  test "when the HPAs cannot be listed, a note says so and nothing is guessed":
    let t = readTopology(proc (p: string): Reply {.gcsafe.} =
      if p.startsWith("/api/v1/nodes"): (200, """{"items":[]}""")
      elif p.startsWith("/apis/apps/v1/replicasets"): (200, """{"items":[]}""")
      elif p.startsWith("/apis/autoscaling/v2/"): (403, "forbidden")
      elif p.startsWith("/apis/policy/v1/"): (200, """{"items":[]}""")
      elif "continue=" in p: (200, podsPage2)
      else: (200, podsPage1))
    check not t.hpasRead and t.hpas.len == 0
    check t.notes.len == 1 and "HorizontalPodAutoscalers not read" in t.notes[0]

suite "disruption budgets and volumes":
  test "a budget: labels and expressions select the pods of its namespace":
    let d = parsePdb(parseJson("""{"metadata":{"name":"web","namespace":"app"},
      "spec":{"selector":{"matchLabels":{"app":"web"},"matchExpressions":[{"key":"tier","operator":"NotIn","values":["batch"]}]}},
      "status":{"disruptionsAllowed":1}}"""))
    check d.disruptionsAllowed == 1 and d.name == "web"
    var p = PodInfo(id: PodRef(ns: "app", pod: "x"), labels: {"app": "web", "tier": "front"}.toTable)
    check d.selects(p)
    p.labels["tier"] = "batch"
    check not d.selects(p)
    p.labels["tier"] = "front"
    p.id.ns = "other"
    check not d.selects(p)
    p.id.ns = "app"
    p.labels.del "app"
    check not d.selects(p)
    check parsePdb(parseJson("""{"metadata":{"name":"all","namespace":"app"},"spec":{"selector":{}},"status":{}}""")).selects(p)   # an empty selector selects every pod
    check not parsePdb(parseJson("""{"metadata":{"name":"w","namespace":"app"},"spec":{"selector":{"matchExpressions":[{"key":"a","operator":"Weird"}]}}}""")).selects(p)

  test "volumes: emptyDir and hostPath are local storage; claims are named":
    let p = parsePod(parseJson("""{"metadata":{"name":"p","namespace":"app"},"spec":{"containers":[],
      "volumes":[{"name":"c","emptyDir":{}},{"name":"d","persistentVolumeClaim":{"claimName":"data"}}]}}"""))
    check p.localStorage and p.claims == @["data"]
    let q = parsePod(parseJson("""{"metadata":{"name":"q","namespace":"app"},"spec":{"containers":[],"volumes":[{"name":"s","secret":{"secretName":"x"}}]}}"""))
    check not q.localStorage and q.claims.len == 0

  test "when the budgets cannot be listed, a note says so":
    let t = readTopology(proc (p: string): Reply {.gcsafe.} =
      if p.startsWith("/api/v1/nodes"): (200, """{"items":[]}""")
      elif p.startsWith("/apis/apps/v1/replicasets"): (200, """{"items":[]}""")
      elif p.startsWith("/apis/autoscaling/v2/"): (200, """{"items":[]}""")
      elif p.startsWith("/apis/policy/v1/"): (403, "forbidden")
      elif "continue=" in p: (200, podsPage2)
      else: (200, podsPage1))
    check not t.pdbsRead and t.pdbs.len == 0
    check t.notes.len == 1 and "PodDisruptionBudgets not read" in t.notes[0]

  test "a server that never ends a list is an error, not an endless loop":
    var calls = 0
    expect SourceError:
      discard readTopology(proc (p: string): Reply {.gcsafe.} =
        {.cast(gcsafe).}: inc calls
        (200, """{"metadata":{"continue":"again"},"items":[]}"""))
    check calls == 1000
