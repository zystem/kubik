# The log of terminations from ringstore's API

Kind: reference. Module: [src/kubik/ringevents.nim](../src/kubik/ringevents.nim), written 2026-12-14 from the
description of the `events` resource in ringstore's `docs/read-api.md` at the tag `v0.2.0`. **Not run against a real
ringstore**: the 9 tests use canned answers.

Used when ringstore runs in its ordinary mode (not as an agent for Prometheus; for that mode see
[source-ringstore-prometheus.md](source-ringstore-prometheus.md)). The API server authenticates the reader, so the reader
needs the RBAC verb `list` on `events` of the group `ringstore.zystem.io`. Ringstore must be started with `--events`.

| Function | What it does |
|---|---|
| `readEvents(fetch, query)` | `GET /apis/ringstore.zystem.io/v1alpha1/events` with `from`, `to`, `kind`, `reason`, `namespace` (all optional, encoded) |
| `parseEvents(body)` | 17 fields by tab, `-` is none; oldest `lastAt` first |
| `Termination.toOomEvent` | for the floor of [design-oom-floor-store.md](design-oom-floor-store.md): applied once by uid and time |

- A line that cannot be read (too few fields, a word where a number is wanted, an unknown kind, no pod, no time) is
  counted in `skipped` and never becomes a record. Extra fields at the end are ignored.
- `404` is reported as "ringstore older than 0.2.0, or the read group is off"; `403` as a missing RBAC right.
- **An empty answer cannot tell "no records" from "events are off"**: ringstore does not say. The screen must word it as
  "no records (are the events on?)". Asked of ringstore: a way to tell (not answered yet).
- A termination with no working set or limit is `0` here, meaning none, not a measured zero.
