import std/[json, httpcore, strutils, tables, uri]
import unittest2
import kubik/[usage, floorstore, floorclient]

# ---- a stand-in for the API server: ConfigMaps with a resourceVersion ----

type Obj = object
  rv: int
  text: string

var
  objs: OrderedTable[string, Obj]
  calls: seq[string]               ## "METHOD path"
  interfere, createRace: int      ## how many times another writer gets in first
  denyRead, denyWrite, failList, boom: bool
  pageSize = 2
  nextRv = 100

const ns = "kubik-system"
let
  s = Settings()
  wl = WorkloadRef(namespace: "shop", kind: "Deployment", name: "cart")
  base = "/api/v1/namespaces/" & ns & "/configmaps"

proc oom(uid: string, lastAt: int64, container = "app"): OomEvent =
  OomEvent(kind: "terminated", reason: "OOMKilled", container: container, uid: uid,
           lastAt: lastAt, memLimit: 512 * 1024 * 1024, workingSet: 500 * 1024 * 1024)

proc reset() =
  objs.clear()
  calls.setLen(0)
  interfere = 0
  createRace = 0
  denyRead = false
  denyWrite = false
  failList = false
  boom = false
  pageSize = 2
  nextRv = 100

proc objJson(name: string, o: Obj): JsonNode =
  %*{"metadata": {"name": name, "resourceVersion": $o.rv},
     "data": {"floor.json": o.text}}

proc seed(name, text: string) =
  inc nextRv
  objs[name] = Obj(rv: nextRv, text: text)

proc otherWriter(w: WorkloadRef, container: string) =
  ## Another kubik raises a floor of its own container between our read and our write.
  let name = configMapName(w)
  var d = if name in objs: decode(objs[name].text) else: newDoc(w)
  discard applyEvent(d, oom("other-" & container, 10, container), s, 77)
  inc nextRv
  objs[name] = Obj(rv: nextRv, text: encode(d))

proc api(meth: HttpMethod, path, body: string): Reply {.gcsafe.} =
  {.cast(gcsafe).}:
    calls.add $meth & " " & path
    if boom: raise newException(IOError, "connection refused")
    let u = parseUri(path)
    if meth == HttpGet and u.path == base:
      if failList or denyRead: return (403, """{"message":"forbidden"}""")
      var q: Table[string, string]
      for k, v in decodeQuery(u.query): q[k] = v
      doAssert q.getOrDefault("labelSelector") == KindLabel & "=" & KindValue
      var names: seq[string]
      for n in objs.keys: names.add n
      let start = if "continue" in q: parseInt(q["continue"].split("-")[1]) else: 0
      let stop = min(names.len, start + pageSize)
      var items = newJArray()
      for i in start ..< stop: items.add objJson(names[i], objs[names[i]])
      var meta = newJObject()
      if stop < names.len: meta["continue"] = %("tok==-" & $stop)
      return (200, $(%*{"items": items, "metadata": meta}))
    if not path.startsWith(base):
      return (404, "")
    let name = path[base.len .. ^1].strip(chars = {'/'})
    case meth
    of HttpGet:
      if denyRead: return (403, """{"message":"forbidden"}""")
      if name notin objs: return (404, """{"message":"not found"}""")
      return (200, $objJson(name, objs[name]))
    of HttpPost:
      if denyWrite: return (403, """{"message":"forbidden"}""")
      let j = parseJson(body)
      let n = j["metadata"]["name"].getStr
      if createRace > 0:
        dec createRace
        otherWriter(wl, "sidecar")
      if n in objs: return (409, """{"message":"already exists"}""")
      inc nextRv
      objs[n] = Obj(rv: nextRv, text: j["data"]["floor.json"].getStr)
      return (201, $objJson(n, objs[n]))
    of HttpPut:
      if denyWrite: return (403, """{"message":"forbidden"}""")
      let j = parseJson(body)
      if interfere > 0:
        dec interfere
        otherWriter(wl, "sidecar" & $interfere)
      if name notin objs: return (404, "")
      if j["metadata"]["resourceVersion"].getStr != $objs[name].rv:
        return (409, """{"message":"the object has been modified"}""")
      inc nextRv
      objs[name] = Obj(rv: nextRv, text: j["data"]["floor.json"].getStr)
      return (200, $objJson(name, objs[name]))
    else:
      return (405, "")

proc store(): FloorStore = newFloorStore(api, ns)

proc raiseApp(uid: string, lastAt: int64): proc (d: var FloorDoc): bool =
  result = proc (d: var FloorDoc): bool = applyEvent(d, oom(uid, lastAt), s, 1000) in {arRaised, arAdvanced}

