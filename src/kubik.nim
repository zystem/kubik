## kubik: the nodes of a cluster as rows; every pod is a strip, one cell high, whose
## length is proportional to its CPU or memory. Real data: the nodes and pods from
## the Kubernetes API, the use of the pods from metrics.k8s.io (metrics-server, or
## ringstore which answers it too).
##
##   kubik                              the API through `kubectl proxy` (http://127.0.0.1:8001)
##   kubik --api=URL [--token-file=F] [--ca-file=F]
##   kubik --in-cluster                 the ServiceAccount of the Pod
##   kubik --kubeconfig[=FILE] [--context=NAME]   a kubeconfig (token or client certificate)
##   kubik --plain                      one frame as text, no colour, no screen switching, then exit
##   kubik --rows=N --refresh=SECONDS   lines of one strip; seconds between reads (default 15)
##
## Recommendations of requests and limits (read only; nothing is written to the cluster):
##   kubik --prom=NAMESPACE/SERVICE:PORT[/PATH]    a Prometheus or VictoriaMetrics that scrapes the
##                                                 ringstore agent; reached through the API server
##   kubik --prom=... --plain --recommend          the table and the reasons as text
##   --window=DAYS (14)  --scrape=SECONDS (30)  --state-namespace=NAME (kubik-system)
##
## Hints for the descheduler (nothing is evicted): the strips of the pods that could be moved off a
## busy node blink; `h` lists them with the reasons and what was not checked; `--plain --hints` prints them.
##
## Keys: n or the right arrow: next page; p or the left arrow: previous; v: nodes or
## recommendations; h: the hints; j/k or the down/up arrows move in the recommendations; r: read now;
## q or Enter: leave. A pod with no number of use is not drawn, and the status line
## says how many there are: no number is never a zero.

import std/[exitprocs, os, posix, strutils, termios, terminal, times]
import kubeclient/[config, kubeconfig]
import kubik/[usage, fetch, evict, floorlower, floorclient, floorstore, recommend, metricsk8s, topology, view, strips, ringprom, recoview, recoload, hints, hintview]

const
  restoreTerminal = "\e[0m\e[?25h\e[?1049l"   ## colours, cursor, main screen
  Version = "0.1.0"
  Commit {.strdefine.} = "unknown"   ## the commit of a release build: -d:Commit=<sha>; "unknown" for any other build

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
    kubeconfig, context: string
    useKubeconfig: bool
    inCluster, plain, recommend, hints, evict, saveFloors: bool
    rows: int
    refresh: int
    prom: string                         ## "NAMESPACE/SERVICE:PORT[/PATH]"
    windowDays, scrapeSeconds: int
    stateNamespace: string
  Snapshot = object
    topo: Topology
    views: seq[NodeView]
    hints: HintResult
    notes: seq[string]
    pods: int
    at: DateTime

proc usageText(): string =
  "usage: kubik [--api=URL] [--token-file=F] [--ca-file=F] [--in-cluster] [--kubeconfig[=FILE]] [--context=NAME] [--evict] [--save-floors] [--plain] [--rows=N] [--refresh=SECONDS]\n" &
  "             [--prom=NAMESPACE/SERVICE:PORT[/PATH]] [--recommend] [--window=DAYS] [--scrape=SECONDS] [--state-namespace=NAME]"

