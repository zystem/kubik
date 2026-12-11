import std/[strutils, tables]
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

var asked: seq[string]

suite "topology":
  test "nodes and pods, two pages, finished pods dropped":
    asked.setLen 0
    let t = readTopology(proc (p: string): Reply {.gcsafe.} =
      {.cast(gcsafe).}: asked.add p
      if p.startsWith("/api/v1/nodes"): (200, nodes)
      elif "continue=abc%3D%3D" in p: (200, podsPage2)
      else: (200, podsPage1))
    check asked.len == 3 and asked[2].contains("continue=abc%3D%3D")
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
