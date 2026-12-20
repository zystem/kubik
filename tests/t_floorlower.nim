import std/[json, httpcore, strutils, tables]
import unittest2
import kubik/[usage, topology, floorstore, floorclient, ringprom, floorlower]

const
  MiB = 1024'i64 * 1024
  day = 86400'i64
  promBase = "/api/v1/namespaces/vm/services/vm:8428/proxy"
  now = 1765000000'i64

let
  w = WorkloadRef(namespace: "shop", kind: "Deployment", name: "cart")
  cfg = PromConfig(basePath: promBase)
  topo = Topology(pods: @[
    PodInfo(id: PodRef(ns: "shop", pod: "cart-1"), node: "n1", ownerKind: "Deployment", ownerName: "cart"),
    PodInfo(id: PodRef(ns: "shop", pod: "cart-2"), node: "n2", ownerKind: "Deployment", ownerName: "cart"),
    PodInfo(id: PodRef(ns: "shop", pod: "other-1"), node: "n2", ownerKind: "Deployment", ownerName: "other")])

var
  stored = ""                  # the text of floor.json; "" = no ConfigMap
  rv = 5
  peaks: seq[(string, string)] # pod, bytes
  promCode = 200
  puts: seq[string]
  reviewCode = 200

proc doc(floor: int64, setAt: int64): string =
  var d = newDoc(w)
  discard applyEvent(d, OomEvent(kind: "terminated", reason: "OOMKilled", container: "app", uid: "u1", lastAt: setAt,
                                 memLimit: floor, workingSet: floor), Settings(margin: 1.0, marginMinBytes: 0), setAt)
  encode(d)

proc reset() =
  stored = doc(900 * MiB, now - 13 * day)
  rv = 5
  peaks = @[("cart-1", $(400 * MiB)), ("cart-2", $(600 * MiB)), ("other-1", $(2000 * MiB))]
  promCode = 200
  puts.setLen 0
  reviewCode = 200

proc fetch(p: string): Reply {.gcsafe.} =
  {.cast(gcsafe).}:
    if not p.startsWith(promBase & "/api/v1/query"): return (404, "")
    if promCode != 200: return (promCode, "boom")
    var items = newJArray()
    for (pod, v) in peaks:
      items.add %*{"metric": {"namespace": "shop", "pod": pod, "container": "app"}, "value": [1765000000, v]}
    (200, $(%*{"status": "success", "data": {"resultType": "vector", "result": items}}))

proc send(m: HttpMethod, p, body: string): Reply {.gcsafe.} =
  {.cast(gcsafe).}:
    if p.endsWith("selfsubjectreviews"):
      return (reviewCode, $(%*{"status": {"userInfo": {"username": "anna"}}}))
    let name = configMapName(w)
    case m
    of HttpGet:
      if stored.len == 0: return (404, "")
      (200, $(%*{"metadata": {"name": name, "resourceVersion": $rv}, "data": {"floor.json": stored}}))
    of HttpPut:
      puts.add body
      stored = parseJson(body)["data"]["floor.json"].getStr
      inc rv
      (200, $(%*{"metadata": {"resourceVersion": $rv}}))
    else: (500, "")

let store = newFloorStore(send, "kubik-system")

suite "plan":
  setup: reset()

  test "the peak of the live pods of the workload since the floor, nothing else":
    let p = planLower(fetch, cfg, store, topo, w, "app", now)
    check p.ok
    check p.measured == 600 * MiB and p.floor == 900 * MiB
    check p.pods == 2 and p.sinceSeconds == 13 * 86400
    check p.sinceText == "13 d"

  test "not below the floor: no plan":
    peaks[1][1] = $(950 * MiB)
    let p = planLower(fetch, cfg, store, topo, w, "app", now)
    check not p.ok and "not below the floor" in p.reason

  test "less than a day since the floor: no plan":
    stored = doc(900 * MiB, now - 3600)
    check "less than a day" in planLower(fetch, cfg, store, topo, w, "app", now).reason

  test "no floor, no container, unreadable store, no measurement":
    stored = ""
    check "no stored floor" in planLower(fetch, cfg, store, topo, w, "app", now).reason
    stored = doc(900 * MiB, now - 13 * day)
    check "container 'web'" in planLower(fetch, cfg, store, topo, w, "web", now).reason
    stored = "not json"
    check "cannot be read" in planLower(fetch, cfg, store, topo, w, "app", now).reason
    reset()
    peaks = @[("other-1", $(100 * MiB))]
    check "no measurement" in planLower(fetch, cfg, store, topo, w, "app", now).reason
    reset()
    promCode = 500
    check "could not measure" in planLower(fetch, cfg, store, topo, w, "app", now).reason

suite "writing":
  setup: reset()

  test "the floor becomes the measured number, with who and why in the log":
    let p = planLower(fetch, cfg, store, topo, w, "app", now)
    let r = lowerFloor(store, p, whoAmI(send), now)
    check r.outcome == loLowered
    let d = decode(stored)
    let c = d.containers["app"]
    check c.floorBytes == 600 * MiB and c.source == fsButton and c.setAt == now
    check c.log[^1].by == "anna" and c.log[^1].kind == dkLowerButton
    check c.log[^1].oldBytes == 900 * MiB and c.log[^1].newBytes == 600 * MiB
    check puts.len == 1

  test "the name is 'unknown' when SelfSubjectReview is not there":
    reviewCode = 404
    check whoAmI(send) == "unknown"

  test "somebody lowered it already below the number: nothing is written":
    let p = planLower(fetch, cfg, store, topo, w, "app", now)
    stored = doc(500 * MiB, now - 2 * day)
    let r = lowerFloor(store, p, "anna", now)
    check r.outcome == loNothing
    check puts.len == 0
