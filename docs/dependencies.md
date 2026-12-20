# Dependencies

Kind: reference. Written 2026-12-20. It says how kubik chooses, obtains and tracks what it is built from. The pins
themselves are in [tools/ci.py](../tools/ci.py) (`DEPS`, `NIM_VERSION`, `NIM_SHA256`) and [kubik.nimble](../kubik.nimble).

## What kubik is built from

| What | Used for | Where it comes from | How it is pinned |
|---|---|---|---|
| Nim 2.4.0 (the language needs 2.2 or newer) | the compiler | nim-lang.org, the `linux_x64` archive | version and SHA-256 in `tools/ci.py`; the download is refused on a different hash |
| `kubeclient` | the Kubernetes client (kubeconfig, requests, pages) | `zystem/nim-kubeclient` | a commit, in `kubik.nimble` and in `tools/ci.py` |
| `bearssl_tls`, `bearssl` | TLS 1.2 and 1.3 | `zystem/nim-bearssl-tls`, `zystem/nim-bearssl` (a fork of BearSSL) | a commit each, in `tools/ci.py` |
| `yyjson` | the one JSON reader (`jsonsafe`) | `zystem/nim-yyjson` (a wrapper of the C library yyjson), v1.0.0 | a commit, in `tools/ci.py` |
| `unittest2` 0.3.0 | the tests only | its git repository | a commit in `tools/ci.py` (`UNITTEST2_COMMIT`); the exact version in `kubik.nimble` |
| GitHub Actions of the workflows | CI and the release | the actions' repositories | each by commit hash, with its version in a comment |
| The base image of ClusterFuzzLite | the fuzz build | OSS-Fuzz base builder | by digest in `.clusterfuzzlite/Dockerfile` |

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

- **Actions and the base image:** Dependabot ([.github/dependabot.yml](../.github/dependabot.yml)) opens a weekly pull
  request; it is merged only when the checks pass.
- **The Nim packages and Nim itself:** **no tool tracks them.** Dependabot does not read nimble files. The maintainer
  looks at the repositories of the packages when one of them is released, and a new pin is one pull request that changes `kubik.nimble` and `tools/ci.py` together.
- **Weekly:** the OpenSSF Scorecard run ([scorecard.md](scorecard.md)) shows pinning and update-tool findings.
- **Not run:** a lookup of the pinned packages in an advisory database (OSV or GitHub advisories) and a check that
  every pin is the newest one. It is on the [roadmap](roadmap.md) as a scheduled job.

## To change a pin

1. Change the commit in `kubik.nimble` and in `tools/ci.py` (the same one).
2. Run `python3 -I tools/ci.py`, then the fuzz targets (`python3 -I tools/fuzz.py --seconds 300`).
3. Open a pull request; the checks must pass.
