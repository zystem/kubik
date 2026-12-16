## Target: the answer of `metrics.k8s.io` (`metricsk8s`) and the quantities in it.
include ./harness
import kubik/metricsk8s

fuzzTarget:
  try: discard quantity(input)
  except SourceError: discard
  try: discard newMetricsApiSource(answering(input)).now()
  except SourceError: discard
