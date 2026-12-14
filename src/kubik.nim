## kubik: the nodes of a cluster as rows; every pod is a strip, one cell high, whose
## length is proportional to its CPU or memory. Real data: the nodes and pods from
## the Kubernetes API, the use of the pods from metrics.k8s.io (metrics-server, or
## ringstore which answers it too).
##
##   kubik                              the API through `kubectl proxy` (http://127.0.0.1:8001)
##   kubik --api=URL [--token-file=F] [--ca-file=F]
##   kubik --in-cluster                 the ServiceAccount of the Pod
##   kubik --plain                      one frame as text, no colour, no screen switching, then exit
##   kubik --rows=N --refresh=SECONDS   lines of one strip; seconds between reads (default 15)
##
## Keys: n or the right arrow: next page; p or the left arrow: previous; r: read now;
## q or Enter: leave. A pod with no number of use is not drawn, and the status line
## says how many there are: no number is never a zero.

import std/[exitprocs, os, posix, strutils, termios, terminal, times]
import kubeclient/config
import kubik/[usage, fetch, metricsk8s, topology, view, strips]

const
  restoreTerminal = "\e[0m\e[?25h\e[?1049l"   ## colours, cursor, main screen
  Version = "0.0.1"

var
  origTermios: Termios
  haveTermios = false

proc restoreAndQuit(sig: cint) {.noconv.} =
  ## Only calls that are safe in a signal handler.
  if haveTermios: discard tcSetAttr(0, TCSANOW, addr origTermios)
  discard posix.write(1, restoreTerminal.cstring, restoreTerminal.len)
  posix.exitnow(128 + sig)

type
  Options = object
    api, tokenFile, caFile: string
    inCluster, plain: bool
    rows: int
    refresh: int
  Snapshot = object
    views: seq[NodeView]
    notes: seq[string]
    pods: int
    at: DateTime

proc usageText(): string =
  "usage: kubik [--api=URL] [--token-file=F] [--ca-file=F] [--in-cluster] [--plain] [--rows=N] [--refresh=SECONDS]"

proc parseArgs(args: seq[string]): Options =
  result = Options(api: "http://127.0.0.1:8001", refresh: 15)
  for a in args:
    if a == "--plain": result.plain = true
    elif a == "--in-cluster": result.inCluster = true
    elif a == "--help" or a == "-h": quit usageText(), 0
    elif a == "--version": quit "kubik " & Version, 0
    elif a.startsWith("--api="): result.api = a[6 .. ^1]
    elif a.startsWith("--token-file="): result.tokenFile = a[13 .. ^1]
    elif a.startsWith("--ca-file="): result.caFile = a[10 .. ^1]
    elif a.startsWith("--rows="):
      try: result.rows = parseInt(a[7 .. ^1])
      except ValueError: quit "kubik: --rows must be a number\n" & usageText(), 2
      if result.rows < 0: quit "kubik: --rows must not be negative", 2
    elif a.startsWith("--refresh="):
      try: result.refresh = parseInt(a[10 .. ^1])
      except ValueError: quit "kubik: --refresh must be a number\n" & usageText(), 2
      if result.refresh < 2: quit "kubik: --refresh must be at least 2 seconds", 2
    else: quit "kubik: unknown option '" & a & "'\n" & usageText(), 2

proc makeFetch(o: Options): Fetch =
  var cfg =
    try: (if o.inCluster: inClusterConfig() else: devConfig(o.api, o.tokenFile))
    except CatchableError as e: quit "kubik: " & e.msg, 1
  if o.caFile.len > 0: cfg.caFile = o.caFile
  viaKubeApi(cfg)

proc load(fetch: Fetch): Snapshot =
  let topo = readTopology(fetch)
  let now = newMetricsApiSource(fetch).now()
  result.views = nodeViews(topo, now)
  result.notes = topo.notes
  result.pods = topo.pods.len
  result.at = now()

proc layout(termRows, nNodes, wantRows: int): tuple[rows, perPage: int] =
  ## Lines of one strip, and how many nodes fit on a page. A node takes a title, the two
  ## strips and an empty line; one line is left for the status.
  let avail = max(1, termRows - 1)
  var rows = wantRows
  if rows == 0:
    let n = max(1, min(nNodes, 6))           # plan for six nodes on a page
    rows = max(1, (avail - n * 2) div (n * 2))
  result = (rows, max(1, avail div (2 + 2 * rows)))

proc nameColumn(s: Snapshot, cols: int): int =
  ## The width of the column of node names: the longest name and a gap, not more than a quarter of the line.
  var longest = 0
  for v in s.views: longest = max(longest, v.name.len)
  clamp(longest + 1, nameWidth, max(nameWidth, cols div 4))

