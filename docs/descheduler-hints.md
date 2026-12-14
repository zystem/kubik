# Hints for the descheduler

Kind: reference. Modules: [src/kubik/hints.nim](../src/kubik/hints.nim) (the rules),
[src/kubik/hintview.nim](../src/kubik/hintview.nim) (the text). Written 2026-12-14. **Kubik evicts only when it was started with `--evict` and the user confirms each pod** (see
[Eviction](#eviction)): the list says which pods could be moved and what the move would or would not break. It was run only on made-up numbers and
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

## Eviction

Off by default; the screen is read only. `kubik --evict` (screen only; `--plain` refuses it) turns it on.

- In the hints view (`h`) pick a pod with `j`/`k` and press `e`. The status line asks
  `Evict ns/pod from node?` and waits for one key. For an advised hint `y` goes on; for a hint with cautions the line lists
  them and only a capital `Y` goes on. Any other key cancels. Without `--evict`, `e` says that eviction is off.
- Kubik reads the pod again first and stops when it is not the pod that was on the screen (other uid, other node,
  already terminating). The request is a `policy/v1` Eviction (never a plain delete) with the uid as a precondition, so a
  pod that took the name later is not hit, and a PodDisruptionBudget is honoured by the API server.
- The answer is on the status line until the next key: evicted; refused (HTTP 429, a PodDisruptionBudget does not allow it
  now; the server's own message is shown); not allowed (the credentials need `create` on `pods/eviction`, and `get` on `pods`);
  gone; changed; failed.
- RBAC needed: `get`, `list` on pods (as now) and `create` on `pods/eviction`. The right is not asked for unless `--evict`.
- Run 2026-12-14: unit tests of the module (8 cases) and a pty test with a fake API server (off, cancel, `y`, 429, and the
  refusal of `--plain --evict`). **Not run on a real cluster. Not run: the capital `Y` for a hint with cautions.**

## Not done

- A log file of evictions (the API server's audit log has them; kubik keeps none).
- Evicting several pods at once, or on its own: every eviction is one pod, one confirmation.
- The other strategies of the descheduler (duplicates, too many restarts, pod lifetime, failed pods, affinity violations).
- Hints from requests against use (an overcommitted node that is not busy yet).
- The thresholds are the defaults of `HintPolicy`; there is no flag yet.
