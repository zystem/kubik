## The hints for the descheduler as text: a table, and the reasons of the selected one.
## Pure: no terminal and no network.

import std/strutils
import ./hints

proc pad(s: string, n: int): string =
  if s.len >= n: s[0 ..< n] else: s & " ".repeat(n - s.len)

proc mark(h: Hint): string = (if h.advice == haAdvised: "!" else: "~")

proc header*(cols: int): string =
  "  " & pad("", 2) & pad("POD", max(20, cols div 3)) & pad("FROM", 16) & pad("TO", 16) & "WHAT"

proc renderHints*(hs: seq[Hint], cols, first, count, selected: int, plain: bool): seq[string] =
  let w = max(20, cols div 3)
  result.add (if plain: header(cols) else: "\e[38;2;150;150;160m" & header(cols) & "\e[0m")
  for i in first ..< min(hs.len, first + count):
    let h = hs[i]
    var line = (if i == selected: "> " else: "  ") & pad(mark(h), 2) & pad(h.pod.ns & "/" & h.pod.pod, w) &
               pad(h.node, 16) & pad(h.target, 16) & h.resource & " " & $int(h.before * 100 + 0.5) & "% > " & $int(h.after * 100 + 0.5) & "%"
    let colour = if h.advice == haAdvised: "\e[38;2;245;120;120m" else: "\e[38;2;245;200;80m"
    if plain: result.add line
    elif i == selected: result.add "\e[7m" & line & "\e[0m"
    else: result.add colour & line & "\e[0m"

proc wrap(text: string, width, indent: int): seq[string] =
  var line = ""
  for word in text.splitWhitespace:
    if line.len > 0 and line.len + 1 + word.len > width:
      result.add line
      line = " ".repeat(indent) & word
    else:
      line.add (if line.len > 0: " " else: "") & word
  if line.len > 0: result.add line

proc hintDetail*(h: Hint, notChecked: seq[string], cols: int): seq[string] =
  result.add h.pod.ns & "/" & h.pod.pod & "  (" & h.owner & ")  " & h.node & " -> " & h.target &
             (if h.advice == haAdvised: "  advised" else: "  with caution")
  for w in h.why: result.add wrap("  " & w, cols, 4)
  for c in h.cautions: result.add wrap("  ! " & c, cols, 6)
  if notChecked.len > 0: result.add wrap("  not checked: " & notChecked.join(", "), cols, 4)
