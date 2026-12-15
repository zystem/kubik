# Design: the store of OOM floors

Kind: explanation (a design, dated 2026-12-13, **the rules and the document are in `src/kubik/floorstore.nim`; the client is not written**). It answers the open question of
[research-recommendations.md](research-recommendations.md) ("The OOM floor"): where kubik keeps the floors and
the decisions about them. Nothing here was run.

## What is stored, and what is not

kubik keeps **its own state** in ConfigMaps that it writes: the floor of a container, and every decision about it.
Ringstore stays read-only for kubik and keeps only the log of terminations (`events`, 365 days). The floor is never
computed again from a metric window, because a window can be sealed and deleted.

| Data | Where | Why |
|---|---|---|
| A termination (OOM, eviction) | ringstore `events` | the fact, kept 365 days, repaired between replicas |
| The floor of a container, and the decisions about it | kubik's ConfigMap | a decision of the user or of kubik, must outlive the 365 days |
| Memory samples, working set, CPU rates | ringstore series | the evidence, and it may expire |

## Decision: one ConfigMap for each workload, in kubik's own namespace

Three shapes were weighed.

| Shape | For | Against |
|---|---|---|
| One ConfigMap for the whole cluster | one read | the limit of 1 MiB; every write hits one object, so two kubik instances conflict all the time; one bad write damages every floor |
| One ConfigMap in each namespace of a workload | RBAC and deletion follow the namespace | kubik needs write on ConfigMaps **in every namespace**, which also lets it overwrite any ConfigMap there; a deleted namespace removes the history |
| **One ConfigMap for each workload, in the namespace of kubik** | the write right is for one namespace only; writes to different workloads never conflict; an object is a few KiB, far from the limit; one `list` with a label reads all | many objects (one for each workload that ever had a floor); a name must be derived |

**Chosen: the third.** The right to write is the narrowest one, and a conflict is possible only for the same
workload.

### Name and labels

- Namespace: `--state-namespace` (default `kubik-system`).
- Name: `oomfloor-` + the first 16 hex digits of SHA-256 of `<namespace>/<kind>/<name>` (the workload's own names can be
  long, and a ConfigMap name is limited to 253 characters of a DNS subdomain). The full identity is in the data, so the
  name is only an address, never parsed.
- Labels: `app.kubernetes.io/managed-by=kubik`, `kubik.zystem.io/kind=oom-floor`. One `list` with this selector
  reads all the floors (paged with `limit`/`continue`, as the topology is).
- The workload is the controller found by `controllerOf`: Deployment, StatefulSet, DaemonSet, Job/CronJob, or the
  ReplicaSet itself when it has no Deployment. A pod with no controller is its own workload (`Pod`).

### Data

One key, `floor.json`, holds the document; a ConfigMap has no other key. The size of the document is checked before
a write (it must stay below 256 KiB; a workload has few containers, so this is a guard, not an expectation).

```json
{
  "schema": 1,
  "workload": {"namespace": "shop", "kind": "Deployment", "name": "cart"},
  "containers": {
    "app": {
      "floorBytes": 734003200,
      "setAt": 1765843200,
      "source": "oom",
      "evidence": {"eventUid": "…", "eventLastAt": 1765843100, "memLimit": 536870912,
                   "workingSet": 530579456, "margin": 1.2, "marginMinBytes": 104857600},
      "image": "registry/cart@sha256:…",
      "appliedUntil": 1765843100,
      "log": [
        {"at": 1765843200, "by": "kubik", "kind": "raise", "old": 0, "new": 734003200,
         "reason": "OOMKilled"}
      ]
    }
  }
}
```

- `source`: `oom` (a cgroup OOM raised it), `button` (the user lowered it), `quiet` (a quiet period lowered it).
- `appliedUntil`: the `lastAt` of the newest event already applied. kubik applies only events with a larger
  `lastAt`, and the pair (`eventUid`, `lastAt`) makes an apply **idempotent**: a restart, or a second kubik, never
  counts one OOM twice.
- `log`: the last 50 decisions of this container (the oldest are dropped);
  each has the time, who (`kubik` or the user's name), the kind (`raise`, `lower-button`, `lower-quiet`,
  `new-version-seen`), the old and the new value, and the reason.
- Unknown `schema` greater than the one kubik knows: kubik **reads nothing** from that object and says so; it never
  rewrites it.

### Rules (from the owner's decisions of 2026-12-11)

1. **A raise is automatic and only upwards.** A new cgroup OOM sets the floor to the larger of the old floor,
   `memLimit × margin` and the last `workingSet` before the kill (the margin is a setting). A node eviction for memory
   pressure raises a warning and **sets no floor**.
2. **A lowering is never automatic except after a quiet period with coverage**: 30 days (a setting) with no OOM, no
   sample that reached the floor, and an adequate observed coverage (`agg=count` of ringstore over the days the
   container ran; a month with no replica is not evidence). It lowers to the largest working set of the period plus
   the margin, not to zero.
3. **The button** replaces the floor by what is measured after that moment, and writes `lower-button` with the
   user's name and the old value.
