## The whole path of a recommendation, read only: the signals and the numbers of
## the ringstore agent (through Prometheus or VictoriaMetrics), the log of
## terminations, the stored OOM floors, then the collector and the engine.
##
## Nothing is written to the cluster unless `RecoOptions.send` is set (kubik `--save-floors`).
## A floor that the terminations of the window raise is raised **in memory** for the
## recommendation either way. With a `send`, each raised workload is then written with
## `FloorStore.update` (create or replace, on a conflict read again and apply again; no delete);
## what could not be written stays in `unsaved`, with the reason in `notes`.

import std/[httpcore, tables]
import ./[usage, topology, floorstore, floorclient, ringprom, terminations, collect, recommend]

type
  RecoOptions* = object
    prom*: PromConfig
    windowSeconds*, scrapeSeconds*: int
    stateNamespace*: string
    policy*: Policy
    settings*: Settings                  ## the margins of the floor
    send*: Send                          ## nil: read only. Set: the raised floors are saved through it
  RecoResult* = object
    collected*: Collected
    recs*: seq[Recommendation]
    notes*: seq[string]
    error*: string                       ## not empty: no recommendations at all, and why
    unsaved*: int                        ## workloads whose floors were raised in memory from events and are not stored
    saved*: int                          ## workloads whose floors were written by this call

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
    var raisedBy = initOrderedTable[string, (WorkloadRef, seq[OomEvent])]()   # the events of the workloads whose floor went up
    var perWorkload = initTable[string, (WorkloadRef, seq[OomEvent])]()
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
      let name = configMapName(w)
      var entry = perWorkload.getOrDefault(name, (w, newSeq[OomEvent]()))
      entry[1].add t.toOomEvent
      perWorkload[name] = entry
      if applyEvent(doc, t.toOomEvent, o.settings, now) == arRaised: raisedBy[name] = perWorkload[name]
      floors.items[name] = Loaded(state: lsOk, doc: doc, resourceVersion: loaded.resourceVersion)
    result.unsaved = raisedBy.len
    if o.send != nil and raisedBy.len > 0:
      let store = newFloorStore(o.send, o.stateNamespace)
      var denied, conflicts, failed, refused = 0
      var lastDetail = ""
      for name, entry in raisedBy:
        if denied > 0: break                  # no right: the other writes would be refused the same way
        let evs = entry[1]
        let r = store.update(entry[0], proc (d: var FloorDoc): bool = applyEvents(d, evs, o.settings, now) > 0)
        case r.outcome
        of uoWritten:
          inc result.saved
          dec result.unsaved
        of uoUnchanged: dec result.unsaved    # somebody else stored it already
        of uoRefused: inc refused; lastDetail = r.detail
        of uoConflicts: inc conflicts
        of uoDenied: inc denied; lastDetail = r.detail
        of uoFailed: inc failed; lastDetail = r.detail
      if denied > 0:
        result.notes.add "Floors could not be saved: " & lastDetail & ". The namespace '" & o.stateNamespace &
                         "' must exist, and the credentials need get, list, create and update on its configmaps."
      if failed > 0:
        result.notes.add $failed & " floor(s) could not be saved: " & lastDetail
      if conflicts > 0:
        result.notes.add $conflicts & " floor(s) were not saved: still changing after " & $MaxTries & " tries."
      if refused > 0:
        result.notes.add $refused & " floor(s) were not saved: the stored document cannot be read (" & lastDetail & ")."
    if unmapped > 0:
      result.notes.add $unmapped & " termination(s) of pods that no longer exist could not be assigned to a workload."
  if result.saved > 0:
    result.notes.add $result.saved & " floor(s) raised from the terminations were saved to ConfigMaps in '" &
                     o.stateNamespace & "'."
  if result.unsaved > 0 and o.send == nil:
    result.notes.add $result.unsaved & " floor(s) raised from the terminations are not saved: kubik is read-only here " &
                     "(--save-floors writes them)."
  result.collected = buildInputs(topo, stats, floors, o.windowSeconds)
  result.recs = recommendations(result.collected, o.policy)
  result.notes.add result.collected.notes
