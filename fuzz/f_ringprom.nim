## Target: the answers of a Prometheus-compatible server to the queries about the
## `ringstore_*` metrics (`ringprom`): signals, the numbers of now, the numbers of a
## container over a window, and the terminations. The same bytes answer every query.
include ./harness
import kubik/ringprom

fuzzTarget:
  for flavour in [fPrometheus, fVictoria]:
    let fetch = answering(input)
    let cfg = defaultConfig(flavour)
    try:
      discard readSignals(fetch, cfg)
      discard newRingPromSource(fetch, cfg).now()
      discard readTerminations(fetch, cfg)
      discard containerStats(fetch, cfg, 3600, 30)
    except SourceError: discard
