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
import kubik/strips

var seed = 12345'u32
proc rnd(): float =
  seed = seed * 1664525'u32 + 1013904223'u32
  float((seed shr 8) and 0xffff) / 65536.0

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
  let width = cols - gutter              # cells of one line of a strip
  var data: seq[NodeData]
  for n in 0 ..< nodes:
    var used: array[2, float]
    var pods: array[2, seq[Pod]]
    for what in 0 .. 1:
      let share = 0.45 + rnd() * 0.45      # used share of the node
      pods[what] = fakePods(share)
      for p in pods[what]: used[what] += p.value
    data.add newNodeData("node-" & $(n + 1), used, pods, [1.0, 1.0], width, rows)
  proc render(blink: bool): seq[string] =
    for d in data: result.add renderNode(d, cols, width, rows, blink, plain)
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
