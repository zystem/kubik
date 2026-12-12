# Research: recommendations for requests and limits

Kind: explanation (working notes). Written 2026-12-11 from memory and from web
search snippets; **nothing here was run** and the numbers of other projects
were not checked in their source. Check a number before it goes into code.

## What the others do

| Tool | Data | Method | Applies it? |
|---|---|---|---|
| VPA (recommender) | metrics-server or Prometheus history; OOM events from the API | decaying histogram (half-life about 24 h): CPU near a high percentile, memory near a high percentile, times a safety margin (about 15%, to be checked); after an OOM a sample is added: the larger of "bump up by a ratio (1.2?)" and "bump up by a minimum (100 MiB?)" | `Off` shows only; `Auto`/`Recreate` evicts; in-place resize is newer |
| Goldilocks | VPA in `Off` mode | shows the VPA numbers per namespace, in two QoS flavours (request = limit, or limit above request) | no |
| KRR (Robusta) | Prometheus (also Victoria, Thanos, Mimir) | CPU: a percentile (default high, to be checked), **no CPU limit**; memory: the weekly maximum plus a buffer (15%, to be checked); `--use_oomkill_data` bumps memory after OOM kills (off by default, to be checked) | no |
| kube-resource-report | metrics-server | shows requests against use ("slack") and its cost; little advice | no |
| Kubecost / OpenCost | Prometheus | right-sizing with a saving estimate | no (commercial: some) |
| PerfectScale, StormForge, ScaleOps, Cast AI | own agents | recommendations that also use OOM, throttling, seasonality, JVM/runtime hints | yes |

## Known problems (what a new tool should not repeat)

- **Startup spikes.** VPA skips samples of init containers; a pod that needs
  more memory for the first minute is sized too low, or one spike raises the
  number for a week. A tool needs the start of a pod marked in the data.
- **OOM is under-counted.** VPA reacts to most, not all, OOM situations
  (upstream docs). The reason `OOMKilled` is only "exit code 137"; any SIGKILL
  looks the same on some runtimes. A kernel OOM inside a container that does not
  end the container (a child process killed) leaves no pod status at all.
- **Broken numbers after a restart of the recommender**: a checkpoint rounding
  fault produced a memory recommendation of 0 (kubernetes/autoscaler#7726, as
  reported by Red Hat bug OCPBUGS-63455). Lesson: never emit a number below a
  floor, and never one far below the current request without a visible reason.
- **Trend- and period-blind.** A weekly maximum or a percentile does not see a
  growing leak, a monthly batch or a Monday peak when the window is shorter.
- **A recommendation that evicts.** `Auto` mode restarts pods at a bad time and
  fights HPA when both use CPU.
- **Averages hide throttling.** A pod at 40% average CPU can be throttled on
  every 100 ms period: use is the wrong signal for a CPU limit; the signal is
  the share of throttled periods and the throttled time.
- **The CPU limit debate** (Hockin: no CPU limits when every pod has a request;
  Grafana and others: limits buy predictability in shared clusters). A tool
  should show both the cost (throttling) and the protection (a noisy neighbour)
  and let the user choose a policy, default "no CPU limit, request from p95".

## What kubik can take (signals)

Sources are in the order of how cheap they are to get.

