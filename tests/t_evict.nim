import std/[json, httpcore, strutils]
import unittest2
import kubik/[usage, evict, topology]

var
  sent: seq[(string, string)]
  podCode = 200
  podBody = ""
  postCode = 201
  postBody = ""

proc pod(uid = "u-1", node = "n1", terminating = false): string =
  var m = %*{"uid": uid, "name": "web-1", "namespace": "shop"}
  if terminating: m["deletionTimestamp"] = %"2026-12-14T10:00:00Z"
  $(%*{"metadata": m, "spec": {"nodeName": node}})

proc get(p: string): Reply {.gcsafe.} =
  {.cast(gcsafe).}:
    sent.add ("GET", p)
    (podCode, podBody)

proc post(m: HttpMethod, p, body: string): Reply {.gcsafe.} =
  {.cast(gcsafe).}:
    sent.add ($m, p & " " & body)
    (postCode, postBody)

proc reset() =
  sent.setLen 0
  podCode = 200
  podBody = pod()
  postCode = 201
  postBody = ""

proc go(): EvictResult = evictPod(get, post, "shop", "web-1", "u-1", "n1")

suite "eviction":
  test "the Eviction API, with the uid as a precondition":
    reset()
    let r = go()
    check r.outcome == eoEvicted
    check sent.len == 2
    check sent[1][0] == "POST"
    check sent[1][1].startsWith("/api/v1/namespaces/shop/pods/web-1/eviction ")
    let body = parseJson(sent[1][1].split(' ', 1)[1])
    check body["kind"].getStr == "Eviction"
    check body["apiVersion"].getStr == "policy/v1"
    check body["deleteOptions"]["preconditions"]["uid"].getStr == "u-1"

  test "a plain delete is never used":
    reset()
    discard go()
    for (m, _) in sent: check m in ["GET", "POST"]

  test "another uid, another node or a terminating pod: nothing is sent":
    reset()
    podBody = pod(uid = "u-2")
    check go().outcome == eoChanged
    podBody = pod(node = "n2")
    check go().outcome == eoChanged
    podBody = pod(terminating = true)
    check go().outcome == eoChanged
    for (m, _) in sent: check m == "GET"

  test "the pod is gone, or cannot be read":
    reset()
    podCode = 404
    check go().outcome == eoGone
    podCode = 403
    check go().outcome == eoForbidden
    podCode = 500
    check go().outcome == eoFailed
    podCode = 200
    podBody = "not json"
    check go().outcome == eoFailed

  test "429 is a PodDisruptionBudget refusal, with the server's words":
    reset()
    postCode = 429
    postBody = """{"kind":"Status","message":"Cannot evict pod as it would violate the pod's disruption budget."}"""
    let r = go()
    check r.outcome == eoRefused
    check "PodDisruptionBudget" in r.message and "disruption budget" in r.message

  test "403, 404, 409 and others":
    reset()
    postCode = 403
    check go().outcome == eoForbidden
    check "pods/eviction" in go().message
    postCode = 404
    check go().outcome == eoGone
    postCode = 409
    check go().outcome == eoChanged
    postCode = 500
    check go().outcome == eoFailed

  test "names that are not DNS names never reach a path":
    reset()
    check evictPod(get, post, "shop", "../x", "u-1", "n1").outcome == eoFailed
    check evictPod(get, post, "sh op", "web-1", "u-1", "n1").outcome == eoFailed
    check evictPod(get, post, "shop", "web-1", "", "n1").outcome == eoFailed
    check evictPod(get, post, "shop", "web-1", "u-1", "").outcome == eoFailed
    check sent.len == 0

  test "the topology keeps the uid and the terminating mark":
    let p = parsePod(%*{"metadata": {"name": "a", "namespace": "x", "uid": "abc", "deletionTimestamp": "2026-12-14T10:00:00Z"}, "spec": {"nodeName": "n"}})
    check p.uid == "abc" and p.terminating
