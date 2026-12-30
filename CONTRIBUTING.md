# Contributing

Written 2026-12-17. One person maintains kubik today; changes from anyone are welcome through GitHub.

## How to propose a change

1. Open an issue for anything bigger than a typo, so that the idea can be talked over first.
2. Make a branch from an up-to-date `main`, change the code, **add or change a test for the change** (a new function,
   setting, flag or message needs a test and its line in the page of `docs/` in the same pull request).
3. Run the checks (below), sign off every commit (`git commit -s`), open a pull request. Required checks for `main`: `test`, `fuzz`, `fuzz (address)`,
   `fuzz (undefined)`. A pull request that fails one is not merged.

## Build and test

You need Python 3 and a C compiler; `tools/ci.py` downloads a pinned Nim, checks its SHA-256, fetches the pinned
packages and runs every test program:

```bash
python3 -I tools/ci.py
```

It ends with a line such as `ci: 19 of 19 programs passed` (run on 2026-12-17) and leaves a JUnit XML file for each test
program in `build/test-results/`. With your own Nim (2.2 or newer): `nimble test`.

Fuzz targets, five minutes in all (a minute each): `python3 -I tools/fuzz.py --seconds 300` (needs clang, see [docs/fuzzing.md](docs/fuzzing.md)).

## Report a defect

Open an issue with the form "Bug report" (it asks for the items below). A report that can be followed is fixed sooner:

- the output of `kubik --version` (the version and the commit);
- the command line, **without a token or any other secret**, and how kubik reaches the cluster (kubeconfig, token file,
  ServiceAccount, `kubectl proxy`);
- the Kubernetes version and, for a history source, which one (Prometheus, VictoriaMetrics, ringstore);
- what you expected and what you saw; one frame from `--plain` is the best evidence;
- the error line of the status bar, if any.

A security problem is not a defect report: see [SECURITY.md](SECURITY.md).

## What a change must meet

- **Tests**: as major functionality is added, tests of it are added to the suite in `tests/`. A fault found by a fuzz
  target gets a regression test or a corpus seed in `fuzz/corpus/`.
- **Warnings are errors**: the build fails on the warnings listed in `STRICT_WARNINGS` in `tools/ci.py`.
- **Style**: the Nim standard style (NEP-1: two spaces, `camelCase` procedures, `PascalCase` types), enforced by
  `nimpretty` of the pinned Nim (indent 2, longest line 160): `tools/ci.py` runs `tools/style.py` and a file that differs
  fails the check `test`. To format your change: `python3 -I tools/style.py --fix --nimpretty PATH-TO-NIMPRETTY`
  (`nimpretty` is in the `bin` folder of Nim; another version of Nim may format differently, so use the pinned one that
  `tools/ci.py --install-nim DIR` installs).
- **Static analysis**: nim-analyzer runs on `src/kubik.nim` in the check `nim-analyzer` (`.github/workflows/nim-analyzer.yml`; the
  packages come from `tools/analyzer_deps.py`, the pins of `tools/ci.py`). A finding is mended in the code, never switched off:
  no rule, file or level is dropped, and an `except` that catches an error sets what the code falls back to.
- **Coverage**: statement coverage of `src/` stays at 90 % or more (`tools/coverage.py`, the CI job `coverage`; see
  [docs/coverage.md](docs/coverage.md)). New code comes with tests that run it.
- **Test results are XML** (JUnit), never read from console text. A check is never switched off to get green: a failing
  check is mended.
- **Scripts**: simple ones in `ysh`, bigger ones in Python or Nim; no `shell=True`, no `sh -c`.
- **No secret** in the repository, in a log or in an argument.
- **Documentation**: English, short sentences; say what was run and when; never leave a claim the code does not do.

## Legal

By sending a change you say you may license it under the MIT licence of the project, and every commit of a pull
request carries a sign-off of the [Developer Certificate of Origin](https://developercertificate.org/): the line
`Signed-off-by: Your Name <you@example.com>`, added by `git commit -s`. The workflow `dco` (the shared one of
`zystem/ci`) fails a pull request that has a commit without it; commits of bots are exempt. To add it to the commits you
already made: `git rebase --signoff main`, then `git push --force-with-lease`.

## Security problems

Do not open an issue: see [SECURITY.md](SECURITY.md).