proc parseArgs(args: seq[string]): Options =
  result = Options(api: "http://127.0.0.1:8001", refresh: 15, windowDays: 14, scrapeSeconds: 30,
                   stateNamespace: "kubik-system")
  for a in args:
    if a == "--plain": result.plain = true
    elif a == "--in-cluster": result.inCluster = true
    elif a == "--kubeconfig": result.useKubeconfig = true
    elif a.startsWith("--kubeconfig="):
      result.useKubeconfig = true
      result.kubeconfig = a[13 .. ^1]
    elif a.startsWith("--context="):
      result.useKubeconfig = true
      result.context = a[10 .. ^1]
    elif a == "--recommend": result.recommend = true
    elif a == "--hints": result.hints = true
    elif a == "--evict": result.evict = true
    elif a == "--save-floors": result.saveFloors = true
    elif a.startsWith("--prom="): result.prom = a[7 .. ^1]
    elif a.startsWith("--state-namespace="): result.stateNamespace = a[18 .. ^1]
    elif a.startsWith("--window=") or a.startsWith("--scrape="):
      let (name, v) = (a.split('=')[0], a.split('=')[1])
      var n = 0
      try: n = parseInt(v)
      except ValueError: quit "kubik: " & name & " must be a number", 2
      if n < 1: quit "kubik: " & name & " must be at least 1", 2
      if name == "--window": result.windowDays = n else: result.scrapeSeconds = n
    elif a == "--help" or a == "-h": quit usageText(), 0
    elif a == "--version": quit "kubik " & Version & " (commit " & Commit & ")", 0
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

proc makeConfig(o: Options): ClusterConfig =
  if o.inCluster and o.useKubeconfig:
    quit "kubik: --in-cluster and --kubeconfig/--context do not go together", 2
  var cfg =
    try:
      if o.inCluster: inClusterConfig()
      elif o.useKubeconfig: kubeconfigConfig(o.kubeconfig, o.context)
      else: devConfig(o.api, o.tokenFile)
    except CatchableError as e: quit "kubik: " & e.msg, 1
  if o.caFile.len > 0: cfg.caFile = o.caFile
  cfg

proc makeFetch(o: Options): Fetch = viaKubeApi(makeConfig(o))

proc load(fetch: Fetch): Snapshot =
  let topo = readTopology(fetch)
  let usageNow = newMetricsApiSource(fetch).now()
  result.topo = topo
  result.hints = findHints(topo, usageNow)
  var advised: seq[PodRef]
  for h in result.hints.hints:
    if h.advice == haAdvised: advised.add h.pod
  result.views = nodeViews(topo, usageNow, advised)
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
  if s.hints.hints.len > 0: result.add "  hints: " & $s.hints.hints.len & " (h)"
  if s.notes.len > 0: result.add "  notes: " & $s.notes.len
  if pages > 1: result.add "  page " & $(page + 1) & "/" & $pages & " (n, p)"
  result.add "  q to leave"

proc promConfig(spec: string): PromConfig =
  ## "NAMESPACE/SERVICE:PORT[/PATH]" -> the path of the service through the API server's proxy.
  let slash = spec.find('/')
  if slash <= 0 or slash == spec.high: quit "kubik: --prom must be NAMESPACE/SERVICE:PORT[/PATH]", 2
  let ns = spec[0 ..< slash]
  var rest = spec[slash + 1 .. ^1]
  var path = ""
  let more = rest.find('/')
  if more >= 0:
    path = rest[more .. ^1].strip(leading = false, chars = {'/'})
    rest = rest[0 ..< more]
  if not ns.allCharsInSet({'a'..'z', '0'..'9', '-'}) or
     not rest.allCharsInSet({'a'..'z', 'A'..'Z', '0'..'9', '-', ':', '.'}):
    quit "kubik: --prom has a character that is not allowed in a name", 2
  ringprom.defaultConfig(fPrometheus, "/api/v1/namespaces/" & ns & "/services/" & rest & "/proxy" & path)

type RecoState = object
  loaded: bool
  res: RecoResult
  rows: seq[RecoRow]

proc loadReco(fetch: Fetch, snap: Snapshot, o: Options): RecoState =
  result.loaded = true
  if o.prom.len == 0:
    result.res.error = "No Prometheus or VictoriaMetrics was given. Start kubik with --prom=NAMESPACE/SERVICE:PORT: " &
                       "a server that scrapes the ringstore agent (the recommendations need its metrics)."
    return
  var opts = defaultOptions(promConfig(o.prom), o.windowDays * 86400, o.scrapeSeconds, o.stateNamespace)
  if o.saveFloors: opts.send = viaKubeApiSend(makeConfig(o))
  result.res = loadRecommendations(fetch, snap.topo, opts, int64(epochTime()))
  if result.res.error.len == 0: result.rows = recoRows(result.res.collected, result.res.recs)