4. **A new image digest changes nothing by itself.** kubik writes `new-version-seen` once and shows "measure
   again?"; the user decides.
5. **If the store cannot be read** (no right, a timeout, an unknown schema), kubik gives **no memory recommendation
   lower than the current request** for that workload and says why. An unreadable floor is never taken as "no floor".

### Writes

- `create` for the first floor, then `update` with the `resourceVersion` that was read. On `409 Conflict` kubik reads
  again and applies the same decision again: the rules are functions of the stored document and the events, so the
  result is the same. At most 5 tries, then the write is reported as failed (and rule 5 holds).
- Who writes: the in-cluster kubik (service account) and a local kubik (the user's kubeconfig) may both write;
  `resourceVersion` keeps them apart. A local run with no right to write works **read-only** and says so.
- The name of the user comes from `SelfSubjectReview` (`authentication.k8s.io/v1`, GA in Kubernetes 1.28). If it is
  not available, kubik writes the identity it cannot verify as `unknown`, never a guess.

### RBAC

A Role in `--state-namespace` only: `get`, `list`, `create`, `update` on `configmaps`. No `delete` and no `patch`
(a floor is never deleted by kubik; see below). Reading the topology and ringstore needs its own, separate, read-only
rights, which are not widened by this.

### What is left in the store, and for how long

A workload that is gone keeps its ConfigMap: a deployment that returns must find its floor. kubik shows such floors as
"workload not seen for N days" and the user removes them (a button, which needs the `delete` verb and is therefore
off unless the Role has it). No automatic deletion.

## Trade-offs that stay

- Anyone who may write the ConfigMaps can lower a floor. The log is **not signed**; the protection is RBAC.
- Many small objects load the API server a little: one `list` per refresh, paged. Not measured.
- The store is per cluster. A floor does not follow a workload that moves to another cluster.

## Open

- The value of the margin and of its minimum (the VPA's ratio 1.2 and 100 MiB are to be checked in its code).
- Whether the quiet period of 30 days is the same for all (a CronJob that runs monthly may need more).
- Whether `kubik-system` is the right default name, and who creates the namespace in a local run.

## Plan to build it

1. Done 2026-12-13, `src/kubik/floorstore.nim` (27 tests): the document type, encode and decode, the rules as pure procs (raise from an event,
   apply a button, quiet-period check), with tests for idempotence, monotonic raise, unknown schema, the size guard.
2. Done 2026-12-13: `src/kubik/floorclient.nim` (16 tests, against a stand-in API server with `resourceVersion`):
   list, load, create, replace, the retry on 409, and `viaKubeApiSend` in `fetch.nim`. Not run on a real API server.
3. The reader of ringstore `events` (after the release that has it).
4. A try on a real cluster (the home one): a test OOM, and the check of the floor in the ConfigMap. Not run yet.
5. Done 2026-12-14: saving from the terminations (`src/kubik/recoload.nim`, `kubik --save-floors`). Off by default: without the
   flag kubik is read-only and says how to turn saving on. With it, every workload whose floor the terminations of the
   window raise is written with `FloorStore.update` (create or replace with the `resourceVersion`, read again on a 409, at most
   5 tries; no delete, no patch). The same event is never counted twice, so the next run writes nothing new. What cannot be
   written stays in memory for that run, with the reason in the notes: no right (the note names the verbs and says the
   namespace `--state-namespace` must exist; kubik does not create it), a document that cannot be read, a failure, or
   conflicts. The first refusal for lack of right stops the other writes of that run.
   Run: 14 cases against a stand-in `Send` (created once with the event inside, a conflict, no right, stored by another
   run, no send) and a pty/plain run against a fake API server (one ConfigMap created in `kubik-system`).
   **Not run on a real cluster.** Not done: the lowering after a quiet period, `new-version-seen`, and the removal of
   floors of gone workloads.
6. Done 2026-12-14: the button (`src/kubik/floorlower.nim`, key `l` in the recommendations view, needs `--save-floors`).
   `l` on a container that has a floor measures the largest working set of the **live pods of the workload since the floor
   was set** (one `max_over_time` query over that span), then asks `Lower the floor of ns/name container A > B (peak of N
   pods, D d)? y = yes, other = no`. Only `y` writes: `FloorStore.update` reads the document again and applies
   `lowerByButton` to it, so a floor that somebody else changed meanwhile is not overwritten blindly. The new floor is the
   measured number itself (no margin; the recommendation adds its own buffer on top of the peak). The log gets
   `lower-button` with the user's name from `SelfSubjectReview` (`unknown` when the API does not answer, never a guess) and
   the old and new value. Refused with the reason on the status line: no floor, less than one day since the floor, the
   store cannot be read, no measurement of the live pods (pods that are gone are not counted: they are never mapped by
   name), the peak is not below the floor.
   Run: 7 cases of the module (plan, refusals, write with the log, `unknown`, concurrent change) and a pty run with a fake
   API (needs the flag; `n` writes nothing; `y` writes 200 MiB with `by: anna`). **Not run on a real cluster.**