| Signal | Where | Answers |
|---|---|---|
| CPU and memory use of a container | kubelet `/metrics/resource` (already in ringstore), cAdvisor | the base of a request |
| Throttling: `container_cpu_cfs_throttled_periods_total` / `container_cpu_cfs_periods_total`, `container_cpu_cfs_throttled_seconds_total` | kubelet `/metrics/cadvisor` | is a CPU limit too low; how much |
| OOM: `container_oom_events_total` (kubelet 1.24+, to be checked: it was reported as always 0 on some setups) and `lastState.terminated` (`reason`, `exitCode`, `finishedAt`) of a container in the pod status | cAdvisor, Kubernetes API | is a memory limit too low; when |
| Memory kinds: working set, RSS, page cache, `container_memory_failcnt`, swap | cAdvisor | working set is what the kernel kills for, cache can be dropped |
| Restarts, start time of a container | API (`restartCount`, `startedAt`) | startup spikes, crash loops that fake a low use |
| Disk I/O: `container_fs_reads_bytes_total`, `container_fs_writes_bytes_total`, `container_blkio_*` (not always filled on cgroup v2, to be checked), node `node_disk_*` | cAdvisor, node_exporter | a noisy neighbour on a node's disk; ephemeral-storage requests |
| Pressure (PSI): `container_pressure_cpu_waiting_seconds_total` and the memory and I/O ones (kubelet feature, beta in recent versions, to be checked) | cAdvisor | CPU or memory *stall*, which use cannot show: a better signal than throttling |
| Ephemeral storage use against `ephemeral-storage` requests | kubelet summary | evictions by the kubelet |
| HPA and VPA objects, PDB, owners | Kubernetes API | do not recommend where an HPA scales on the same resource; never evict below a PDB |
| Node: allocatable, pressure conditions, eviction thresholds, `kube-reserved` | API, kubelet config | what is left when requests change |

## Ideas for the recommendation

