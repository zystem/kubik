import std/strutils
import unittest2
import kubik/[usage, ringstore]

const keys = "pcpu\tn1\tapp\tweb-0\t-\npmem\tn1\tapp\tweb-0\t-\npcpu\tn2\tapp\tweb-0\t-\nncpu\tn1\t-\t-\t-\n"

var paths: seq[string]

proc fake(): Fetch =
  result = proc (p: string): Reply {.gcsafe.} =
    {.cast(gcsafe).}: paths.add p
    if p.endsWith("/series"): (200, keys)
    elif "pcpu%09n1" in p: (200, "100 1.0\n110 2.0\n120 4.0\n")
    elif "pcpu%09n2" in p: (200, "130 0.5\n140 1.5\n")
    elif "pmem" in p: (200, "100 1000\n110 2000\n")
    else: (404, "no")

suite "ringstore source":
  test "parsing":
    check parseKeys(keys).len == 4
    check parseRange("lane x\n5 1.5\n6 nan\nbad line here\n7 2").len == 2
    check cpuRate(@[(t: 0'i64, v: 5.0), (t: 10'i64, v: 6.0), (t: 20'i64, v: 0.5), (t: 30'i64, v: 1.5)]) ==
      @[(t: 10'i64, v: 0.1), (t: 30'i64, v: 0.1)]

  test "cpu of a pod that moved nodes is stitched in time":
    paths.setLen 0
    let src = newRingstoreSource(fake(), Usage(name: "metrics"))
    check src.hasHistory
    let s = src.history(HistoryQuery(metric: mCpu, pods: @[PodRef(ns: "app", pod: "web-0"), PodRef(ns: "app", pod: "gone")],
                                     fromT: 0, toT: 200, step: 10))
    check s.len == 1
    check s[0].points == @[(t: 110'i64, v: 0.1), (t: 120'i64, v: 0.2), (t: 140'i64, v: 0.1)]
    check "from=0&to=200" in paths[1]

  test "memory is taken as it is":
    paths.setLen 0
    let s = newRingstoreSource(fake(), Usage()).history(
      HistoryQuery(metric: mMem, pods: @[PodRef(ns: "app", pod: "web-0")], fromT: 0, toT: 200, step: 10))
    check s[0].points.len == 2 and s[0].points[1].v == 2000.0

  test "errors":
    let src = newRingstoreSource(proc (p: string): Reply {.gcsafe.} = (403, "Forbidden"), Usage())
    expect SourceError: discard src.history(HistoryQuery(metric: mCpu))
