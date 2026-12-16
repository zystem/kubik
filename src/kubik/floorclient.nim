## The client of the store of OOM floors: reads and writes the ConfigMaps of
## `floorstore` through the Kubernetes API (design: docs/design-oom-floor-store.md).
##
## It takes a `Send` (a method, a path, a body), so a test can answer in place of
## the API server. Rules it keeps:
##  * a ConfigMap that cannot be read, or that has a newer `schema`, is **never
##    rewritten**, and the caller is told, so that it gives no lower memory
##    recommendation for that workload (an unreadable floor is not "no floor");
##  * a write carries the `resourceVersion` that was read; on a conflict the
##    document is read again and the same rule is applied again (at most
##    `MaxTries`);
##  * a create that finds the object already there is a conflict too.

import std/[json, httpcore, strutils, tables, uri]
import ./[usage, floorstore, jsonsafe]

const
  MaxTries* = 5
  PageSize = 500
  MaxPages = 1000
  ManagedByLabel* = "app.kubernetes.io/managed-by"
  KindLabel* = "kubik.zystem.io/kind"
  KindValue* = "oom-floor"

type
  Send* = proc (meth: HttpMethod, pathAndQuery, body: string): Reply {.gcsafe.}

  FloorStore* = object
    send*: Send
    namespace*: string

  LoadState* = enum
    lsOk, lsAbsent, lsUnreadable, lsNewerSchema
  Loaded* = object
    state*: LoadState
    doc*: FloorDoc
    resourceVersion*: string
    detail*: string                      ## why, when not `lsOk`/`lsAbsent`

  ListResult* = object
    items*: Table[string, Loaded]        ## by the name of the ConfigMap
    error*: string                       ## not empty: the listing failed, trust nothing in `items`

  SaveOutcome* = enum
    soOk, soConflict, soDenied, soFailed
  SaveResult* = object
    outcome*: SaveOutcome
    resourceVersion*: string
    detail*: string

  UpdateOutcome* = enum
    uoWritten, uoUnchanged, uoRefused, uoConflicts, uoDenied, uoFailed
  UpdateResult* = object
    outcome*: UpdateOutcome
    detail*: string
    tries*: int

proc newFloorStore*(send: Send, namespace: string): FloorStore =
  ## `namespace` is where the ConfigMaps live (`--state-namespace`).
  if namespace.len == 0 or namespace.len > 63 or
     not namespace.allCharsInSet({'a'..'z', '0'..'9', '-'}):
    raise newException(FloorError, "bad state namespace '" & namespace & "'")
  FloorStore(send: send, namespace: namespace)

proc base(st: FloorStore): string = "/api/v1/namespaces/" & st.namespace & "/configmaps"

proc message(body: string): string =
  ## The `message` of a Status, or the start of whatever came back.
  try:
    let j = parseJsonText(body)
    if j.kind == JObject and j.hasKey("message") and j["message"].kind == JString:
      return j["message"].getStr
  except CatchableError:
    discard
  body[0 ..< min(body.len, 200)]

proc call(st: FloorStore, meth: HttpMethod, path, body: string): Reply =
  try: st.send(meth, path, body)
  except CatchableError as e: (0, "request failed: " & e.msg)

proc resourceVersionOf(j: JsonNode): string =
  if j.kind == JObject and j.hasKey("metadata") and j["metadata"].kind == JObject and
     j["metadata"].hasKey("resourceVersion") and j["metadata"]["resourceVersion"].kind == JString:
    j["metadata"]["resourceVersion"].getStr
  else: ""

proc parseItem(item: JsonNode): Loaded =
  ## One ConfigMap object. Never raises.
  result.resourceVersion = resourceVersionOf(item)
  if item.kind != JObject or not item.hasKey("data") or item["data"].kind != JObject or
     not item["data"].hasKey(DataKey) or item["data"][DataKey].kind != JString:
    return Loaded(state: lsUnreadable, resourceVersion: result.resourceVersion,
                  detail: "no '" & DataKey & "' in the ConfigMap")
  try:
    result.doc = decode(item["data"][DataKey].getStr)
    result.state = lsOk
  except FloorSchemaError as e:
    result.state = lsNewerSchema
    result.detail = e.msg
  except FloorError as e:
    result.state = lsUnreadable
    result.detail = e.msg

proc load*(st: FloorStore, w: WorkloadRef): Loaded =
  ## The floors of one workload. 404 is `lsAbsent` with an empty document.
  let name = configMapName(w)
  let r = st.call(HttpGet, st.base & "/" & name, "")
  case r.code
  of 200:
    var j: JsonNode
    try: j = parseJsonText(r.body)
    except CatchableError: return Loaded(state: lsUnreadable, detail: "the answer is not JSON")
    result = parseItem(j)
    if result.state == lsOk and result.doc.workload != w:
      result = Loaded(state: lsUnreadable, resourceVersion: result.resourceVersion,
                      detail: "the ConfigMap holds another workload")
  of 404:
    result = Loaded(state: lsAbsent, doc: newDoc(w))
  of 401, 403:
    result = Loaded(state: lsUnreadable, detail: "no right to read: " & message(r.body))
  else:
    result = Loaded(state: lsUnreadable,
                    detail: "HTTP " & $r.code & ": " & message(r.body))

