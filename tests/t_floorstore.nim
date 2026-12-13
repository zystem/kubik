import std/[json, strutils, tables]
import unittest2
import kubik/floorstore

const
  Mi = 1024'i64 * 1024
  now0 = 1_800_000_000'i64
  day = 86400'i64

let
  s = Settings()
  wl = WorkloadRef(namespace: "shop", kind: "Deployment", name: "cart")

proc oom(uid: string, lastAt: int64, limit, ws: int64, container = "app"): OomEvent =
  OomEvent(kind: "terminated", reason: "OOMKilled", container: container, uid: uid,
           lastAt: lastAt, memLimit: limit, workingSet: ws)

suite "sha256 and the name":
  test "known vectors":
    check sha256Hex("") == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    check sha256Hex("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    # 56 bytes: the padding needs a second block
    check sha256Hex("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq") ==
      "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"

  test "the name is stable, short, and depends on all three parts":
    let n = configMapName(wl)
    check n == configMapName(wl)
    check n.startsWith("oomfloor-")
    check n.len == 9 + 16
    check n == "oomfloor-" & sha256Hex("shop/Deployment/cart")[0 ..< 16]
    check n != configMapName(WorkloadRef(namespace: "shop", kind: "StatefulSet", name: "cart"))
    check n != configMapName(WorkloadRef(namespace: "shop2", kind: "Deployment", name: "cart"))
    check n != configMapName(WorkloadRef(namespace: "shop", kind: "Deployment", name: "cart2"))

suite "numbers":
  test "margin: a ratio, and at least the minimum in bytes":
    check withMargin(512 * Mi, s) == 644245095            # 512 MiB * 1.2, rounded up
    check withMargin(100 * Mi, s) == 200 * Mi             # the minimum of 100 MiB wins
    check withMargin(0, s) == 0
    check withMargin(512 * Mi, Settings(margin: 0.5, marginMinBytes: 0)) == 512 * Mi  # never below 1

  test "target: the larger of limit with margin and the working set":
    check floorTarget(oom("u", 1, 512 * Mi, 500 * Mi), s) == 644245095
    check floorTarget(oom("u", 1, 512 * Mi, 700 * Mi), s) == 700 * Mi
    check floorTarget(oom("u", 1, 0, 300 * Mi), s) == 300 * Mi
    check floorTarget(oom("u", 1, 0, 0), s) == 0

suite "events":
  test "an OOM raises the floor and writes why":
    var d = newDoc(wl)
    check applyEvent(d, oom("u1", 1000, 512 * Mi, 500 * Mi), s, now0, "img:1") == arRaised
    let c = d.containers["app"]
    check c.floorBytes == 644245095
    check c.source == fsOom
    check c.setAt == now0
    check c.appliedUntil == 1000
    check c.appliedUids == @["u1"]
    check c.image == "img:1"
    check c.evidence.eventUid == "u1"
    check c.evidence.memLimit == 512 * Mi
    check c.log.len == 1
    check c.log[0].kind == dkRaise
    check c.log[0].oldBytes == 0
    check c.log[0].newBytes == 644245095
    check c.log[0].by == "kubik"

  test "the same event twice counts once; the document does not change":
    var d = newDoc(wl)
    let ev = oom("u1", 1000, 512 * Mi, 500 * Mi)
    check applyEvent(d, ev, s, now0) == arRaised
    let before = encode(d)
    check applyEvent(d, ev, s, now0 + 5) == arStale
    check encode(d) == before

  test "two events with the same lastAt but other uids both count":
    var d = newDoc(wl)
    check applyEvent(d, oom("u1", 1000, 512 * Mi, 500 * Mi), s, now0) == arRaised
    check applyEvent(d, oom("u2", 1000, 1024 * Mi, 900 * Mi), s, now0) == arRaised
    check d.containers["app"].appliedUids == @["u1", "u2"]
    check d.containers["app"].floorBytes == withMargin(1024 * Mi, s)

  test "an older event after a newer one is stale":
    var d = newDoc(wl)
    check applyEvent(d, oom("u2", 2000, 512 * Mi, 500 * Mi), s, now0) == arRaised
    check applyEvent(d, oom("u1", 1000, 4096 * Mi, 4000 * Mi), s, now0) == arStale
    check d.containers["app"].floorBytes == 644245095

  test "a smaller OOM never lowers the floor, but it is remembered":
    var d = newDoc(wl)
    check applyEvent(d, oom("u1", 1000, 1024 * Mi, 1000 * Mi), s, now0) == arRaised
    let f = d.containers["app"].floorBytes
    check applyEvent(d, oom("u2", 2000, 256 * Mi, 250 * Mi), s, now0 + 10) == arAdvanced
    check d.containers["app"].floorBytes == f
    check d.containers["app"].appliedUntil == 2000
    check d.containers["app"].log.len == 1

  test "an eviction, another reason, and an OOM with no numbers set no floor":
    var d = newDoc(wl)
    var ev = oom("u1", 1000, 512 * Mi, 500 * Mi)
    ev.kind = "evicted"
    ev.reason = "Evicted"
    check applyEvent(d, ev, s, now0) == arIgnored
    ev = oom("u1", 1000, 512 * Mi, 500 * Mi)
    ev.reason = "Error"
    check applyEvent(d, ev, s, now0) == arIgnored
    check applyEvent(d, oom("u1", 1000, 0, 0), s, now0) == arNoData
    check d.containers.len == 0

  test "applyEvents sorts by time and counts the raises":
    var d = newDoc(wl)
    let n = applyEvents(d, @[oom("u2", 2000, 1024 * Mi, 1000 * Mi),
                             oom("u1", 1000, 256 * Mi, 250 * Mi)], s, now0)
    check n == 2                       # 1000 first (raises), then 2000 (raises more)
    check d.containers["app"].log.len == 2
    check d.containers["app"].appliedUntil == 2000

  test "containers of one workload are kept apart":
    var d = newDoc(wl)
    check applyEvent(d, oom("u1", 1000, 512 * Mi, 500 * Mi, "app"), s, now0) == arRaised
    check applyEvent(d, oom("u1", 1000, 128 * Mi, 120 * Mi, "sidecar"), s, now0) == arRaised
    check d.containers.len == 2
    check floorOf(d, "app") == 644245095
    check floorOf(d, "sidecar") == 228 * Mi        # the 100 MiB minimum wins
    check floorOf(d, "none") == 0

  test "a recommendation is never below the floor":
    var d = newDoc(wl)
    discard applyEvent(d, oom("u1", 1000, 512 * Mi, 500 * Mi), s, now0)
    check atLeastFloor(d, "app", 100 * Mi) == 644245095
    check atLeastFloor(d, "app", 900 * Mi) == 900 * Mi
    check atLeastFloor(d, "other", 100 * Mi) == 100 * Mi

  test "the log keeps the newest decisions only":
    var d = newDoc(wl)
    let small = Settings(logMax: 5)
    for i in 1 .. 12:
      discard applyEvent(d, oom("u" & $i, int64(i) * 100, int64(i) * 512 * Mi, 0), small, now0 + i)
    let log = d.containers["app"].log
    check log.len == 5
    check log[^1].newBytes == withMargin(12 * 512 * Mi, small)
    check log[0].newBytes == withMargin(8 * 512 * Mi, small)

suite "lowering":
  proc raised(): FloorDoc =
    result = newDoc(wl)
    discard applyEvent(result, oom("u1", 1000, 1024 * Mi, 1000 * Mi), s, now0, "img:1")

  test "the button replaces the floor and writes who and the old value":
    var d = raised()
    let old = d.containers["app"].floorBytes
    check lowerByButton(d, "app", 600 * Mi, "anna", now0 + 50, s, "img:2")
    let c = d.containers["app"]
    check c.floorBytes == 600 * Mi
    check c.source == fsButton
    check c.image == "img:2"
    check c.log[^1].kind == dkLowerButton
    check c.log[^1].by == "anna"
    check c.log[^1].oldBytes == old
    check c.log[^1].newBytes == 600 * Mi

  test "the button does not raise, and refuses bad input":
    var d = raised()
    check not lowerByButton(d, "app", 9000 * Mi, "anna", now0, s)
    check d.containers["app"].log.len == 1
    expect FloorError: discard lowerByButton(d, "nope", 1 * Mi, "anna", now0, s)
    expect FloorError: discard lowerByButton(d, "app", 1 * Mi, "", now0, s)
    expect FloorError: discard lowerByButton(d, "app", 0, "anna", now0, s)

  test "an event older than the button does not raise the floor again":
    var d = raised()
    check lowerByButton(d, "app", 600 * Mi, "anna", now0 + 50, s)
    check applyEvent(d, oom("u1", 1000, 1024 * Mi, 1000 * Mi), s, now0 + 60) == arStale
    check d.containers["app"].floorBytes == 600 * Mi

  test "the quiet period: too soon, then lowered with evidence":
    var d = raised()
    let q = QuietEvidence(maxWorkingSet: 400 * Mi, reachedFloor: false, coverage: 0.95)
    check lowerIfQuiet(d, "app", q, now0 + 29 * day, s) == qrTooSoon
    check lowerIfQuiet(d, "app", q, now0 + 30 * day, s) == qrLowered
    let c = d.containers["app"]
    check c.floorBytes == withMargin(400 * Mi, s)
    check c.source == fsQuiet
    check c.log[^1].kind == dkLowerQuiet
    # a new quiet period starts from the lowering
    check lowerIfQuiet(d, "app", q, now0 + 31 * day, s) == qrTooSoon

  test "the quiet period needs coverage; no replica for a month is no evidence":
    var d = raised()
    let thin = QuietEvidence(maxWorkingSet: 400 * Mi, coverage: 0.2)
    check lowerIfQuiet(d, "app", thin, now0 + 40 * day, s) == qrNoEvidence
    let none = QuietEvidence(maxWorkingSet: 0, coverage: 0.0)
    check lowerIfQuiet(d, "app", none, now0 + 40 * day, s) == qrNoEvidence
    check d.containers["app"].floorBytes == withMargin(1024 * Mi, s)   # not changed

  test "a sample at the floor, or a plan that is not lower, keeps the floor":
    var d = raised()
    let f = d.containers["app"].floorBytes
    check lowerIfQuiet(d, "app", QuietEvidence(maxWorkingSet: 100 * Mi, reachedFloor: true,
                                               coverage: 1.0), now0 + 40 * day, s) == qrReached
    check lowerIfQuiet(d, "app", QuietEvidence(maxWorkingSet: f, coverage: 1.0),
                       now0 + 40 * day, s) == qrReached
    check lowerIfQuiet(d, "app", QuietEvidence(maxWorkingSet: f - 10 * Mi, coverage: 1.0),
                       now0 + 40 * day, s) == qrNotLower
    check lowerIfQuiet(d, "nope", QuietEvidence(maxWorkingSet: 1 * Mi, coverage: 1.0),
                       now0 + 40 * day, s) == qrNoFloor
    check d.containers["app"].floorBytes == f

  test "a smaller OOM inside the period restarts it":
    var d = raised()
    let q = QuietEvidence(maxWorkingSet: 400 * Mi, coverage: 0.95)
    # an OOM that does not raise the floor still ends the quiet
    check applyEvent(d, oom("u2", now0 + 20 * day, 128 * Mi, 100 * Mi), s, now0 + 20 * day) == arAdvanced
    check lowerIfQuiet(d, "app", q, now0 + 40 * day, s) == qrTooSoon
    check lowerIfQuiet(d, "app", q, now0 + 51 * day, s) == qrLowered

suite "new version":
  test "a new image is written once and changes no floor":
    var d = newDoc(wl)
    discard applyEvent(d, oom("u1", 1000, 512 * Mi, 500 * Mi), s, now0, "img:1")
    let f = d.containers["app"].floorBytes
    check not noteVersion(d, "app", "img:1", now0 + 1, s)
    check noteVersion(d, "app", "img:2", now0 + 2, s)
    check not noteVersion(d, "app", "img:2", now0 + 3, s)
    check not noteVersion(d, "nope", "img:3", now0 + 3, s)
    check not noteVersion(d, "app", "", now0 + 3, s)
    check d.containers["app"].floorBytes == f
    check d.containers["app"].log[^1].kind == dkNewVersion
    check d.containers["app"].log.len == 2

suite "json":
  proc sample(): FloorDoc =
    result = newDoc(wl)
    discard applyEvent(result, oom("u1", 1000, 512 * Mi, 500 * Mi), s, now0, "img:1")
    discard applyEvent(result, oom("u9", 1500, 128 * Mi, 100 * Mi, "sidecar"), s, now0)
    discard lowerByButton(result, "app", 300 * Mi, "anna", now0 + 9, s)

  test "round trip keeps every field and the order":
    let d = sample()
    let text = encode(d)
    let back = decode(text)
    check encode(back) == text
    check back.schema == 1
    check back.workload == wl
    check back.containers.len == 2
    check back.containers["app"].floorBytes == 300 * Mi
    check back.containers["app"].log.len == 2
    check back.containers["app"].log[1].by == "anna"
    check back.containers["app"].appliedUids == @["u1"]
    var names: seq[string]
    for k in back.containers.keys: names.add k
    check names == @["app", "sidecar"]

  test "the document is the shape the design shows":
    let j = parseJson(encode(sample()))
    check j["schema"].getInt == 1
    check j["workload"]["name"].getStr == "cart"
    check j["containers"]["app"]["source"].getStr == "button"
    check j["containers"]["app"]["log"][0]["kind"].getStr == "raise"
    check j["containers"]["app"]["log"][1]["old"].getInt > 0

  test "a newer schema is refused with its own error":
    let text = encode(sample()).replace("\"schema\":1", "\"schema\":2")
    expect FloorSchemaError: discard decode(text)

  test "bad documents are refused, with the place in the message":
    let good = encode(sample())
    for bad in ["", "not json", "[]", "{}", """{"schema":"1"}""", """{"schema":0,"workload":{},"containers":{}}"""]:
      expect FloorError: discard decode(bad)
    expect FloorError: discard decode(good.replace("\"floorBytes\":", "\"floorBytes\":-"))
    expect FloorError: discard decode(good.replace("\"source\":\"button\"", "\"source\":\"magic\""))
    expect FloorError: discard decode(good.replace("\"name\":\"cart\"", "\"name\":\"\""))
    expect FloorError: discard decode(good.replace("\"log\":[", "\"log\":{\"x\":["))
    try:
      discard decode(good.replace("\"kind\":\"raise\"", "\"kind\":\"zzz\""))
      fail()
    except FloorError as e:
      check "containers.app.log[0].kind" in e.msg

  test "a document above the limit is refused on encode and on decode":
    var d = newDoc(wl)
    for i in 0 ..< 1500:
      discard applyEvent(d, oom("u" & $i, 1000 + int64(i), 512 * Mi, 500 * Mi, "container-number-" & $i),
                         s, now0, "registry.example/app@sha256:" & sha256Hex($i))
    expect FloorError: discard encode(d)
    expect FloorError: discard decode(repeat(' ', MaxDocBytes + 1))
