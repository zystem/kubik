# Changelog

Versions follow `X.Y.Z`; before 1.0.0 anything may change between minor versions. The release notes of a
version are its section below.

## Unreleased

- unittest2 0.3.2 (Renovate's pull request for `kubik.nimble`, with the commit of `UNITTEST2_COMMIT` in `tools/ci.py` set by hand to the tag v0.3.2:
  Renovate did not move it, so the tests had run on 0.3.0 although `kubik.nimble` asked for 0.3.1). The tests run with 0.3.2 from now on.
  `renovate.json` has a manager for that commit now (same dependency name as the `requires` line, so one branch), and a test fails when
  the version in the comment differs from the one `kubik.nimble` requires. Not run: a Renovate pull request of the new manager.
- nim-analyzer runs on `src/kubik.nim` on every pull request and on `main` (`.github/workflows/nim-analyzer.yml`, the shared workflow of
  `zystem/ci` v0.1.5; image 0.3.2 pinned inside it; the packages are put in place by `tools/analyzer_deps.py` from the pins of
  `tools/ci.py`). The first run, here with the same image, found 5 `NA008 empty-except` (`evict.nim`, `floorclient.nim` twice,
  `floorlower.nim`, `ringprom.nim`); each handler now sets its fallback value, with the same behaviour as before, and the run
  finds nothing (15 test cases, 0 failures). The workflow passed on GitHub on pull request 66; since 2026-12-30 its job `nim-analyzer / nim-analyzer` is a required check of `main`.
- `docs/scorecard.md` and this file name `zystem/ci` v0.1.5 (the pins of `dco.yml` and `scorecard.yml` were moved by Renovate on 2026-12-30;
  the two workflows did not change between v0.1.3 and v0.1.5). Not run: the scorecard workflow on v0.1.5.
- Nim 2.4.0 → 2.4.4 (Renovate's pull request for the mirror image, with the three values it cannot compute changed by hand:
  `NIM_VERSION`, `NIM_SHA256` of the archive and `NIM_BIN_SHA256` of `bin/nim`). The archive of nim-lang.org and the image hold the
  same 12070 entries (compared 2026-12-30). Not run: a release build with 2.4.4 (the next release is the first); the fuzz run on CiNim.
- Renovate has no schedule any more (it was `before 6am on monday`, copied from a template with no reason): the bot opens its pull
  requests at once, at most five at a time. Not run: the first run after the merge.
- `docs/allowed_signers` holds the signing key of the second maintainer too, so that she can sign a release tag when the owner cannot
  (not run: no tag has been signed with it yet).
- The CI jobs and the ClusterFuzzLite image take Nim 2.4.0 from the mirror image `ghcr.io/zystem/nim-upstream` (by digest;
  `--from-image`), not from nim-lang.org. The release build still uses the archive (its SHA-256 is part of the repeatable build).
- The mirror image of Nim is written once, in `.clusterfuzzlite/Dockerfile`; `tools/ci.py` reads it from there, so Renovate moves
  one line. `NIM_VERSION`, `NIM_SHA256` and `NIM_BIN_SHA256` stay by hand and a test fails until they match the new image.
- Renovate replaces Dependabot (`renovate.json`): it also updates the pinned Nim packages. The scorecard and dco
  workflows call the shared workflows of `zystem/ci` (v0.1.5 since 2026-12-30, by Renovate's pull request).
- `docs/scorecard.md`: the third read of the Scorecard (7.4, 2026-12-24).
- The weekly long fuzz run moved from GitHub (`cflite_batch.yml`, now by hand only) to Buildbot with a kept corpus.
- The weekly long fuzz run is made by CiNim (trigger `fuzz-kubik-weekly`; first run 2026-12-26, no crash), not by Buildbot, which was removed
  on 2026-12-27. `docs/fuzzing.md`, `cflite_batch.yml` and `tools/fuzz.py` say so.

## 0.1.2 - 2026-12-21

The first release with an SBOM. No change of behaviour was made on purpose: the source was reformatted by `nimpretty`
and the tests pass.

- `kubik.spdx.json`: an SPDX 2.3 list of what the program is built from (kubik, the pinned packages by commit, the Nim
  that builds it, the test package), with its own attestation. No licence is stated for the packages.
- The code format is a check (`tools/style.py`); statement coverage is measured (`tools/coverage.py`, 93.6 % on 2026-12-20)
  with a floor of 90 %.
- Every commit of a pull request needs a DCO sign-off (`git commit -s`); the check is the workflow `dco`.
- Documents: secrets policy, the policy on dependency and code findings, supported versions, threat model, dependencies.
- Files: `kubik-0.1.2-linux-amd64.tar.gz`, its provenance (`.intoto.jsonl`), `kubik.spdx.json` and `SHA256SUMS`.

## 0.1.1 - 2026-12-19

The first release whose file can be rebuilt by anyone. No change in the program.

- The build installs the pinned Nim into a fixed directory (`/tmp/kubik-release-nim`), because the C code Nim writes
  depends on where Nim is installed. 0.1.0 was built with Nim in another directory and cannot be rebuilt byte for
  byte; its provenance is still valid (see `docs/releasing.md`).
- Files: `kubik-0.1.1-linux-amd64.tar.gz`, its provenance (`.intoto.jsonl`) and `SHA256SUMS`.

## 0.1.0 - 2026-12-17

The first release. Linux amd64 only; built from the tag by `.github/workflows/release.yml`.

- A terminal view of a cluster: a block for each node, a strip for each pod, with CPU or memory as the length;
  `--plain` prints one frame as text.
- Connection with a token, a client certificate, a kubeconfig (`--kubeconfig`, `--context`), or the ServiceAccount of a
  Pod; TLS 1.2/1.3 with BearSSL, certificates always checked.
- Hints for the descheduler, and `--evict` (one pod, after a key).
- Recommendations of requests and limits from the history in Prometheus, VictoriaMetrics or ringstore, with the reasons.
- OOM floors kept in ConfigMaps (`--save-floors`).
- Every parser of data from the cluster is fuzzed under AddressSanitizer and UndefinedBehaviorSanitizer on every pull
  request; faults found that way are fixed (see `docs/fuzzing.md`).
- **Not run on a real cluster:** `--evict` and the writing of floors (`docs/security.md`).
- Files: `kubik-0.1.0-linux-amd64.tar.gz`, its provenance (`.intoto.jsonl`) and `SHA256SUMS`; how to verify them is in
  `docs/releasing.md`.
