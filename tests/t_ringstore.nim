import std/strutils
import unittest2
import kubik/[usage, ringstore]

const keys = "pcpu\tn1\tapp\tweb-0\t-\npmem\tn1\tapp\tweb-0\t-\npcpu\tn2\tapp\tweb-0\t-\nncpu\tn1\t-\t-\t-\n" &
  "cmem\tn1\tapp\tweb-0\tapp\ncmem\tn1\tapp\tweb-0\tside\nccpu\tn1\tapp\tweb-0\tapp\nccpu\tn1\tapp\tweb-0\tside\n"

var paths: seq[string]

proc fake(): Fetch =
  result = proc (p: string): Reply {.gcsafe.} =
    {.cast(gcsafe).}: paths.add p
    if p.endsWith("/series"): (200, keys)
    elif "pcpu%09n1" in p: (200, "100 1.0\n110 2.0\n120 4.0\n")
    elif "pcpu%09n2" in p: (200, "130 0.5\n140 1.5\n")
    elif "pmem" in p: (200, "100 1000\n110 2000\n")
    elif "cmem%09n1%09app%09web-0%09app" in p: (200, "100 900\n110 620\n")
    elif "cmem%09n1%09app%09web-0%09side" in p: (200, "100 100\n110 90\n")
    elif "ccpu%09n1%09app%09web-0%09app" in p: (200, "100 10\n110 15\n120 2\n130 4\n")   # a restart at 120
    elif "ccpu%09n1%09app%09web-0%09side" in p: (200, "100 1\n110 2\n")
    else: (404, "no")

suite "ringstore source":
  test "parsing":
    check parseKeys(keys).len == 8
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

  test "containers of one pod are separate series":
    paths.setLen 0
    let src = newRingstoreSource(fake(), Usage())
    let q = HistoryQuery(metric: mMem, fromT: 0, toT: 200, step: 10, pods: @[
      PodRef(ns: "app", pod: "web-0", container: "app"), PodRef(ns: "app", pod: "web-0", container: "side"),
      PodRef(ns: "app", pod: "web-0")])
    let s = src.history(q)
    check s.len == 3
    check s[0].id.container == "app" and s[0].points == @[(t: 100'i64, v: 900.0), (t: 110'i64, v: 620.0)]
    check s[1].id.container == "side" and s[1].points[0].v == 100.0
    check s[2].id.container == "" and s[2].points[1].v == 2000.0       # the pod's own series, not a sum

  test "CPU rates are computed per container and skip a restart":
    paths.setLen 0
    let s = newRingstoreSource(fake(), Usage()).history(HistoryQuery(metric: mCpu, fromT: 0, toT: 200, step: 10,
      pods: @[PodRef(ns: "app", pod: "web-0", container: "app"), PodRef(ns: "app", pod: "web-0", container: "side")]))
    check s[0].points == @[(t: 110'i64, v: 0.5), (t: 130'i64, v: 0.2)]    # 120 is the reset: no point across it
    check s[1].points == @[(t: 110'i64, v: 0.1)]

  test "errors":
    let src = newRingstoreSource(proc (p: string): Reply {.gcsafe.} = (403, "Forbidden"), Usage())
    expect SourceError: discard src.history(HistoryQuery(metric: mCpu))
