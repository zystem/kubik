## Target: the text answers of ringstore (the aggregated API
## `ringstore.zystem.io`): the list of series, a range of points, and the log of
## terminations (`events`). Invariants: the events come oldest first; the points
## have no NaN.
include ./harness
import std/[math]
import kubik/[ringstore, ringevents, usage]

fuzzTarget:
  discard parseKeys(input)
  let pts = parseRange(input)
  for p in pts: doAssert not p.v.isNaN, "parseRange gave a NaN"
  discard cpuRate(pts)
  let ev = parseEvents(input)
  for i in 1 ..< ev.items.len:
    doAssert (ev.items[i - 1].lastAt, ev.items[i - 1].uid) <= (ev.items[i].lastAt, ev.items[i].uid),
      "parseEvents: not oldest first"
