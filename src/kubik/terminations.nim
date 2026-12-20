## One record of the log of terminations and evictions, as the sources give it
## (ringstore `events` through the Kubernetes API, or the `ringstore_*`
## metrics of the agent through Prometheus), and its conversion for the floor.

import ./floorstore

type
  Termination* = object                        ## one record of the log of terminations or evictions
    ns*, pod*, container*, reason*, uid*, qos*, node*: string
    exitCode*: int
    lastAt*, firstAt*: int64
    count*, missed*, restartCount*: int
    workingSet*, memLimit*, memRequest*: int64 ## 0 = none (the record has none)
    evicted*: bool

proc toOomEvent*(t: Termination): OomEvent =
  ## For `floorstore.applyEvent`: it is applied once by (uid, lastAt) and only for a
  ## cgroup OOM; an eviction becomes kind "evicted" and sets no floor.
  OomEvent(kind: (if t.evicted: "evicted" else: "terminated"), reason: t.reason,
           container: t.container, uid: t.uid, lastAt: t.lastAt,
           memLimit: t.memLimit, workingSet: t.workingSet)