suite "the store":
  setup: reset()

  test "a bad namespace is refused":
    for bad in ["", "Kubik", "a/b", "a..b", "x".repeat(64)]:
      expect FloorError: discard newFloorStore(api, bad)

  test "nothing there: absent, and a change that changes nothing writes nothing":
    check store().load(wl).state == lsAbsent
    calls.setLen(0)
    let r = store().update(wl, proc (d: var FloorDoc): bool = false)
    check r.outcome == uoUnchanged
    check objs.len == 0
    check calls == @["GET " & base & "/" & configMapName(wl)]

  test "the first change creates the ConfigMap with its labels and the document":
    let r = store().update(wl, raiseApp("u1", 1000))
    check r.outcome == uoWritten
    check r.tries == 1
    check calls[^1] == "POST " & base
    let name = configMapName(wl)
    check name in objs
    let l = store().load(wl)
    check l.state == lsOk
    check l.doc.containers["app"].floorBytes > 0
    check l.doc.workload == wl
    check l.resourceVersion == $objs[name].rv

  test "a second change replaces it with the resourceVersion that was read":
    discard store().update(wl, raiseApp("u1", 1000))
    let name = configMapName(wl)
    let rv = objs[name].rv
    calls.setLen(0)
    check store().update(wl, raiseApp("u2", 2000)).outcome == uoWritten
    check calls == @["GET " & base & "/" & name, "PUT " & base & "/" & name]
    check objs[name].rv > rv
    check decode(objs[name].text).containers["app"].appliedUntil == 2000

  test "the same event again writes nothing (idempotent through the rule)":
    discard store().update(wl, raiseApp("u1", 1000))
    calls.setLen(0)
    check store().update(wl, raiseApp("u1", 1000)).outcome == uoUnchanged
    check calls.len == 1

  test "a conflict: read again and apply the same rule again; the other writer's work stays":
    discard store().update(wl, raiseApp("u1", 1000))
    interfere = 1
    let r = store().update(wl, raiseApp("u2", 2000))
    check r.outcome == uoWritten
    check r.tries == 2
    let d = decode(objs[configMapName(wl)].text)
    check "sidecar0" in d.containers          # not lost
    check d.containers["app"].appliedUntil == 2000

  test "conflicts all the time: it gives up after the tries, and says so":
    discard store().update(wl, raiseApp("u1", 1000))
    interfere = 10
    let r = store().update(wl, raiseApp("u2", 2000), maxTries = 3)
    check r.outcome == uoConflicts
    check r.tries == 3
    check decode(objs[configMapName(wl)].text).containers["app"].appliedUntil == 1000

  test "a create that finds the object there is a conflict, then a replace":
    createRace = 1
    let r = store().update(wl, raiseApp("u1", 1000))
    check r.outcome == uoWritten
    check r.tries == 2
    let d = decode(objs[configMapName(wl)].text)
    check "sidecar" in d.containers and "app" in d.containers

  test "a newer schema is never rewritten":
    let name = configMapName(wl)
    seed(name, encode(newDoc(wl)).replace("\"schema\":1", "\"schema\":2"))
    let before = objs[name]
    check store().load(wl).state == lsNewerSchema
    calls.setLen(0)
    let r = store().update(wl, raiseApp("u1", 1000))
    check r.outcome == uoRefused
    check calls.len == 1                       # the read only
    check objs[name] == before

  test "an unreadable ConfigMap is never rewritten; it is not 'no floor'":
    let name = configMapName(wl)
    seed(name, "not json")
    check store().load(wl).state == lsUnreadable
    check store().update(wl, raiseApp("u1", 1000)).outcome == uoRefused
    check objs[name].text == "not json"

  test "a ConfigMap that holds another workload is unreadable":
    seed(configMapName(wl), encode(newDoc(WorkloadRef(namespace: "x", kind: "Deployment", name: "y"))))
    let l = store().load(wl)
    check l.state == lsUnreadable
    check "another workload" in l.detail

  test "no right to read, no right to write, a dead server":
    denyRead = true
    check store().load(wl).state == lsUnreadable
    check store().update(wl, raiseApp("u1", 1000)).outcome == uoRefused
    reset()
    denyWrite = true
    check store().update(wl, raiseApp("u1", 1000)).outcome == uoDenied
    check objs.len == 0
    reset()
    boom = true
    let l = store().load(wl)
    check l.state == lsUnreadable
    check "connection refused" in l.detail
    check store().update(wl, raiseApp("u1", 1000)).outcome == uoRefused

  test "a document above the limit is a failure, not a write":
    let r = store().update(wl, proc (d: var FloorDoc): bool =
      for i in 0 ..< 1500:
        discard applyEvent(d, oom("u" & $i, 1000 + int64(i), "container-number-" & $i), s, 1000,
                           "registry.example/app@sha256:" & sha256Hex($i))
      true)
    check r.outcome == uoFailed
    check objs.len == 0

suite "the listing":
  setup: reset()

  proc workloads(n: int): seq[WorkloadRef] =
    for i in 1 .. n:
      result.add WorkloadRef(namespace: "ns" & $i, kind: "Deployment", name: "w" & $i)

  test "all the floors, in pages, with the continue token encoded":
    for w in workloads(5):
      var d = newDoc(w)
      discard applyEvent(d, oom("u", 1000), s, 1000)
      seed(configMapName(w), encode(d))
    let res = store().listAll()
    check res.error == ""
    check res.items.len == 5
    check calls.len == 3                       # 2 + 2 + 1
    check "continue=tok%3D%3D-2" in calls[1]
    for w in workloads(5):
      let l = res.find(w)
      check l.state == lsOk
      check l.doc.workload == w
    check res.find(WorkloadRef(namespace: "none", kind: "Pod", name: "p")).state == lsAbsent

  test "a broken or misnamed entry is unreadable for its own workload; the rest is read":
    let ws = workloads(3)
    var d1 = newDoc(ws[0])
    discard applyEvent(d1, oom("u", 1000), s, 1000)
    seed(configMapName(ws[0]), encode(d1))
    seed(configMapName(ws[1]), "garbage")
    seed(configMapName(ws[2]), encode(newDoc(ws[0])))   # the name of ws[2], the document of ws[0]
    let res = store().listAll()
    check res.error == ""
    check res.find(ws[0]).state == lsOk
    check res.find(ws[1]).state == lsUnreadable
    check res.find(ws[2]).state == lsUnreadable
    check "does not match" in res.find(ws[2]).detail

  test "a failed listing is an error, not an empty store":
    failList = true
    let res = store().listAll()
    check res.error.len > 0
    check "403" in res.error