proc runPlain(o: Options) =
  if o.evict: quit "kubik: --evict works on the screen only: an eviction needs a question and an answer", 2
  let s = try: load(makeFetch(o))
          except CatchableError as e: quit "kubik: " & e.msg, 1
  let cols = 100
  let rows = if o.rows > 0: o.rows else: 2
  if o.hints:
    echo renderHints(s.hints.hints, 130, 0, s.hints.hints.len, -1, true).join("\n")
    for h in s.hints.hints:
      echo ""
      echo hintDetail(h, s.hints.notChecked, 120).join("\n")
    for n in s.hints.notes: echo "note: ", n
    return
  if o.recommend:
    let st = loadReco(makeFetch(o), s, o)
    if st.res.error.len > 0: quit "kubik: " & st.res.error, 1
    echo renderRows(st.rows, 130, 0, st.rows.len, -1, true).join("\n")
    for r in st.rows:
      echo ""
      echo detailLines(r, 120).join("\n")
    for n in st.res.notes: echo "note: ", n
    return
  echo frame(s, cols, rows, 0, s.views.len, false, true).join("\n")
  echo statusText(s, o, 0, 1, "")
  for n in s.notes: echo "note: ", n

proc readKey(): string =
  var buf: array[16, char]
  let n = posix.read(0, addr buf, buf.len)
  for i in 0 ..< max(0, n): result.add buf[i]

proc fitQuestion(head, tail: string, cols: int): string =
  ## A question for the status line: the head is cut when it is too long, the answer keys at the end never are.
  if head.len + tail.len <= cols: return head & tail
  let keep = max(0, cols - tail.len - 3)
  head[0 ..< min(head.len, keep)] & "..." & tail

proc podOf(topo: Topology, id: PodRef): PodInfo =
  for p in topo.pods:
    if p.id.ns == id.ns and p.id.pod == id.pod: return p

