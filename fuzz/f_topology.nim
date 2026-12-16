## Target: what the API server says of nodes, pods, ReplicaSets, HPAs and
## PodDisruptionBudgets (`topology.readTopology`). The same bytes are the answer
## to every list; a path asked for the second time gets an empty list.
include ./harness
import kubik/topology

fuzzTarget:
  try: discard readTopology(answering(input, onceOnly = true))
  except SourceError: discard
