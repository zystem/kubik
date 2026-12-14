## The whole path of a recommendation, read only: the signals and the numbers of
## the ringstore agent (through Prometheus or VictoriaMetrics), the log of
## terminations, the stored OOM floors, then the collector and the engine.
##
## Nothing is written to the cluster here. A floor that the terminations of the
## window would raise is raised **in memory** for the recommendation and counted in
## `unsaved`; saving it is a step of its own.

import std/[httpcore, tables]
import ./[usage, topology, floorstore, floorclient, ringprom, terminations, collect, recommend]

type
  RecoOptions* = object
    prom*: PromConfig
    windowSeconds*, scrapeSeconds*: int
    stateNamespace*: string
    policy*: Policy
    settings*: Settings                  ## the margins of the floor
  RecoResult* = object
    collected*: Collected
    recs*: seq[Recommendation]
    notes*: seq[string]
    error*: string                       ## not empty: no recommendations at all, and why
    unsaved*: int                        ## floors raised in memory from events, not stored

proc readOnlySend*(fetch: Fetch): Send =
  ## The store of floors wants a `Send`; this one only reads, so nothing here can write.
  result = proc (meth: HttpMethod, path, body: string): Reply {.gcsafe.} =
    if meth != HttpGet: (405, "kubik is read-only here") else: fetch(path)

proc defaultOptions*(prom: PromConfig, windowSeconds = 14 * 86400, scrapeSeconds = 30,
                     stateNamespace = "kubik-system"): RecoOptions =
  RecoOptions(prom: prom, windowSeconds: windowSeconds, scrapeSeconds: scrapeSeconds,
              stateNamespace: stateNamespace)

proc loadRecommendations*(fetch: Fetch, topo: Topology, o: RecoOptions, now: int64): RecoResult =
  var signals: Signals
  var stats: Table[PodRef, ContainerStats]
  var terms: seq[Termination]
  try:
    signals = readSignals(fetch, o.prom)
    if not signals.present:
      result.error = "no ringstore agent exposes to this server (ringstore_info was not found): " &
                     "the recommendations need its metrics"
      return
    stats = containerStats(fetch, o.prom, o.windowSeconds, o.scrapeSeconds)
    terms = readTerminations(fetch, o.prom)
  except SourceError as e:
    result.error = e.msg
    return
  for sg in [sgCrate, sgStart, sgThrottle]:
    if sg in signals.known and sg notin signals.enabled:
      result.notes.add "The signal '" & $sg & "' is off in ringstore: the numbers that need it are missing."
  var floors = newFloorStore(readOnlySend(fetch), o.stateNamespace).listAll()
  if floors.error.len == 0:
    var owner = initTable[(string, string), WorkloadRef]()
    for p in topo.pods: owner[(p.id.ns, p.id.pod)] = WorkloadRef(namespace: p.id.ns, kind: p.ownerKind, name: p.ownerName)
    var unmapped = 0
    for t in terms:
      if t.evicted: continue
      let key = (t.ns, t.pod)
      if key notin owner:
        inc unmapped                       # the pod is gone: its workload is not known, and is never guessed from the name
        continue
      let w = owner[key]
      let loaded = floors.find(w)
      if loaded.state notin {lsOk, lsAbsent}: continue
      var doc = loaded.doc
      if applyEvent(doc, t.toOomEvent, o.settings, now) == arRaised: inc result.unsaved
      floors.items[configMapName(w)] = Loaded(state: lsOk, doc: doc, resourceVersion: loaded.resourceVersion)
    if unmapped > 0:
      result.notes.add $unmapped & " termination(s) of pods that no longer exist could not be assigned to a workload."
  if result.unsaved > 0:
    result.notes.add $result.unsaved & " floor(s) raised from the terminations are not saved: kubik is read-only here."
  result.collected = buildInputs(topo, stats, floors, o.windowSeconds)
  result.recs = recommendations(result.collected, o.policy)
  result.notes.add result.collected.notes
