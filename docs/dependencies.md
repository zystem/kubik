# Dependencies

Kind: reference. Written 2026-12-20. It says how kubik chooses, obtains and tracks what it is built from. The pins
themselves are in [tools/ci.py](../tools/ci.py) (`DEPS`, `NIM_VERSION`, `NIM_SHA256`) and [kubik.nimble](../kubik.nimble).

## What kubik is built from

| What | Used for | Where it comes from | How it is pinned |
|---|---|---|---|
| Nim 2.4.4 (the language needs 2.2 or newer) | the compiler | the CI jobs and the fuzz image: the mirror `ghcr.io/zystem/nim-upstream` of the upstream image (`/opt/nim`); the release and a developer's machine: the `linux_x64` archive of nim-lang.org | the image by digest (`NIM_IMAGE`) and the SHA-256 of its `bin/nim` (`NIM_BIN_SHA256`), or the SHA-256 of the archive (`NIM_SHA256`), all in `tools/ci.py`; a different hash is refused. The two sources hold the same 12070 entries (files, links, folders; compared 2026-12-30 for 2.4.4) |
| `kubeclient` | the Kubernetes client (kubeconfig, requests, pages) | `zystem/nim-kubeclient` | a commit, in `kubik.nimble` and in `tools/ci.py` |
| `bearssl_tls`, `bearssl` | TLS 1.2 and 1.3 | `zystem/nim-bearssl-tls`, `zystem/nim-bearssl` (a fork of BearSSL) | a commit each, in `tools/ci.py` |
| `yyjson` | the one JSON reader (`jsonsafe`) | `zystem/nim-yyjson` (a wrapper of the C library yyjson) | a commit, in `tools/ci.py` |
| `unittest2` 0.3.2 | the tests only | its git repository | a commit in `tools/ci.py` (`UNITTEST2_COMMIT`); the exact version in `kubik.nimble` |
| GitHub Actions of the workflows | CI and the release | the actions' repositories | each by commit hash, with its version in a comment |
| The base image of ClusterFuzzLite | the fuzz build | OSS-Fuzz base builder | by digest in `.clusterfuzzlite/Dockerfile` (which also copies Nim from the mirror image, by digest) |

## How a dependency is chosen

- **Few, and small.** The program needs a Kubernetes client, TLS and a JSON reader; nothing else is taken (no web
  framework, no terminal library beyond the standard one).
- **Under the maintainer's own review where it parses untrusted bytes.** The client, the TLS layer and the JSON wrapper
  are the maintainer's own packages, so a fault found by kubik's fuzzing is mended at its source.

## How it is obtained

`tools/ci.py` (and `tools/release.py`, which loads it) fetches each package by its pinned commit hash into the build folder
(so a moved tag cannot change it) and compiles with `--path:` to it; there is no `nimble install` in the CI or in the
release. A checkout that is not at the pinned commit stops the run. Nim is downloaded once, its SHA-256 is checked, and the release build installs it in a
fixed directory (see [releasing.md](releasing.md)).

## How it is tracked

- **One tool: Renovate** ([renovate.json](../renovate.json)); Dependabot is not used (it cannot read nimble). It opens
  pull requests for the actions (their hashes, with the version in a comment, including the `zystem/ci` workflows), the
  base image of the fuzz build (its digest), the Nim mirror image (its tag and digest, in the `COPY --from=` line of
  `.clusterfuzzlite/Dockerfile`, which `tools/ci.py` reads, so it is written once) and, by a custom manager, the four Nim packages (`kubeclient`,
  `bearssl_tls`, `bearssl`, `yyjson`: the commit in `tools/ci.py` and, for `kubeclient`, in `kubik.nimble`, in one
  branch), and `unittest2` (the commit `UNITTEST2_COMMIT` in `tools/ci.py` with its version in the comment, and the `requires` line of
  `kubik.nimble`, one branch). A pull request is merged only when the checks pass. Run: the pull requests for the four Nim packages
  (2026-12-29 and 2026-12-31, merged). **Not run yet:** a pull request of the `unittest2` manager (the first one shows whether it
  moves the commit with the version; until then `tests/` must run on the version `kubik.nimble` names, which a test checks).
- **Not tracked by a tool:** the files that go with a new Nim (`NIM_VERSION`, `NIM_SHA256` of the archive and `NIM_BIN_SHA256` in
  `tools/ci.py`: Renovate cannot compute a hash of a file inside an image) are changed by hand. A Renovate pull
  request for a new Nim image fails the test `tools/test_nim_image.py` and the check of `bin/nim` until they are changed; the
  maintainer does that in the same pull request. **Not run yet:** such a pull request (the first one shows whether it fails as written here).
- **Weekly:** the OpenSSF Scorecard run ([scorecard.md](scorecard.md)) shows pinning and update-tool findings.
- **Not run:** a lookup of the pinned packages in an advisory database (OSV or GitHub advisories) and a check that
  every pin is the newest one. It is on the [roadmap](roadmap.md) as a scheduled job.

## To change a pin

1. Change the commit in `kubik.nimble` and in `tools/ci.py` (the same one).
2. Run `python3 -I tools/ci.py`, then the fuzz targets (`python3 -I tools/fuzz.py --seconds 300`).
3. Open a pull request; the checks must pass.
