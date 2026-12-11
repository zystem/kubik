## Prototype: every pod is a strip of cells, one cell high; its length (in
## cells) is proportional to its CPU or memory. A strip runs along the line and
## goes on at the start of the next one, like text. The pod name is written
## into the cells of the strip, also across the line break. Fake data; no
## cluster needed. Any terminal with 24-bit colour will do.
##
##   proto            full screen, Enter to leave
##   proto --plain    names only, no colour, no screen switching (for tests)
##   proto --rows=N   lines of one strip (default: what fits)

import std/[exitprocs, math, os, posix, strutils, terminal]

type
  Rgb = array[3, uint8]
  Pod = object
    name: string
    value: float          ## CPU in cores or memory in GiB
    fill: float           ## use / request, 0..1
    evict: bool           ## the descheduler would evict it: blinks

var seed = 12345'u32
proc rnd(): float =
  seed = seed * 1664525'u32 + 1013904223'u32
  float((seed shr 8) and 0xffff) / 65536.0

proc heat(f: float): Rgb =
  ## green (low) -> yellow -> red (high)
  let t = clamp(f, 0.0, 1.0)
  let r = if t < 0.5: t * 2 else: 1.0
  let g = if t < 0.5: 1.0 else: (1.0 - t) * 2
  [uint8(40 + 190 * r), uint8(40 + 170 * g), uint8(60)]

const veil = "\e[48;2;46;46;52m"   ## free capacity: one grey everywhere, lighter than the black background

proc fakePods(total: float): seq[Pod] =
  const names = ["coredns", "cilium", "ceph-osd", "grafana", "loki", "nginx", "api",
                 "worker", "redis", "harbor-core", "vm-agent", "ringstore", "cert-mgr",
                 "ingress", "postgres", "kube-proxy", "etcd", "kubik"]
  let n = 12 + int(rnd() * 16)
  var sum = 0.0
  for i in 0 ..< n:
    let v = 0.02 + rnd() * rnd()
    result.add Pod(name: names[i mod names.len] & "-" & $(i + 1), value: v, fill: rnd(), evict: i mod 7 == 3)
    sum += v
  for p in result.mitems: p.value = p.value / sum * total     # fill `total` of the node
  for i in 0 ..< result.len:                                  # biggest first
    for j in i + 1 ..< result.len:
      if result[j].value > result[i].value: swap(result[i], result[j])

type Cell = object
  pod: int                ## index of the pod, -1 = free capacity
  ch: char

proc strip(pods: seq[Pod], capacity: float, cells, width: int): seq[Cell] =
  ## `cells` cells stand for `capacity`, `width` cells make one line; a pod gets
  ## at least one cell. The name of a pod is written on one line only: on the
  ## first part of the strip that is long enough for it, else on the longest
  ## part, cut short.
  result = newSeq[Cell](cells)
  for c in result.mitems: c = Cell(pod: -1, ch: ' ')
  var pos = 0
  var carry = 0.0            ## rounding error, so the sum of strips stays honest
  for i, p in pods:
    let exact = p.value / capacity * float(cells) + carry
    var n = max(1, int(exact + 0.5))
    carry = exact - float(n)
    if pos + n > cells: n = cells - pos
    if n <= 0: return
    for k in 0 ..< n: result[pos + k] = Cell(pod: i, ch: ' ')
    # parts of the strip on one line: (first cell, length); one cell is left blank in front
    var best = (-1, 0)
    var at = pos
    while at < pos + n:
      let len = min(pos + n, (at div width + 1) * width) - at
      let room = len - 1
      if room >= p.name.len:
        best = (at, room)
        break
      if room > best[1]: best = (at, room)
      at += len
    if best[0] >= 0 and best[1] >= 3:
      for k in 0 ..< min(best[1], p.name.len): result[best[0] + 1 + k].ch = p.name[k]
    pos += n

