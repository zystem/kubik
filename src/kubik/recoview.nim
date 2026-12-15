## The recommendations as a table of text: one row for each container of a workload,
## `current > recommended` for the four numbers, and the reasons of the selected row
## below it. Pure: no terminal and no network. `plain` gives no colour and ASCII marks.

import std/[algorithm, strutils]
import ./[collect, recommend, floorstore]

type
  RecoRow* = object
    workload*: string                    ## "namespace/Kind/name"
    wref*: WorkloadRef
    floor*: int64                        ## the stored OOM floor of this container; 0: none
    container*: string
    replicas*: int
    sidecar*: bool
    rec*: Recommendation
    cur*: tuple[cpuReq, cpuLim, memReq, memLim: float]

proc mark*(v: Verdict): string =
  case v
  of vKeep: "="
  of vRaise: "^"
  of vLower: "v"
  of vSet: "+"
  of vUnset: "x"
  of vWithheld: "?"

proc rank(r: Recommendation): int =
  ## Rows to look at first: a raise (a risk), then a lowering (a saving), then the rest.
  var best = 9
  for a in [r.cpuReq, r.cpuLim, r.memReq, r.memLim]:
    best = min(best, case a.verdict
      of vRaise: 0
      of vLower, vUnset: 1
      of vSet: 2
      of vKeep: 3
      of vWithheld: 4)
  best

proc recoRows*(c: Collected, recs: seq[Recommendation]): seq[RecoRow] =
  ## `recs` come from `collect.recommendations(c)`: one for each item, in order.
  doAssert recs.len == c.items.len
  for i, it in c.items:
    result.add RecoRow(wref: it.workload, floor: it.input.floor, workload: it.workload.namespace & "/" & it.workload.kind & "/" & it.workload.name,
                       container: it.container, replicas: it.replicas, sidecar: it.sidecar, rec: recs[i],
                       cur: (it.input.cpuReq, it.input.cpuLim, float(it.input.memReq), float(it.input.memLim)))
  result.sort(proc (a, b: RecoRow): int = cmp((rank(a.rec), a.workload, a.container), (rank(b.rec), b.workload, b.container)))

proc cell(cur: float, a: Advice, isCpu: bool): string =
  let f = if isCpu: fmtCpu else: fmtMem
  case a.verdict
  of vKeep, vWithheld: f(cur) & " " & mark(a.verdict)
  of vUnset: f(cur) & ">none x"
  else: f(cur) & ">" & f(a.value) & " " & mark(a.verdict)

proc colour(v: Verdict): string =
  case v
  of vLower: "\e[38;2;120;220;120m"
  of vRaise: "\e[38;2;245;200;80m"
  of vSet: "\e[38;2;120;170;255m"
  of vUnset: "\e[38;2;120;220;220m"
  of vKeep: "\e[38;2;170;170;180m"
  of vWithheld: "\e[38;2;130;130;140m"

proc pad(s: string, n: int): string =
  if s.len >= n: s[0 ..< n] else: s & " ".repeat(n - s.len)

const
  cpuW = 15
  memW = 19

proc wide(cols: int): bool = cols >= 100

proc workloadWidth(rows: seq[RecoRow], cols: int): int =
  var longest = 0
  for r in rows: longest = max(longest, r.workload.len)
  let fixed = 12 + (if wide(cols): 2 * (cpuW + memW) else: cpuW + memW)
  clamp(longest, 12, max(12, cols - fixed - 2))

proc header*(rows: seq[RecoRow], cols: int): string =
  let w = workloadWidth(rows, cols)
  result = "  " & pad("WORKLOAD", w) & " " & pad("CONTAINER", 10)
  result.add pad("CPU REQ", cpuW) & pad("MEM REQ", memW)
  if wide(cols): result.add pad("CPU LIMIT", cpuW) & pad("MEM LIMIT", memW)

proc renderRows*(rows: seq[RecoRow], cols, first, count, selected: int, plain: bool): seq[string] =
  let w = workloadWidth(rows, cols)
  result.add (if plain: header(rows, cols) else: "\e[38;2;150;150;160m" & header(rows, cols) & "\e[0m")
  for i in first ..< min(rows.len, first + count):
    let r = rows[i]
    var line = (if i == selected: "> " else: "  ") & pad(r.workload, w) & " " & pad(r.container & (if r.replicas > 1: " x" & $r.replicas else: ""), 10)
    let cells = [(cell(r.cur.cpuReq, r.rec.cpuReq, true), r.rec.cpuReq.verdict, cpuW),
                 (cell(r.cur.memReq, r.rec.memReq, false), r.rec.memReq.verdict, memW),
                 (cell(r.cur.cpuLim, r.rec.cpuLim, true), r.rec.cpuLim.verdict, cpuW),
                 (cell(r.cur.memLim, r.rec.memLim, false), r.rec.memLim.verdict, memW)]
    for k in 0 ..< (if wide(cols): 4 else: 2):
      let (text, v, width) = cells[k]
      line.add (if plain: pad(text, width) else: colour(v) & pad(text, width) & "\e[0m")
    result.add (if plain or i != selected: line else: "\e[7m" & line & "\e[0m")

proc wrap(text: string, width, indent: int): seq[string] =
  var line = ""
  for word in text.splitWhitespace:
    if line.len > 0 and line.len + 1 + word.len > width:
      result.add line
      line = " ".repeat(indent) & word
    else:
      line.add (if line.len > 0: " " else: "") & word
  if line.len > 0: result.add line

proc advice(name: string, cur: float, a: Advice, isCpu: bool, cols: int): seq[string] =
  let head = pad(name, 15) & pad(cell(cur, a, isCpu), 20)
  let words = case a.verdict
    of vKeep: "keep"
    of vRaise: "raise"
    of vLower: "lower"
    of vSet: "set"
    of vUnset: "remove"
    of vWithheld: "no number"
  wrap(head & words & ": " & a.why.join("; "), cols, 15 + 20)

proc detailLines*(r: RecoRow, cols: int): seq[string] =
  ## The reasons of one row, in words.
  result.add r.workload & " / " & r.container & (if r.replicas > 1: "  (" & $r.replicas & " replicas)" else: "") &
             (if r.sidecar: "  (a sidecar)" else: "")
  result.add advice("CPU request", r.cur.cpuReq, r.rec.cpuReq, true, cols)
  result.add advice("CPU limit", r.cur.cpuLim, r.rec.cpuLim, true, cols)
  result.add advice("memory request", r.cur.memReq, r.rec.memReq, false, cols)
  result.add advice("memory limit", r.cur.memLim, r.rec.memLim, false, cols)
  for w in r.rec.warnings: result.add wrap("! " & w, cols, 2)
