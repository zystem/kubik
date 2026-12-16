## The glue between libFuzzer (built with clang, `-fsanitize=fuzzer`) and a Nim
## target. A target file includes this one and writes `fuzzTarget:` followed by
## the body that gets the bytes as `input: string`.
##
## The target says which exceptions are the parser's own, documented answer to
## bad input (for example `FloorError`) by catching them itself. Anything that
## gets out is a fault: a `Defect` (index, overflow, nil, assertion) or an
## exception the parser does not document. The harness reports it and aborts,
## so libFuzzer keeps the input as a crash.

proc NimMain() {.importc: "NimMain", cdecl.}
proc cAbort() {.importc: "abort", header: "<stdlib.h>", noreturn.}

proc LLVMFuzzerInitialize(argc: ptr cint, argv: pointer): cint {.exportc, cdecl.} =
  NimMain()
  0

template fuzzTarget(body: untyped) {.dirty.} =
  proc LLVMFuzzerTestOneInput(data: ptr UncheckedArray[byte], size: csize_t): cint
      {.exportc, cdecl.} =
    var input = newString(int(size))
    if size > 0: copyMem(addr input[0], data, int(size))
    try:
      body
    except Exception as e:
      stderr.writeLine "fuzz: fault: " & $e.name & ": " & e.msg
      stderr.writeLine e.getStackTrace()
      cAbort()
    finally:
      # ORC frees a tree of `ref` objects (a JsonNode) at the next collection, not
      # at once; without this LeakSanitizer would report the last tree at exit.
      # A real leak (a reference count that never reaches zero) stays.
      GC_fullCollect()
    0

# ---- a server that answers every request with the fuzz input ----

import std/strutils
import kubik/usage

proc answering(body: string, onceOnly = false): Fetch =
  ## A `Fetch` whose server says 200 and `body`. With `onceOnly` a path gets the
  ## body on its first request and an empty list on the next ones: a paged list
  ## whose input names a next page must end (the cap on pages has its own test).
  let seen = new seq[string]
  result = proc (path: string): Reply {.gcsafe.} =
    if onceOnly:
      {.cast(gcsafe).}:
        let p = path.split('?')[0]
        if p in seen[]: return (200, """{"items":[]}""")
        seen[].add p
    (200, body)