proc hsv(h, sat, v: float): Rgb =
  let c = v * sat
  let hh = h / 60.0
  let x = c * (1.0 - abs(hh - 2.0 * float(int(hh / 2.0)) - 1.0))
  let (r, g, b) = case int(hh) mod 6
    of 0: (c, x, 0.0)
    of 1: (x, c, 0.0)
    of 2: (0.0, c, x)
    of 3: (0.0, x, c)
    of 4: (x, 0.0, c)
    else: (c, 0.0, x)
  let m = v - c
  [uint8((r + m) * 255), uint8((g + m) * 255), uint8((b + m) * 255)]

proc palette(): seq[Rgb] =
  ## Bright enough for dark text; hues far apart, two strengths of each.
  for k in 0 ..< 18:
    result.add hsv(float(k) * 20.0, (if k mod 2 == 0: 0.75 else: 0.5), (if k mod 3 == 0: 0.98 else: 0.82))

proc dist(a, b: Rgb): float =
  ## "redmean" distance: close to what the eye sees as different.
  let rm = (float(a[0]) + float(b[0])) / 2.0
  let dr = float(a[0]) - float(b[0])
  let dg = float(a[1]) - float(b[1])
  let db = float(a[2]) - float(b[2])
  sqrt((2.0 + rm / 256.0) * dr * dr + 4.0 * dg * dg + (2.0 + (255.0 - rm) / 256.0) * db * db)

proc colorsFor(cs: seq[Cell], npods, width: int, prev: seq[Cell], prevCols: seq[Rgb],
               rows: int): seq[Rgb] =
  ## A colour for every pod of a strip, so that the neighbours (left, above, and
  ## the last line of the strip above) look as different as the palette allows.
  let pal = palette()
  result = newSeq[Rgb](npods)
  var done = newSeq[bool](npods)
  var first = newSeq[int](npods)
  for i in 0 ..< npods: first[i] = -1
  for c in 0 ..< cs.len:
    if cs[c].pod >= 0 and first[cs[c].pod] < 0: first[cs[c].pod] = c
  for i in 0 ..< npods:
    if first[i] < 0: continue
    var near: seq[Rgb]
    for c in first[i] ..< cs.len:
      if cs[c].pod != i: break
      if c mod width > 0 and cs[c - 1].pod >= 0 and cs[c - 1].pod != i and done[cs[c - 1].pod]:
        near.add result[cs[c - 1].pod]
      if c >= width:
        let a = cs[c - width].pod
        if a >= 0 and a != i and done[a]: near.add result[a]
      elif prev.len > 0:
        let a = prev[(rows - 1) * width + c].pod
        if a >= 0: near.add prevCols[a]
    var bestScore = -1.0
    for col in pal:
      var worst = 1e9
      for q in near: worst = min(worst, dist(col, q))
      if worst > bestScore: bestScore = worst; result[i] = col
    done[i] = true

const restoreTerminal = "\e[0m\e[?25h\e[?1049l"   ## colours, cursor, main screen

proc restoreAndQuit(sig: cint) {.noconv.} =
  ## Only calls that are safe in a signal handler: one write, then _exit.
  discard posix.write(1, restoreTerminal.cstring, restoreTerminal.len)
  posix.exitnow(128 + sig)

