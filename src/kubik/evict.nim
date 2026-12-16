## Eviction of one pod, after the user has confirmed it (the only write kubik makes to pods).
##
## It uses the Eviction API (`policy/v1`), never a plain delete: the API server checks the
## PodDisruptionBudgets and answers 429 when the pod may not go now. Before it sends the request it
## reads the pod again and checks that it is the pod the user saw (same uid, same node, not already
## terminating); the request carries the uid as a precondition, so a pod that took the name
## in the meantime is not evicted.
##
## It takes a `Fetch` (GET) and a `Send` (POST) so that a test can answer in place of the API server.

import std/[json, httpcore, strutils]
import ./[usage, floorclient, jsonsafe]

type
  Outcome* = enum
    eoEvicted       ## the API server accepted the eviction: the pod is being deleted
    eoRefused       ## 429: a PodDisruptionBudget does not allow it now (or the API server limits the rate)
    eoForbidden     ## 401/403: the credentials may not create `pods/eviction`
    eoGone          ## the pod is not there any more
    eoChanged       ## not the pod the user saw (other uid or node), or already terminating, or 409/422
    eoFailed        ## anything else
  EvictResult* = object
    outcome*: Outcome
    message*: string          ## one line for the status line

proc nameOk(s: string): bool =
  ## Namespaces and pod names are DNS names; anything else never goes into a path.
  s.len > 0 and s.len <= 253 and s.allCharsInSet({'a'..'z', '0'..'9', '-', '.'})

proc eviction*(ns, pod, uid: string): string =
  $(%*{"apiVersion": "policy/v1", "kind": "Eviction",
       "metadata": {"name": pod, "namespace": ns},
       "deleteOptions": {"preconditions": {"uid": uid}}})

proc statusMessage(body: string): string =
  ## The `message` of a Status object, cut; "" when the body is not one.
  try:
    let m = parseJsonText(body){"message"}.getStr
    result = if m.len > 100: m[0 ..< 100] & "..." else: m
  except CatchableError: discard

proc podPath*(ns, pod: string): string = "/api/v1/namespaces/" & ns & "/pods/" & pod

proc evictPod*(fetch: Fetch, send: Send, ns, pod, uid, node: string): EvictResult =
  ## `uid` and `node` are what the user saw; both are required.
  if not nameOk(ns) or not nameOk(pod) or uid.len == 0 or node.len == 0:
    return EvictResult(outcome: eoFailed, message: "not sent: the pod has no usable name, uid or node")
  let g = fetch(podPath(ns, pod))
  if g.code == 404: return EvictResult(outcome: eoGone, message: "the pod is gone already")
  if g.code in [401, 403]:
    return EvictResult(outcome: eoForbidden, message: "not allowed to read the pod (HTTP " & $g.code & ")")
  if g.code != 200: return EvictResult(outcome: eoFailed, message: "could not read the pod (HTTP " & $g.code & ")")
  var doc: JsonNode
  try: doc = parseJsonText(g.body)
  except CatchableError: return EvictResult(outcome: eoFailed, message: "the pod was not valid JSON")
  if at(doc, "metadata", "uid").getStr != uid:
    return EvictResult(outcome: eoChanged, message: "not evicted: another pod has this name now")
  if at(doc, "spec", "nodeName").getStr != node:
    return EvictResult(outcome: eoChanged, message: "not evicted: the pod is on another node now")
  if at(doc, "metadata", "deletionTimestamp").getStr.len > 0:
    return EvictResult(outcome: eoChanged, message: "not evicted: the pod is terminating already")
  let r = send(HttpPost, podPath(ns, pod) & "/eviction", eviction(ns, pod, uid))
  let why = statusMessage(r.body)
  let tail = if why.len > 0: ": " & why else: ""
  case r.code
  of 200, 201: EvictResult(outcome: eoEvicted, message: "evicted " & ns & "/" & pod & " (the controller starts a new one)")
  of 429: EvictResult(outcome: eoRefused, message: "refused (HTTP 429): a PodDisruptionBudget does not allow it now" & tail)
  of 401, 403: EvictResult(outcome: eoForbidden, message: "not allowed to evict (HTTP " & $r.code & "): needs create on pods/eviction" & tail)
  of 404: EvictResult(outcome: eoGone, message: "the pod is gone already")
  of 409, 422: EvictResult(outcome: eoChanged, message: "not evicted: the pod changed (HTTP " & $r.code & ")" & tail)
  else: EvictResult(outcome: eoFailed, message: "failed (HTTP " & $r.code & ")" & tail)