proc listAll*(st: FloorStore): ListResult =
  ## All the floors, one `list` with the label, paged. A failure anywhere sets `error`.
  let selector = encodeUrl(KindLabel & "=" & KindValue, usePlus = false)
  var token = ""
  for page in 1 .. MaxPages:
    var path = st.base & "?labelSelector=" & selector & "&limit=" & $PageSize
    if token.len > 0: path.add "&continue=" & encodeUrl(token, usePlus = false)
    let r = st.call(HttpGet, path, "")
    if r.code != 200:
      result.error = "listing: HTTP " & $r.code & ": " & message(r.body)
      return
    var j: JsonNode
    try: j = parseJsonText(r.body)
    except CatchableError:
      result.error = "listing: the answer is not JSON"
      return
    if j.kind != JObject or not j.hasKey("items") or j["items"].kind != JArray:
      result.error = "listing: no 'items'"
      return
    for item in j["items"].elems:
      if item.kind == JObject and item.hasKey("metadata") and
         item["metadata"].kind == JObject and item["metadata"].hasKey("name") and
         item["metadata"]["name"].kind == JString:
        let name = item["metadata"]["name"].getStr
        var l = parseItem(item)
        if l.state == lsOk and configMapName(l.doc.workload) != name:
          l = Loaded(state: lsUnreadable, resourceVersion: l.resourceVersion,
                     detail: "the name does not match the workload inside")
        result.items[name] = l
    token = ""
    if j.hasKey("metadata") and j["metadata"].kind == JObject and
       j["metadata"].hasKey("continue") and j["metadata"]["continue"].kind == JString:
      token = j["metadata"]["continue"].getStr
    if token.len == 0: return
  result.error = "listing: more than " & $MaxPages & " pages"

proc find*(res: ListResult, w: WorkloadRef): Loaded =
  ## The entry of a workload in a listing (`lsAbsent` when there is none).
  let name = configMapName(w)
  if name in res.items: res.items[name] else: Loaded(state: lsAbsent, doc: newDoc(w))

proc body(st: FloorStore, w: WorkloadRef, doc: FloorDoc, rv: string): string =
  var meta = newJObject()
  meta["name"] = %configMapName(w)
  meta["namespace"] = %st.namespace
  meta["labels"] = %*{ManagedByLabel: "kubik", KindLabel: KindValue}
  if rv.len > 0: meta["resourceVersion"] = %rv
  var data = newJObject()
  data[DataKey] = %encode(doc)
  $(%*{"apiVersion": "v1", "kind": "ConfigMap", "metadata": meta, "data": data})

proc save*(st: FloorStore, w: WorkloadRef, doc: FloorDoc, rv: string): SaveResult =
  ## `rv` empty: create. Otherwise replace the object that had this `resourceVersion`.
  var payload: string
  try: payload = st.body(w, doc, rv)
  except FloorError as e: return SaveResult(outcome: soFailed, detail: e.msg)
  let r =
    if rv.len == 0: st.call(HttpPost, st.base, payload)
    else: st.call(HttpPut, st.base & "/" & configMapName(w), payload)
  case r.code
  of 200, 201:
    var newRv = ""
    try: newRv = resourceVersionOf(parseJsonText(r.body))
    except CatchableError: discard
    SaveResult(outcome: soOk, resourceVersion: newRv)
  of 409:
    SaveResult(outcome: soConflict, detail: message(r.body))
  of 401, 403:
    SaveResult(outcome: soDenied, detail: "no right to write: " & message(r.body))
  else:
    SaveResult(outcome: soFailed, detail: "HTTP " & $r.code & ": " & message(r.body))

proc update*(st: FloorStore, w: WorkloadRef, change: proc (doc: var FloorDoc): bool,
             maxTries = MaxTries): UpdateResult =
  ## Reads the document, applies `change` (true: it changed something), writes it.
  ## On a conflict reads again and applies `change` again: it must be a function of the
  ## document (the rules of `floorstore` are). Nothing is written for an unreadable
  ## or newer document, and nothing when `change` returns false.
  for attempt in 1 .. max(1, maxTries):
    result.tries = attempt
    let l = st.load(w)
    if l.state in {lsUnreadable, lsNewerSchema}:
      result.outcome = uoRefused
      result.detail = l.detail
      return
    var doc = l.doc
    if not change(doc):
      result.outcome = uoUnchanged
      return
    let s = st.save(w, doc, if l.state == lsAbsent: "" else: l.resourceVersion)
    case s.outcome
    of soOk:
      result.outcome = uoWritten
      return
    of soConflict:
      result.detail = s.detail
    of soDenied:
      result.outcome = uoDenied
      result.detail = s.detail
      return
    of soFailed:
      result.outcome = uoFailed
      result.detail = s.detail
      return
  result.outcome = uoConflicts
