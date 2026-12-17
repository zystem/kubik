# Roadmap

Kind: explanation. Written 2026-12-17; covers the next twelve months. A plan, not a promise: items move or fall out.

## Next (weeks)

- A first release: archives and an image built from a clean tree, release notes, git tags, signed provenance
  (GitHub artifact attestations) and a documented way to verify it. Until then everything here is built from source.
- Read the data in a thread, so that a slow API server does not freeze the screen.
- Lower an OOM floor after a quiet period, and on a `new-version-seen`; drop the floors of workloads that are gone.
- Documents for contributors are in place (this change); next a measured test coverage and a style tool in CI.

## Later (months)

- The adapter of `ringstore` for the ordinary mode.
- Other strategies of the descheduler (duplicates, many restarts, pod lifetime, failed pods, affinity violations) and flags
  for the thresholds of the hints.
- Hints from requests against use, for a node that is overcommitted but not busy yet.
- A second person with access to the repository, and a second reviewer (see [GOVERNANCE.md](../GOVERNANCE.md)).

## Not planned

A web interface, a database of its own, and write actions that do not ask first.
