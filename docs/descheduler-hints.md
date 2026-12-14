# Hints for the descheduler

Kind: reference. Modules: [src/kubik/hints.nim](../src/kubik/hints.nim) (the rules),
[src/kubik/hintview.nim](../src/kubik/hintview.nim) (the text). Written 2026-12-14. **Nothing is evicted by kubik**: this
is a list of pods that could be moved and what the move would or would not break. It was run only on made-up numbers and
against a fake API server (and on the cluster `home`, where no node is above its threshold, so it listed nothing).

## What a hint says

`kubik` shows the hints three ways: the strips of the pods that are **advised** to move blink in the nodes view (red);
`h` opens the list with the reasons of the selected one; `kubik --plain --hints` prints the same as text.

A hint names a pod, the node it leaves, the node that could take it, which resource is too high (CPU or memory), and the
use of that resource on the node before and after. An **advised** hint has no caution; a hint **with caution** is listed
but its strip does not blink.

## The rules

| Step | Rule | Default |
|---|---|---|
| A node is *hot* | it is ready, and its CPU or memory use (the sum of the numbers of use of its pods, over its allocatable) is at or above the threshold | 80% of CPU or of memory |
| Which pods | taken until the estimate is below the threshold: the smallest pod that closes the gap alone, else the largest | at most 5 for each node |
| Never moved | a static (mirror) pod; a pod of a DaemonSet, a Job, a CronJob or a node; a pod with no controller; a critical pod (priority 2000000000 and above); a pod whose PodDisruptionBudget allows no disruption; a pod with no number of use | |
| A target node | ready, not cordoned; takes the pod's node selector and its tolerations of `NoSchedule` and `NoExecute` taints; has room for the pod's requests (CPU and memory) and for one more pod; stays at or below the ceiling after the move; its numbers of use are complete | ceiling 70% |
| The best target | the lowest load after the move; earlier moves of the same run are counted, so two nodes do not both fill the same target | |
| Cautions | the only replica of its workload (down while it restarts); a StatefulSet pod; an emptyDir or hostPath volume (data lost); a PersistentVolumeClaim (the volume may tie it to a node or zone); the budgets could not be read | |

The loads are the **numbers of use** (metrics.k8s.io), not requests. A node with a pod that has no number is
*incomplete*: it may send pods away (its load is at least what is known) but never receives one.

## What is not checked

Every hint says it: **node affinity, pod affinity and anti-affinity, topology spread constraints, and the zone or node
affinity of volumes**. The topology does not read them yet, so a hint may point to a node where the scheduler would put the
pod back, or refuse it. A hint is a hint, not a plan.

## Not done

- Eviction itself, with a confirmation: it needs a write right (the Eviction API), a flag that turns it on, and its own
  design. Not written.
- The other strategies of the descheduler (duplicates, too many restarts, pod lifetime, failed pods, affinity violations).
- Hints from requests against use (an overcommitted node that is not busy yet).
- The thresholds are the defaults of `HintPolicy`; there is no flag yet.