proc frame(s: Snapshot, cols, rows: int, first, count: int, blink, plain: bool): seq[string] =
  let width = cols - gutter
  let nameW = nameColumn(s, cols)
  for i in first ..< min(s.views.len, first + count):
    let v = s.views[i]
    let d = newNodeData(v.name, v.used, v.pods, v.capacity, width, rows)
    result.add renderNode(d, cols, width, rows, blink, plain, nameW)

proc statusText(s: Snapshot, o: Options, page, pages: int, error: string): string =
  let nd = s.views.noData
  result = "kubik " & s.at.format("HH:mm:ss") & "  " & $s.views.len & " nodes, " & $s.pods & " pods"
  if nd.cpu > 0 or nd.mem > 0:
    result.add "  no number: " & $nd.cpu & " CPU, " & $nd.mem & " RAM"
  if s.notes.len > 0: result.add "  notes: " & $s.notes.len
  if pages > 1: result.add "  page " & $(page + 1) & "/" & $pages & " (n, p)"
  result.add "  q to leave"

proc runPlain(o: Options) =
  let s = try: load(makeFetch(o))
          except CatchableError as e: quit "kubik: " & e.msg, 1
  let cols = 100
  let rows = if o.rows > 0: o.rows else: 2
  echo frame(s, cols, rows, 0, s.views.len, false, true).join("\n")
  echo statusText(s, o, 0, 1, "")
  for n in s.notes: echo "note: ", n

proc readKey(): string =
  var buf: array[16, char]
  let n = posix.read(0, addr buf, buf.len)
  for i in 0 ..< max(0, n): result.add buf[i]

proc runScreen(o: Options) =
  let fetch = makeFetch(o)
  var snap = try: load(fetch)
             except CatchableError as e: quit "kubik: " & e.msg, 1
  var error = ""
  if tcGetAttr(0, addr origTermios) == 0:
    haveTermios = true
    var raw = origTermios
    raw.c_lflag = raw.c_lflag and not Cflag(ICANON or ECHO)
    discard tcSetAttr(0, TCSANOW, addr raw)
  for sig in [SIGINT, SIGTERM, SIGHUP]: signal(sig, restoreAndQuit)
  addExitProc(proc () {.noconv.} =
    if haveTermios: discard tcSetAttr(0, TCSANOW, addr origTermios)
    stdout.write restoreTerminal
    stdout.flushFile())
  stdout.write "\e[?1049h\e[2J\e[?25l"
  var page = 0
  var lastLoad = epochTime()
  var dirty = true
  var lastSize = (0, 0)
  while true:
    let cols = terminalWidth()
    let termRows = terminalHeight()
    if (cols, termRows) != lastSize:
      lastSize = (cols, termRows)
      dirty = true
    if dirty:
      let (rows, perPage) = layout(termRows, snap.views.len, o.rows)
      let pages = max(1, (snap.views.len + perPage - 1) div perPage)
      page = clamp(page, 0, pages - 1)
      let lines = frame(snap, cols, rows, page * perPage, perPage, false, false)
      var status = statusText(snap, o, page, pages, error)
      if error.len > 0: status = "read failed: " & error & "  " & status
      if status.len > cols: status = status[0 ..< cols]
      var text = "\e[H"
      for l in lines: text.add l & "\e[K\r\n"
      text.add "\e[J\e[" & $termRows & ";1H" & (if error.len > 0: "\e[38;2;255;110;110m" else: "\e[38;2;200;200;200m") &
               status & "\e[0m\e[K"
      stdout.write text
      stdout.flushFile()
      dirty = false
    var fds = TPollfd(fd: 0, events: POLLIN)
    if poll(addr fds, 1, 500) > 0:
      let keys = readKey()
      if keys.len == 0: break                    # end of input
      var i = 0
      var leave = false
      while i < keys.len:                        # several keys may arrive in one read
        var k = $keys[i]
        if keys[i] == '\e' and i + 2 < keys.len and keys[i + 1] == '[':
          k = keys[i .. i + 2]
          i += 2
        inc i
        case k
        of "q", "Q", "\n", "\r": leave = true
        of "n", "N", " ", "\e[C", "\e[B": inc page
        of "p", "P", "\e[D", "\e[A": dec page
        of "r": lastLoad = 0
        else: discard
      if leave: break
      dirty = true
    if epochTime() - lastLoad >= float(o.refresh):
      lastLoad = epochTime()
      try:
        snap = load(fetch)
        error = ""
      except CatchableError as e:
        error = e.msg[0 ..< min(e.msg.len, 80)]    # the old numbers stay on the screen, with the error
      dirty = true

proc main() =
  let o = parseArgs(commandLineParams())
  if o.plain or not isatty(stdout) or not isatty(stdin): runPlain(o) else: runScreen(o)

main()
