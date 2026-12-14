import std/strutils
import unittest2
import kubik/[usage, floorstore, collect, recommend, recoview]

const
  MiB = 1024'i64 * 1024
  GiB = 1024 * MiB
  day = 86400

proc ci(pod, container: string, cpuReq: float, memReq: int64, cpuQ: float, memPeak: int64, history = 14 * day): ContainerInput =
  ContainerInput(id: PodRef(ns: "shop", pod: pod, container: container), cpuReq: cpuReq, memReq: memReq, memLim: memReq,
                 historySeconds: history, windowSeconds: 14 * day, coverage: 0.95,
                 hasCpu: true, cpuQuantile: cpuQ, cpuPeak: cpuQ * 2, hasMem: true, memPeak: memPeak)

proc item(kind, name: string, i: ContainerInput, replicas = 1): WorkloadContainer =
  WorkloadContainer(workload: WorkloadRef(namespace: "shop", kind: kind, name: name), container: i.id.container,
                    replicas: replicas, input: i)

proc build(): tuple[c: Collected, rows: seq[RecoRow]] =
  var c = Collected(items: @[
    item("Deployment", "idle", ci("idle-1", "app", 2.0, 4 * GiB, 0.1, 500 * MiB), replicas = 3),   # lowers
    item("Deployment", "tight", ci("tight-1", "app", 0.1, 100 * MiB, 0.5, 900 * MiB)),             # raises
    item("Deployment", "young", ci("young-1", "app", 1.0, GiB, 0.3, 500 * MiB, history = 2 * day)), # no number
    item("Deployment", "fine", ci("fine-1", "app", 0.33, 690 * MiB, 0.3, 600 * MiB))])             # keeps
  let recs = recommendations(c)
  (c, recoRows(c, recs))

suite "rows":
  test "a raise comes first, then a lowering, then the rest; the marks tell":
    let (_, rows) = build()
    check rows.len == 4
    check rows[0].workload == "shop/Deployment/tight"
    check rows[1].workload == "shop/Deployment/idle"
    check rows[^1].workload == "shop/Deployment/young"
    check mark(rows[0].rec.cpuReq.verdict) == "^"
    check mark(rows[1].rec.cpuReq.verdict) == "v"
    check mark(rows[^1].rec.cpuReq.verdict) == "?"
    check rows[1].replicas == 3

  test "plain text: current > recommended with a mark; no escape sequences":
    let (_, rows) = build()
    let lines = renderRows(rows, 120, 0, 10, -1, plain = true)
    check lines.len == 5                                  # the header and four rows
    check "WORKLOAD" in lines[0] and "CPU LIMIT" in lines[0]
    check "2>110m v" in lines[2]                          # idle: 2 cores to 110m (p95 0.1 x 1.1, 10m steps)
    check "idle" in lines[2] and "app x3" in lines[2]
    check "4.00 GiB>" in lines[2]
    check "100m>" in lines[1] and "^" in lines[1]
    check "?" in lines[4]
    for l in lines: check '\e' notin l

  test "the selected row is marked; the screen version has colours and the selected row is inverted":
    let (_, rows) = build()
    check renderRows(rows, 120, 0, 10, 1, plain = true)[2].startsWith("> ")
    let coloured = renderRows(rows, 120, 0, 10, 1, plain = false)
    check "\e[7m" in coloured[2]
    check "\e[38;2;" in coloured[1]

  test "a narrow terminal drops the limit columns; paging shows a slice":
    let (_, rows) = build()
    let narrow = renderRows(rows, 90, 0, 10, -1, plain = true)
    check "CPU LIMIT" notin narrow[0] and "CPU REQ" in narrow[0]
    check renderRows(rows, 120, 2, 1, -1, plain = true).len == 2

  test "the reasons of a row, in words, with the warnings":
    let (_, rows) = build()
    let d = detailLines(rows[1], 100).join("\n")        # idle
    check "idle / app  (3 replicas)" in d
    check "CPU request" in d and "lower:" in d and "p95 100m over 14.0 d" in d
    check "CPU limit" in d and "keep:" in d
    check "memory request" in d
    let young = detailLines(rows[^1], 100).join("\n")
    check "no number: only 2.0 d of history, 7.0 d are needed" in young
    for l in detailLines(rows[1], 60): check l.len <= 62     # wrapped to the width (a little slack for one long word)
