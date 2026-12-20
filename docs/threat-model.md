# Threat model

Kind: explanation. Written 2026-12-20 from the code and the documents of the releases 0.1.0 and 0.1.1. It says what
kubik protects, who can attack it, how, and what stops them. It is a model, not a proof: each line says where the claim
is checked, and the last section lists what is not.

## What is protected

- **The cluster**: kubik reads it with the user's own rights and writes in two cases only (`--evict`, `--save-floors`).
- **The user's credentials**: a token, a client key, a kubeconfig.
- **The truth of what is shown**: wrong numbers can lead to a wrong eviction or a wrong limit.
- **The user's terminal** and the machine the program runs on.

## Actors

| Actor | Trust |
|---|---|
| The user at the terminal | trusted; kubik acts with their rights |
| The API server (Kubernetes) | trusted for identity (TLS, certificate checked), **not** trusted for the size or the shape of an answer |
| The history source (Prometheus, VictoriaMetrics, ringstore) | same: not trusted for the shape of an answer |
| Whoever can write ConfigMaps in `--state-namespace` | can change the OOM floors that kubik reads back |
| Whoever creates pods, names and labels in the cluster | controls strings that kubik prints |
| The supply chain (packages, Nim, the runner, the release) | trusted only as far as the pins and the signed provenance reach |

## Attack surface (every way data gets in)

1. The answers of the API server: lists of nodes, pods, PodDisruptionBudgets, metrics (`topology`, `metricsk8s`).
2. The answers of the history source and the event text of ringstore (`ringprom`, `ringstore`, `ringevents`).
3. The ConfigMaps of floors (`floorstore`, `floorclient`).
4. The kubeconfig and the files named on the command line.
5. The keyboard (the keys `e`, `h`, `l`, and the confirmations).
6. The build and release path (sources, packages, Nim, the workflow).

## Threats and what stops them

| # | Threat | Mitigation | Checked by |
|---|---|---|---|
| 1 | A broken or hostile server sends malformed JSON, a huge number, deep nesting or an endless list | one reader (`jsonsafe`) with limits: depth 512, a number of at most 400 characters, at most 1000 pages; an out-of-range number is clamped, not wrapped | unit tests; the fuzz targets `f_topology`, `f_metrics`, `f_ringprom`, `f_ringtext`, `f_floor` under AddressSanitizer and UndefinedBehaviorSanitizer on every pull request ([fuzzing.md](fuzzing.md)) |
| 2 | An attacker in the network reads or changes the traffic, or pretends to be the server | TLS 1.2/1.3 (BearSSL); the certificate is always checked against the given, the kubeconfig's or the system CA; there is no flag to skip the check | tests with a fake server; [security.md](security.md) |
| 3 | The credential leaks | it is read from the file the user names and kept in memory (security.md); kubik does not store it | the documents and the code review of one author. **Not checked:** by a test that a token never reaches a log or the screen |
| 4 | A write the user did not mean | writes are off unless a flag is given; an eviction asks a key for each pod (a capital `Y` when there are cautions) and sets the pod's uid as precondition; the floors are written only after a key | tests of `evict` and `floorclient` with a fake server. **Not run on a real cluster** |
| 5 | A wrong recommendation or hint is acted on | every one comes with its reasons; kubik says it is advice; the rules are written down ([recommendation-rules.md](recommendation-rules.md)) | tests of the rules; the data audit in [recommendation-data-audit.md](recommendation-data-audit.md) |
| 6 | Someone with write access to the floors ConfigMap lowers the floors | the document is decoded by `floorstore`, which raises `FloorError` on a bad one instead of applying it; the floors only change advice | the fuzz target `f_floor`; unit tests |
| 7 | A fault in C code (yyjson, BearSSL) or in the Nim runtime is exploited | every parser is fuzzed with the sanitizers; the fuzz builds keep the runtime checks of Nim on | the fuzz runs; **no** compiler hardening flags in the release build, and the checks setting of the release build is not stated here (see below) |
| 8 | A poisoned dependency, Nim, action or release | commits and hashes pinned; Nim checked by SHA-256; actions pinned by hash; the release is built from a clean tree in a fixed directory, twice, and signed with a provenance that a user can verify; the build can be repeated | `tools/release.py`, `docs/releasing.md`; Scorecard weekly |
| 9 | A name or label with control characters changes the user's terminal | **not mitigated**: such text is printed as it is | known gap, listed in security.md |

## What is not covered, and what is not checked

- **Terminal escape sequences in names** (threat 9): not handled. A sanitising of printed names is the fix.
- **The size of an answer**: depth, number length and page count are limited; the total bytes of one answer are not
  (not checked).
- **Hardening flags** (stack protector, `_FORTIFY_SOURCE`, PIE, RELRO) are not set in the release build; the sanitizers
  run in the fuzz builds only.
- **A plain `http://` API address** is allowed for the default loopback proxy; whether a remote `http://` address is
  refused is not checked.
- **The Nim packages** are not watched by a tool and not looked up in an advisory database ([dependencies.md](dependencies.md)).
- **Eviction and the writing of floors** have not been run on a real cluster.
- **No independent review** of the code; one active author.
- **Denial of service** by a slow server (a read that never ends) is not analysed.

## How the claims are kept true

A change to a parser, a flag that writes, the TLS setup or the release path changes a row of the table; the row is
changed in the same pull request. The table is read again at each release.
