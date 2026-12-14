import std/[strutils, tables]
import unittest2
import kubik/[usage, floorstore, terminations, ringevents]

proc rec(f: varargs[string]): string = f.join("\t")

let
  oom = rec("terminated", "OOMKilled", "shop", "cart-1", "app", "137", "1765000050", "1765000100", "3", "1", "7",
            "524288000", "536870912", "268435456", "Burstable", "n1", "u1")
  plain = rec("terminated", "Error", "shop", "cart-2", "app", "1", "1765000300", "1765000300", "1", "0", "2",
              "-", "-", "-", "Guaranteed", "n2", "u3")
  evicted = rec("evicted", "Evicted", "shop", "cart-3", "-", "0", "1765000200", "1765000200", "1", "0", "0",
                "-", "-", "-", "BestEffort", "n1", "u2")

proc serve(code: int, body: string, asked: ref seq[string] = nil): Fetch =
  result = proc (p: string): Reply {.gcsafe.} =
    {.cast(gcsafe).}:
      if asked != nil: asked[].add p
    (code, body)

suite "the records":
  test "17 fields, '-' is none, oldest lastAt first":
    let r = parseEvents(plain & "\n" & oom & "\n" & evicted & "\n")
    check r.skipped == 0
    check r.items.len == 3
    check r.items[0].uid == "u1" and r.items[1].uid == "u2" and r.items[2].uid == "u3"
    let o = r.items[0]
    check o.ns == "shop" and o.pod == "cart-1" and o.container == "app" and o.reason == "OOMKilled"
    check o.exitCode == 137 and o.firstAt == 1765000050 and o.lastAt == 1765000100
    check o.count == 3 and o.missed == 1 and o.restartCount == 7
    check o.workingSet == 524288000 and o.memLimit == 536870912 and o.memRequest == 268435456
    check o.qos == "Burstable" and o.node == "n1" and not o.evicted
    let e = r.items[1]
    check e.evicted and e.container == "" and e.reason == "Evicted" and e.memLimit == 0
    let p = r.items[2]
    check p.workingSet == 0 and p.memLimit == 0 and p.memRequest == 0       # none, not a measured zero

  test "lines that cannot be read are counted, never turned into records":
    let body = [oom,
                "too\tshort",
                "",
                rec("terminated", "Error", "a", "p", "c", "x", "1", "2", "1", "0", "0", "-", "-", "-", "-", "n", "u"),
                rec("weird", "Error", "a", "p", "c", "1", "1", "2", "1", "0", "0", "-", "-", "-", "-", "n", "u"),
                rec("terminated", "Error", "a", "p", "c", "1", "1", "-", "1", "0", "0", "-", "-", "-", "-", "n", "u"),
                rec("terminated", "Error", "a", "", "c", "1", "1", "2", "1", "0", "0", "-", "-", "-", "-", "n", "u")].join("\n")
    let r = parseEvents(body)
    check r.items.len == 1
    check r.skipped == 5

  test "a later ringstore may add fields at the end":
    let r = parseEvents(oom & "\textra\tmore\n")
    check r.items.len == 1
    check r.items[0].uid == "u1"

suite "the request":
  test "no parameters, and every parameter encoded":
    check eventsPath(EventsQuery()) == "/apis/ringstore.zystem.io/v1alpha1/events"
    let p = eventsPath(EventsQuery(fromT: 100, toT: 200, kind: "terminated", reason: "OOM Killed&x", namespace: "a b"))
    check p == "/apis/ringstore.zystem.io/v1alpha1/events?from=100&to=200&kind=terminated&reason=OOM%20Killed%26x&namespace=a%20b"

  test "readEvents asks the path and reads the body":
    var asked = new seq[string]
    let r = readEvents(serve(200, oom & "\n", asked), EventsQuery(kind: "terminated", fromT: 5))
    check asked[] == @["/apis/ringstore.zystem.io/v1alpha1/events?from=5&kind=terminated"]
    check r.items.len == 1

  test "an empty answer is no records (the caller cannot tell 'off' from 'none')":
    let r = readEvents(serve(200, ""))
    check r.items.len == 0 and r.skipped == 0

  test "a refusal is a SourceError that says what to do":
    for (code, word) in [(404, "older than 0.2.0"), (403, "RBAC"), (400, "HTTP 400"), (500, "HTTP 500")]:
      try:
        discard readEvents(serve(code, "no"))
        fail()
      except SourceError as e:
        check word in e.msg
    let raising: Fetch = proc (p: string): Reply {.gcsafe.} = raise newException(IOError, "no route")
    expect SourceError: discard readEvents(raising)

  test "a bad kind is refused before any request":
    var asked = new seq[string]
    expect SourceError: discard readEvents(serve(200, "", asked), EventsQuery(kind: "oom"))
    check asked[].len == 0

suite "into the floor":
  test "an OOM raises it once, an eviction and another reason set none":
    let r = readEvents(serve(200, [oom, evicted, plain].join("\n")))
    var doc = newDoc(WorkloadRef(namespace: "shop", kind: "Deployment", name: "cart"))
    let s = Settings()
    var results: seq[ApplyResult]
    for round in 1 .. 2:
      for t in r.items: results.add applyEvent(doc, t.toOomEvent, s, 1765000500)
    check results == @[arRaised, arIgnored, arIgnored, arStale, arIgnored, arIgnored]
    check doc.containers["app"].floorBytes == withMargin(536870912, s)
    check doc.containers["app"].appliedUntil == 1765000100