1. **Per workload, not per pod.** Use the lanes of ringstore ([lanes.md in
   ringstore](https://github.com/zystem/ringstore/blob/main/docs/lanes.md)): a
   pod that was replaced is the same workload, so the history is not cut at a
   rollout.
2. **Memory request = what is needed not to be killed**: a high percentile or
   the maximum of the working set over a window of at least a week, plus a
   buffer. Memory limit = request (memory cannot be compressed, a burst above it
   is a kill). **OOM is a hard floor, not a decaying sample** (decision of the
   owner, 2026-12-11): see "The OOM floor" below.
3. **CPU request = a percentile of use** (p90-p95) of the busy time, not the
   average; **CPU limit unset by default**; if the user keeps limits, raise the
   limit until the throttled share is below a threshold, and say so. A limit
   does not reduce throttling: see "CPU limits and throttling" below.
4. **Say why**, with the data: "p95 0.31 cores over 14 days, 0 throttled
   periods, 2 OOM kills on 12-03" next to each number; show the old and the new
   number as strips, and what is freed on which node.
5. **Confidence**: too little history (less than a period, a pod that is new,
   few points) means no number, not a small one. A floor for every number.
6. **Startup**: mark the first N minutes of every container (from `startedAt`)
   and size the request from the steady part, the limit (memory) from the whole;
   or leave startup to `startupProbe` and a larger memory limit.
7. **Hidden effects** (also for the descheduler, which is the other half of
   kubik): lowering requests changes the **QoS class** (Guaranteed to
   Burstable) and the kernel's OOM score, so the pod is killed earlier on a
   full node; it changes **scheduling** (more pods fit, and a later node
   pressure evicts someone); a request below real use hides overcommit that
   only shows at the next peak; HPA on CPU utilisation divides by the request,
   so changing the request changes the scaling point; limits on a runtime with
   its own heap (JVM, Go `GOMEMLIMIT`) need the runtime setting changed with
   them; init containers and sidecars count in the effective request.
8. **Apply with care**: kubik only suggests and writes a patch (or a PR) by
   default; applying goes through an in-place resize where the cluster has it,
   else through a normal rollout, with PDB respected, and with a confirmation.

## The OOM floor

Decision of the owner (2026-12-11): a decaying histogram lets a number drift
back below a value that is known to kill the container. So:

- An OOM kill sets a **floor** for the memory of that workload and container:
  the larger of (the memory limit at the time of the kill times a margin) and
  (the last working set before the kill). The margin is a setting; the VPA
  uses a ratio and a minimum in bytes (about 1.2 and 100 MiB, to be checked).
- The recommendation is never below the floor. The percentile and the
  histogram only decide what is above it.
- The floor goes down **only** in two cases: the user presses a button that
  says "the new code uses less" (the floor is then replaced by what is
  measured after that moment, and the action is written to the event log with
  the user's name and the old value); or **no sample reached the floor and no
  OOM happened for 30 days** (the length is a setting). The second case lowers
  it to the largest working set of that period plus the margin, not to zero.
- A new image tag or digest does not lower the floor by itself. kubik shows
  "new version since the floor was set: measure again?" and waits.
- Two kinds of kills are kept apart. A **cgroup OOM** (the container reached
  its limit) sets the floor. A **node eviction for memory pressure** says that
  the *request* was too low for the node, not that the limit was: it raises a
  warning about the request and the node, and sets no floor.
- Only what cAdvisor and the pod status can see is counted: an OOM of a child
  process that does not end the container leaves no pod status, so the
  counter `container_oom_events_total` is needed next to `lastState`.
- The **OOM events** are kept in ringstore as a log that outlives the metric
  windows (see below). The **floor itself and every decision about it** (the
  value, who pressed the button, when, the old value, the lowering after a quiet
  period) are kubik's own state and live in a **ConfigMap** that kubik writes
  (decision of the owner, 2026-12-11), not in ringstore, which stays read-only
  for kubik. The floor is never computed again from a metric window that can be
  sealed and deleted. The shape of the ConfigMap (one per workload or one
  for all, the size limit of 1 MiB, who may write it) is not designed yet.
- **A quiet month is proof only with coverage.** Lowering after 30 days needs
  evidence that the container ran, with enough observed samples and under
  representative load; a month with zero replicas is not evidence, and the
  floor stays.

## CPU limits and throttling

The question was: does a CPU limit lower throttling? Not confirmed, and the
mechanism says the opposite. A CPU limit becomes a CFS quota in the cgroup;
throttling *is* that quota being used up in a 100 ms period. A container with
no limit has no quota, so `container_cpu_cfs_throttled_*` stays at zero.
What a limit can give is **predictability** (the kernel never hands the pod more
than the limit, so neighbours see the same load every time), which is the case
Grafana and the Kubernetes blog make for limits; neither claims fewer throttled
periods. Points to keep:

- A higher limit throttles less than a low one; no limit throttles never.
- Without a limit, a pod on a busy node still gets only a share by weight of
  its **request**. That is starvation, not throttling, and the throttling
  counters do not show it. The signal is PSI (`pressure_cpu_waiting`) or the
  run-queue delay. So "no limit" needs PSI, or the request must be honest.
- CPU Manager `static` (exclusive cores) needs Guaranteed pods with a whole
  number of CPUs, request equal to limit; it is a different tool, not a way to
  reduce throttling of an ordinary pod.
- Older kernels throttled pods that did not use their quota (a fault fixed in
  later kernels, to be checked against the kernel of the cluster).
- **Checked in the Kubernetes code (2026-12-11, `master` of
  kubernetes/kubernetes, files `pkg/kubelet/cm/helpers_linux.go`,
  `pkg/kubelet/kuberuntime/kuberuntime_container_linux.go`,
  `pkg/features/kube_features.go`; the cluster `home` runs v1.37.1):**
  - The CFS quota is computed from the **limit only** (`MilliCPUToQuota(cpuLimit)`);
    with no limit it is 0, which means no quota. The **request** becomes only
    `cpu.shares` (`MilliCPUToShares(cpuRequest)`). So request = limit changes
    the quota to exactly the limit and does nothing else to it: no code path
    makes it throttle less.
  - **The one exception** is exclusive CPUs: if the CPU Manager policy is
    `static`, the pod is Guaranteed and the container has an **integer** CPU
    request, the container gets its own cores and the code sets the quota to
    -1 (`hasExclusiveCPUs`). That is the feature gate
    `DisableCPUQuotaWithExclusiveCPUs` (beta and on by default since 1.33,
    locked on in 1.37, to be removed in 1.38). Before that fix such containers
    were throttled even on their own cores (a long-standing fault).
  - So the articles that saw "request = limit reduces throttling" probably saw
    one of: the static policy with whole CPUs (quota off), a limit that was
    raised at the same time as the request, or a change in the pod's
    neighbours (a Guaranteed request reserves the CPU, so less starvation,
    which the throttling counters do not show). **Not run:** none of these
    was reproduced here, and the articles were not read.
  - On the cluster `home` the kubelet has `cpuManagerPolicy: none` and
    `cpuCFSQuota: true`, so there request = limit would not remove the quota
    (read from the node's `configz`).

## JVM and Go runtimes

A container limit is not the only memory setting: a JVM has `-Xmx` or
`MaxRAMPercentage`, and Go has `GOMEMLIMIT`, so changing the limit without
them either wastes memory or still ends in an OOM. Proposal (owner's question,
2026-12-11):

- **Detect from the pod spec**, without any metric: environment variables
  (`JAVA_TOOL_OPTIONS`, `JDK_JAVA_OPTIONS`, `GOMEMLIMIT`, `GOGC`), the image,
  the command. kubik adds a note to the recommendation: "change this with the
  limit".
- **No runtime metrics for now.** kubik has no PromQL source (removed on
  2026-12-11, see "Data sources" below), so `jvm_memory_*` and `go_memstats_*`
  are not read at all.
- **Not in ringstore for now.** Ringstore reads the kubelet only. Scraping
  the applications means discovery, auth, a long tail of series and a budget
  (8 MiB, 100 mCPU) that was measured without them. If it is wanted later: a
  switch, an allowlist of a few series, and the pods chosen by the annotation
  `prometheus.io/scrape`; the budget must be measured again (not run).

## Ringstore: what to add

Today ringstore keeps only the use of containers, pods and nodes (CPU
counter, working set). For recommendations it should also keep:

- **Throttled periods and throttled seconds** per container (cAdvisor counters,
  the same as CPU).
- **OOM events**: the cAdvisor counter, **and** the `lastState.terminated`
  facts from the API as events (time, container, reason, memory limit and the
  last working set before the kill). Those are not samples but a small log; a
  separate event series with the owner table is enough.
- **Container start time and restart count** (a sample per scrape), to find
  startup phases and crash loops.
- **Memory kinds** (RSS, cache) and `failcnt`, if the cost is low.
- **Disk I/O** per container and per node, and **PSI** where the kubelet gives
  it.

This costs more series (about 4 more per container), so it should be a switch
per signal, and the step of slow signals (restart count, start time) may be
larger. The 8 MiB / 100 mCPU budget of ringstore must be measured again with
them: not run. This is a request to the Ringstore session, not a change made
from here.

### Retention kubik assumes

Decision of the owner (2026-12-11): **raw retention of 14 days**
(`--raw-retention=1209600`) so that a 14-day CPU p95 can be computed from raw
rates; coarse stays 30 days; no stored p95. The 30-day memory peak is read from
coarse `agg=max` and needs level-aware series discovery for replaced pods. A
90-day tier of five-minute buckets is an experiment only: measure the disk and
compare recommendations with raw data before it becomes a requirement. When the
requested interval is not covered, the result says what part was seen.

### Preserve observed peaks when compacting history

While raw samples are available, Ringstore can compute extrema on read.
When replacing samples with coarser history, keep the following fields per
container instance and aggregation window:

- **Memory working set (bytes).** Keep the minimum, maximum, sample count
  and time of the observed maximum. To merge windows, take the smallest
  minimum and largest maximum, carry the winning peak's original timestamp
  and sum the counts. Empty windows contribute zero samples and have no
  extrema. A peak between scrapes can still be missed, so retain OOM events
  and the memory limit in effect at the time, where known.
- **CPU use (cores).** Compute rates from consecutive CPU counter samples
  within the same container instance before taking the minimum and maximum.
  Skip pairs that cross a counter reset or have no positive elapsed time.
  Computing p95 later requires raw rates or a distribution summary.

Acceptance check: given an observed working-set maximum of 620 MiB for one
container on one day, compact its samples into hourly windows, then merge
those into a daily window. The daily maximum must still be 620 MiB.

## Data sources

Decision of the owner (2026-12-11): **ringstore is the source**, with
`metrics.k8s.io` as the current-values source and the Kubernetes API for
topology. The Prometheus and VictoriaMetrics (PromQL) source was **removed**
(`src/kubik/promql.nim` and its tests; they stay in the git history, commit
`ea3d6e6` and earlier). Reason: the recommendations need the OOM log, the lanes
and months of retention, which only ringstore keeps. What was found when this
was decided: a stock Prometheus or vmagent already stores the cAdvisor
signals (on 2026-12-11 the VictoriaMetrics of the cluster `home` held
`container_cpu_cfs_throttled_periods_total` 20 series,
`container_oom_events_total` 427, `container_fs_writes_bytes_total` 416,
`container_pressure_cpu_waiting_seconds_total` 6; no kube-state-metrics, no
`container_memory_failcnt`, no `container_blkio_*`), so the removal is a
choice of scope, not a lack of data. A user who has only Prometheus gets no
recommendations from kubik.

## Second mode: not on a laptop

Three ways, from least to most work:

| Way | Good | Bad |
|---|---|---|
| **Terminal over SSH or `kubectl exec`/`attach`** in a Pod | the same program, no new code | a terminal in a Pod; the user needs `exec` rights; no sharing |
| **Headlamp plugin** | a well-known UI, RBAC and OIDC for free, plugins run in the user's identity; plugins are loaded in a cluster by an init container that fills a volume | a second language (TypeScript/React); the strips view is harder to draw than in a terminal; the plugin only reads what the API gives, so data from ringstore needs the aggregated API (which exists) |
| **Own web UI** | the strips as SVG/canvas, our own auth | a server, a login, a second UI to keep |

Suggested order: the terminal program first; then a **server mode** of kubik
(`kubik serve`) that holds the same data layer and gives the same numbers as
JSON on a port behind the API server's auth (an aggregated API like ringstore's
`ringstore.zystem.io`, so RBAC and kubeconfig decide); a Headlamp plugin (or
a small web page) is then only a client of that API. That keeps one place for
the algorithms.

## Open questions for the owner

- Default policy for CPU limits: none (KRR, Hockin), or keep what is set? (Leaning: none, with PSI shown.)
- The design of the ConfigMap that holds the OOM floors: drafted in
  [design-oom-floor-store.md](design-oom-floor-store.md) (one ConfigMap for each workload, in kubik's namespace).
- The length of the OOM floor's quiet period (30 days?) and the margin.
- Is "apply" a feature, or only "show and write a patch"?
- Which signals go into ringstore first: throttling and OOM events (most
  useful), then start time and restarts, then disk I/O and PSI?
- Headlamp plugin or own page for the second mode?

## Sources (search snippets, not read in full)

- VPA algorithm: <https://ttanay.github.io/blog/vpa-algorithm>, <https://oneuptime.com/blog/post/2026-08-25-vpa-startup-spikes-oom-events/view>, <https://issues.redhat.com/browse/OCPBUGS-63455>
- KRR: <https://docs.robusta.dev/master/configuration/resource-recommender.html>, <https://github.com/robusta-dev/krr>
- CPU throttling and limits: <https://www.ibm.com/blog/kubernetes-cpu-throttling-the-silent-killer-of-response-time>, <https://grafana.com/blog/the-case-for-kubernetes-resource-limits-predictability-vs-efficiency>, <https://aws.amazon.com/blogs/containers/using-prometheus-to-avoid-disasters-with-kubernetes-cpu-limits>, <https://arxiv.org/html/2510.10747v1>
- OOM signals: <https://github.com/kubernetes/kubernetes/issues/108004>, <https://docs.cloud.google.com/kubernetes-engine/docs/troubleshooting/oom-events>
- Goldilocks: <https://goldilocks.docs.fairwinds.com/faq/>
- Installed for comparison on 2026-12-11 (Goldilocks 11.3.2, kube-resource-report 21.2.1, KRR v1.28.0), in the cluster `home`, namespace `resource-reports`: `~/github/my/talos/charts/reports.yaml` (private, not in this repository)
- Headlamp: <https://www.kubernetes.io/blog/2026/01/22/headlamp-in-2025-project-highlights/>