proc main() =
  var plain = false
  var rows = 0
  for a in commandLineParams():
    if a == "--plain": plain = true
    elif a.startsWith("--rows="): rows = parseInt(a[7 .. ^1])
  let cols = if plain: 100 else: terminalWidth()
  let termRows = if plain: 40 else: terminalHeight()
  let nodes = 3
  # per node: a title line, a CPU strip, a memory strip, an empty line
  if rows == 0: rows = max(1, (termRows - 2 - nodes * 2) div (nodes * 2))
  const gutter = 4                       # "CPU " / "RAM " on the left
  let width = cols - gutter              # cells of one line of a strip
  let cells = width * rows
  const nameWidth = 12                   # "node-1" and a gap; the gauges start here
  const alarm: Rgb = [215'u8, 35'u8, 35'u8]   # the colour a blinking strip swaps to
  proc gauge(label: string, frac: float, width: int, plain: bool): string =
    ## A bar of `width` cells, filled to `frac`, with "CPU 67%" written into it.
    let text = label & " " & $int(frac * 100 + 0.5) & "%"
    let filled = int(frac * float(width) + 0.5)
    let col = heat(frac)
    for x in 0 ..< width:
      let ch = if x >= 1 and x - 1 < text.len: text[x - 1] else: ' '
      if plain:
        result.add (if x < filled: (if ch == ' ': '#' else: ch) else: (if ch == ' ': '.' else: ch))
      elif x < filled:
        result.add "\e[48;2;" & $col[0] & ";" & $col[1] & ";" & $col[2] & ";38;2;20;20;20m" & $ch
      else:
        result.add veil & "\e[38;2;210;210;210m" & $ch
    if not plain: result.add "\e[0m"
  # the data and the colours are made once; only the blinking changes between frames
  type NodeData = object
    name: string
    used: array[2, float]
    pods: array[2, seq[Pod]]
    cs: array[2, seq[Cell]]
    colors: array[2, seq[Rgb]]
  var data: seq[NodeData]
  for n in 0 ..< nodes:
    var d = NodeData(name: "node-" & $(n + 1))
    for what in 0 .. 1:
      let share = 0.45 + rnd() * 0.45      # used share of the node
      d.pods[what] = fakePods(share)
      for p in d.pods[what]: d.used[what] += p.value
    for what in 0 .. 1:
      d.cs[what] = strip(d.pods[what], 1.0, cells, width)
      d.colors[what] = colorsFor(d.cs[what], d.pods[what].len, width,
                                 (if what == 1: d.cs[0] else: @[]), (if what == 1: d.colors[0] else: @[]), rows)
    data.add d
  proc render(blink: bool): seq[string] =
    for d in data:
      let barsWidth = cols - nameWidth
      let cpuW = (barsWidth - 1) div 2        # half and half, one cell between
      let ramW = barsWidth - 1 - cpuW
      result.add (if plain: d.name else: "\e[38;2;230;230;230m" & d.name & "\e[0m") &
                 " ".repeat(nameWidth - d.name.len) & gauge("CPU", d.used[0], cpuW, plain) &
                 " " & gauge("RAM", d.used[1], ramW, plain)
      for what in 0 .. 1:
        let cs = d.cs[what]
        let tag = if what == 0: "CPU " else: "RAM "
        for r in 0 ..< rows:
          var line = ""
          let left = if r == 0: tag else: "    "
          line.add (if plain: left else: "\e[38;2;150;150;160m" & left & "\e[0m")
          for x in 0 ..< width:
            let c = cs[r * width + x]
            if plain:
              line.add (if c.pod < 0: '.' else: (if c.ch == ' ': '_' else: c.ch))
            elif c.pod < 0:
              line.add veil & " "
            else:
              let alarmNow = blink and d.pods[what][c.pod].evict
              let col = if alarmNow: alarm else: d.colors[what][c.pod]
              let fg = if alarmNow: "255;255;255" else: "20;20;20"
              line.add "\e[48;2;" & $col[0] & ";" & $col[1] & ";" & $col[2] & ";38;2;" & fg & "m" & $c.ch
          result.add (if plain: line else: line & "\e[0m")
      result.add ""
  if plain:
    echo render(false).join("\n")
    return
  for sig in [SIGINT, SIGTERM, SIGHUP]: signal(sig, restoreAndQuit)
  addExitProc(proc () {.noconv.} = stdout.write restoreTerminal; stdout.flushFile())
  stdout.write "\e[?1049h\e[2J\e[?25l"
  var phase = false
  while true:
    # one write for the whole frame, from the top, without clearing: no flicker
    stdout.write "\e[H", render(phase).join("\r\n"),
                 "\e[", termRows, ";1H\e[38;2;200;200;200m", cols, "x", termRows,
                 ", strips of ", rows, " lines. Blinking: the descheduler would evict. Enter to leave.\e[0m"
    stdout.flushFile()
    var fds = TPollfd(fd: 0, events: POLLIN)
    if poll(addr fds, 1, 500) > 0: break     # a key or end of input
    phase = not phase
  discard stdin.readLine()

main()