proc runScreen(o: Options) =
  let cfg = makeConfig(o)
  let fetch = viaKubeApi(cfg)
  let send = if o.evict: viaKubeApiSend(cfg) else: nil
  let floorSend = if o.saveFloors: viaKubeApiSend(cfg) else: nil
  var lowerPlan: LowerPlan                     # the lowering of a floor that waits for "y"
  var askingLower = false
  var pending: Hint                            # the hint that waits for "y"
  var asking = false
  var notice = ""                              # the answer to the last eviction, until the next key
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
  var view = 0                                 # 0: the nodes, 1: the recommendations, 2: the hints
  var hsel = 0
  var phase = false                            # the blinking of the pods that the hints advise moving
  var reco: RecoState
  var selected = 0
  var lastLoad = epochTime()
  var dirty = true
  var lastSize = (0, 0)
  var message = ""                             # shown in the status line once: "loading..."
  proc wrapLines(text: string, width: int): seq[string] =
    var line = ""
    for w in text.splitWhitespace:
      if line.len > 0 and line.len + 1 + w.len > width:
        result.add line
        line = w
      else: line.add (if line.len > 0: " " else: "") & w
    if line.len > 0: result.add line
  while true:
    let cols = terminalWidth()
    let termRows = terminalHeight()
    if (cols, termRows) != lastSize:
      lastSize = (cols, termRows)
      dirty = true
    if dirty:
      var lines: seq[string]
      var status = ""
      if view == 0:
        let (rows, perPage) = layout(termRows, snap.views.len, o.rows)
        let pages = max(1, (snap.views.len + perPage - 1) div perPage)
        page = clamp(page, 0, pages - 1)
        lines = frame(snap, cols, rows, page * perPage, perPage, phase, false)
        status = statusText(snap, o, page, pages, error)
      elif view == 2:
        let detailH = clamp(termRows div 3, 6, 11)
        let perPage = max(1, termRows - 2 - detailH)
        let hs = snap.hints.hints
        hsel = clamp(hsel, 0, max(0, hs.len - 1))
        if hs.len == 0:
          lines = wrapLines("No hints: no node is above its threshold (80% of CPU or memory), or no pod can be moved. " &
                            "Nothing is evicted by kubik.", cols)
        else:
          lines = renderHints(hs, cols, (hsel div perPage) * perPage, perPage, hsel, false)
          while lines.len < perPage + 1: lines.add ""
          lines.add "\e[38;2;90;90;100m" & "-".repeat(cols) & "\e[0m"
          for l in hintDetail(hs[hsel], snap.hints.notChecked, cols):
            if lines.len < termRows - 1: lines.add l
        for n in snap.hints.notes:
          for l in wrapLines("note: " & n, cols):
            if lines.len < termRows - 1: lines.add "\e[38;2;200;180;120m" & l & "\e[0m"
        if asking:
          let cautious = pending.advice == haCaution
          status = fitQuestion("Evict " & pending.pod.ns & "/" & pending.pod.pod & " from " & pending.node & "?" &
                               (if cautious: "  CAUTION: " & pending.cautions.join("; ") & "." else: ""),
                               (if cautious: "  capital Y = yes, other = no" else: "  y = yes, other = no"), cols)
        elif notice.len > 0: status = notice
        else:
          status = "kubik hints  " & $hs.len & (if o.evict: "  e evict (asks first)" else: " (read only: --evict to allow)") &
                   "  j/k move  h nodes  q to leave"
      else:
        let detailH = clamp(termRows div 3, 6, 11)
        let perPage = max(1, termRows - 2 - detailH)
        if reco.res.error.len > 0:
          lines = wrapLines("Recommendations are not available: " & reco.res.error, cols)
          status = "kubik  v: nodes  r: try again  q to leave"
        else:
          selected = clamp(selected, 0, max(0, reco.rows.len - 1))
          let first = (selected div perPage) * perPage
          lines = renderRows(reco.rows, cols, first, perPage, selected, false)
          while lines.len < perPage + 1: lines.add ""
          lines.add "\e[38;2;90;90;100m" & "-".repeat(cols) & "\e[0m"
          if reco.rows.len > 0:
            for l in detailLines(reco.rows[selected], cols):
              if lines.len < termRows - 1: lines.add l
          for n in reco.res.notes:
            for l in wrapLines("note: " & n, cols):
              if lines.len < termRows - 1: lines.add "\e[38;2;200;180;120m" & l & "\e[0m"
          if askingLower:
            status = fitQuestion("Lower the floor of " & lowerPlan.workload.namespace & "/" & lowerPlan.workload.name & " " & lowerPlan.container &
                                 " " & fmtMem(float(lowerPlan.floor)) & " > " & fmtMem(float(lowerPlan.measured)) &
                                 " (peak of " & $lowerPlan.pods & " pod(s), " & lowerPlan.sinceText & ")?",
                                 "  y = yes, other = no", cols)
          elif notice.len > 0: status = notice
          else:
            status = "kubik recommendations  " & $reco.rows.len & " containers  " & $(selected + 1) & "/" & $reco.rows.len &
                     "  j/k move  n/p page  l lower floor  v nodes  r reload  q to leave"
      if error.len > 0 and view == 0: status = "read failed: " & error & "  " & status
      if message.len > 0: status = message
      if status.len > cols: status = status[0 ..< cols]
      var text = "\e[H"
      for l in lines: text.add l & "\e[K\r\n"
      text.add "\e[J\e[" & $termRows & ";1H" & (if error.len > 0 and view == 0: "\e[38;2;255;110;110m" else: "\e[38;2;200;200;200m") &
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
      var reload = false
      while i < keys.len:                        # several keys may arrive in one read
        var k = $keys[i]
        if keys[i] == '\e' and i + 2 < keys.len and keys[i + 1] == '[':
          k = keys[i .. i + 2]
          i += 2
        inc i
        let perPage = max(1, termRows - 2 - clamp(termRows div 3, 6, 11))
        if askingLower:
          askingLower = false
          if k == "y" or k == "Y":
            let st = newFloorStore(floorSend, o.stateNamespace)
            let res = lowerFloor(st, lowerPlan, whoAmI(floorSend), int64(epochTime()))
            notice = res.message
            if res.outcome == loLowered: reload = true
          else: notice = "not lowered: cancelled"
          continue
        if asking:                              # the answer to the question: only y (Y for a caution) goes on
          asking = false
          if k == "Y" or (k == "y" and pending.advice == haAdvised):
            let pi = podOf(snap.topo, pending.pod)
            let res = evictPod(fetch, send, pending.pod.ns, pending.pod.pod, pi.uid, pending.node)
            notice = res.message
            lastLoad = 0
          else: notice = "not evicted: cancelled"
          continue
        notice = ""
        case k
        of "l", "L":
          if view != 1 or reco.rows.len == 0: notice = "l: open the recommendations (v) and pick a container first"
          elif not o.saveFloors: notice = "lowering a floor writes to the cluster: start kubik with --save-floors"
          else:
            let row = reco.rows[clamp(selected, 0, reco.rows.len - 1)]
            if row.floor <= 0: notice = "this container has no OOM floor"
            else:
              stdout.write "\e[" & $termRows & ";1H\e[38;2;245;200;80mmeasuring the peak since the floor was set...\e[0m\e[K"
              stdout.flushFile()
              let plan = planLower(fetch, promConfig(o.prom), newFloorStore(floorSend, o.stateNamespace), snap.topo,
                                   row.wref, row.container, int64(epochTime()))
              if plan.ok:
                lowerPlan = plan
                askingLower = true
              else: notice = "not lowered: " & plan.reason
        of "e", "E":
          if view != 2 or snap.hints.hints.len == 0: notice = "e: open the hints (h) and pick a pod first"
          elif not o.evict: notice = "eviction is off: start kubik with --evict (needs the right to create pods/eviction)"
          else:
            pending = snap.hints.hints[clamp(hsel, 0, snap.hints.hints.len - 1)]
            asking = true
        of "q", "Q", "\n", "\r": leave = true
        of "v", "V":
          view = 1 - view
          if view == 1 and not reco.loaded: reload = true
        of "h", "H": view = (if view == 2: 0 else: 2)
        of "r": (if view == 1: reload = true else: lastLoad = 0)
        of "j", "J", "\e[B": (if view == 1: inc selected elif view == 2: inc hsel else: inc page)
        of "k", "K", "\e[A": (if view == 1: dec selected elif view == 2: dec hsel else: dec page)
        of "n", "N", " ", "\e[C": (if view == 1: selected += perPage elif view == 2: hsel += perPage else: inc page)
        of "p", "P", "\e[D": (if view == 1: selected -= perPage elif view == 2: hsel -= perPage else: dec page)
        else: discard
      if leave: break
      dirty = true
      if reload:
        message = "loading recommendations (queries over " & $o.windowDays & " days)..."
        # draw the message first: the read blocks
        stdout.write "\e[" & $termRows & ";1H\e[38;2;245;200;80m" & message & "\e[0m\e[K"
        stdout.flushFile()
        reco = try: loadReco(fetch, snap, o)
               except CatchableError as e:
                 var st = RecoState(loaded: true)
                 st.res.error = e.msg
                 st
        message = ""
    else:
      # no key in this half second: the blinking pods change colour
      var blinking = false
      for h in snap.hints.hints:
        if h.advice == haAdvised: blinking = true
      if blinking and view == 0:
        phase = not phase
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
