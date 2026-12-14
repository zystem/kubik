## What every source of numbers gives the screen: the CPU and memory of pods,
## now and over time. Where the pods are (node, owner, requests) comes from the
## Kubernetes API, never from here, so a source needs only (namespace, pod).

type
  Metric* = enum mCpu, mMem            ## CPU in cores, memory in bytes
  PodRef* = object
    ns*, pod*: string
    container*: string                 ## "" = the whole pod; a name = that container only
  PodUsage* = object
    id*: PodRef
    cpu*, mem*: float
    hasCpu*, hasMem*: bool             ## false: the source gave no number; `cpu`/`mem` are then 0 and mean nothing
  Point* = tuple[t: int64, v: float]   ## unix seconds, value
  Series* = object
    id*: PodRef
    points*: seq[Point]
  HistoryQuery* = object
    metric*: Metric
    pods*: seq[PodRef]                 ## the pods to return, e.g. those of one node
    fromT*, toT*: int64                ## unix seconds
    step*: int                         ## seconds
  ContainerStats* = object             ## what a source knows of one container over a window
    windowSeconds*: int
    historySeconds*: int               ## how long the data of this instance reaches back (0 = unknown)
    coverage*: float                   ## seen share of the samples the window should hold, 0..1
    hasCpu*, hasMem*, hasThrottle*, hasPsi*: bool
    cpuQuantile*, cpuPeak*: float      ## cores
    memPeak*: int64                    ## bytes
    throttleRatio*: float              ## the worst share of throttled periods
    psiCpuWaiting*: float              ## seconds waiting for CPU per second
  Reply* = tuple[code: int, body: string]
  Fetch* = proc (pathAndQuery: string): Reply {.gcsafe.}
    ## GET of a path on the server of the source; the connection, the address
    ## and the credentials belong to whoever made the proc.
  Usage* = object
    name*: string
    now*: proc (): seq[PodUsage] {.gcsafe.}
    history*: proc (q: HistoryQuery): seq[Series] {.gcsafe.}   ## nil: no history
  SourceError* = object of CatchableError

proc hasHistory*(u: Usage): bool = u.history != nil
