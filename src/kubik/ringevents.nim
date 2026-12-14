## The log of terminations from ringstore, read through the Kubernetes API server
## as the `events` resource of the group `ringstore.zystem.io/v1alpha1` (ringstore
## 0.2.0 and later, started with `--events`). The body is text: one record for
## each line, 17 fields by tab, `-` for none, oldest `lastAt` first:
##   1 kind (terminated|evicted)  2 reason  3 namespace  4 pod  5 container
##   6 exit code  7 firstAt  8 lastAt  9 count  10 missed  11 restartCount
##   12 workingSet  13 memLimit  14 memRequest  15 qos  16 node  17 uid
##
## An empty answer cannot tell "no records" from "events are off": ringstore does
## not say. The caller words it as "no records (are the events on?)".

import std/[algorithm, strutils, uri]
import ./[usage, terminations, ringstore]

const Fields = 17

type
  EventsQuery* = object
    fromT*, toT*: int64                 ## unix seconds; 0 = no bound
    kind*: string                       ## "", "terminated" or "evicted"
    reason*, namespace*: string         ## "" = any
  EventsResult* = object
    items*: seq[Termination]            ## oldest `lastAt` first
    skipped*: int                       ## lines that could not be read (the caller reports them)

proc none(s: string): bool = s.len == 0 or s == "-"

proc numberOr(s: string, v: var int64, required: bool): bool =
  ## "-" is 0 unless the field is required; a word that is not a number is a failure.
  if none(s): v = 0; return not required
  try:
    v = parseBiggestInt(s).int64
    true
  except ValueError:
    false

proc parseLine(line: string, t: var Termination): bool =
  let f = line.split('\t')
  if f.len < Fields: return false           # a later ringstore may add fields at the end
  if f[0] != "terminated" and f[0] != "evicted": return false
  if f[3].len == 0: return false
  var code, first, last, count, missed, restarts, ws, limit, request: int64
  if not (numberOr(f[5], code, true) and numberOr(f[6], first, false) and numberOr(f[7], last, true) and
          numberOr(f[8], count, false) and numberOr(f[9], missed, false) and
          numberOr(f[10], restarts, false) and numberOr(f[11], ws, false) and
          numberOr(f[12], limit, false) and numberOr(f[13], request, false)):
    return false
  if last <= 0: return false
  t = Termination(ns: (if none(f[2]): "" else: f[2]), pod: f[3],
                  container: (if none(f[4]): "" else: f[4]),
                  reason: (if none(f[1]): "" else: f[1]),
                  uid: f[16], qos: (if none(f[14]): "" else: f[14]),
                  node: (if none(f[15]): "" else: f[15]),
                  exitCode: int(code), firstAt: first, lastAt: last, count: int(count),
                  missed: int(missed), restartCount: int(restarts),
                  workingSet: ws, memLimit: limit, memRequest: request,
                  evicted: f[0] == "evicted")
  true

proc parseEvents*(body: string): EventsResult =
  for line in body.splitLines:
    if line.strip.len == 0: continue
    var t: Termination
    if parseLine(line, t): result.items.add t else: inc result.skipped
  result.items.sort(proc (a, b: Termination): int = cmp((a.lastAt, a.uid), (b.lastAt, b.uid)))

proc eventsPath*(q: EventsQuery): string =
  var params: seq[string]
  if q.fromT > 0: params.add "from=" & $q.fromT
  if q.toT > 0: params.add "to=" & $q.toT
  if q.kind.len > 0: params.add "kind=" & q.kind
  if q.reason.len > 0: params.add "reason=" & encodeUrl(q.reason, usePlus = false)
  if q.namespace.len > 0: params.add "namespace=" & encodeUrl(q.namespace, usePlus = false)
  Group & "/events" & (if params.len > 0: "?" & params.join("&") else: "")

proc readEvents*(fetch: Fetch, q: EventsQuery = EventsQuery()): EventsResult =
  ## Raises `SourceError` when the server refuses or cannot be reached. Lines that cannot
  ## be read are counted in `skipped`, never turned into a record.
  if q.kind.len > 0 and q.kind notin ["terminated", "evicted"]:
    raise newException(SourceError, "kind is terminated or evicted")
  let path = eventsPath(q)
  var r: Reply
  try: r = fetch(path)
  except CatchableError as e: raise newException(SourceError, "ringstore events: " & e.msg)
  case r.code
  of 200: discard
  of 404:
    raise newException(SourceError,
      "ringstore events: not served (ringstore is older than 0.2.0, or the read group is off)")
  of 401, 403:
    raise newException(SourceError, "ringstore events: no right to list 'events' (RBAC): " &
                       r.body[0 ..< min(r.body.len, 200)])
  else:
    raise newException(SourceError, "ringstore events: HTTP " & $r.code & ": " &
                       r.body[0 ..< min(r.body.len, 200)])
  parseEvents(r.body)
