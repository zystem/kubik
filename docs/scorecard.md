# OpenSSF Scorecard

Kind: explanation and record. The workflow is [.github/workflows/scorecard.yml](../.github/workflows/scorecard.yml):
it runs on every push to `main`, when a branch rule changes, weekly (Monday 04:23 UTC) and by hand, publishes to
scorecard.dev and uploads the SARIF result to code scanning. The job is the shared workflow `scorecard.yml` of
[zystem/ci](https://github.com/zystem/ci), called by commit hash (v0.1.2, from 2026-12-23; v0.1.1 before it; before that the workflow
held its own copy of the same steps); the caller grants the four permissions the job needs and no more. The runs on `main` through the shared
workflow (v0.1.1, 2026-12-21 and 2026-12-22) ended `success`. **Not checked:** that the result was published to scorecard.dev and the
scores read; **not run:** the workflow at v0.1.2.

## First read, 2026-12-16 (Scorecard v5 by hand, before the workflow existed): 5.4

| Check | Score | What is done or why it stays |
|---|---|---|
| Binary-Artifacts, Dangerous-Workflow, Fuzzing, License, Pinned-Dependencies, Token-Permissions, Vulnerabilities | 10 | nothing to do |
| CI-Tests | 9 | one old merged PR had no CI test; time will fix it |
| Dependency-Update-Tool | 0 | mended with `.github/dependabot.yml` (actions, base image); since 2026-12-21 the tool is Renovate (`renovate.json`), because Dependabot cannot read nimble. The Nim packages are pinned in `tools/ci.py` |
| Security-Policy | 0 | mended: `SECURITY.md` |
| SAST | 0 | **stays.** CodeQL does not read Nim; the sanitizers of the fuzz targets and the compiler warnings-as-errors are what runs |
| CII-Best-Practices | 0 | open: the project is not on bestpractices.dev yet (a separate task, see the badge rule) |
| Branch-Protection | 3 | the rules ask for `test`, forbid force push and deletion. Not on: required PRs, rules for administrators, up-to-date branches, review items. A change of the settings is the owner's decision |
| Code-Review | 0 | **stays.** One active author; no required approval (the standing decision on OSPS-QA-07.01) |
| Contributors, Maintained | 0 | by definition: one organisation, and the repository is younger than 90 days |
| Packaging, Signed-Releases | n/a | there is no release yet; provenance is added with the first one |

## Second read, 2026-12-17 (Scorecard v5 by hand, after PR 18, 19 and 20 were merged): 6.7

scorecard.dev, published by the workflow: 7 (2026-12-16 23:49 UTC). The workflow ran three times, all `success`.

| Check | First read | Second read |
|---|---|---|
| Dependency-Update-Tool | 0 | **10** |
| Security-Policy | 0 | **10** |
| Binary-Artifacts, Dangerous-Workflow, Fuzzing, License, Pinned-Dependencies, Token-Permissions, Vulnerabilities | 10 | 10 |
| CI-Tests | 9 | 9 (19 of 20 merged PRs) |
| Branch-Protection | 3 | 3 |
| Code-Review | 0 | 0 (0 of 25 changesets) |
| SAST, CII-Best-Practices, Contributors, Maintained | 0 | 0 |
| Packaging, Signed-Releases | n/a | n/a (no release) |

Changed after the first read, outside the score: the checks `fuzz`, `fuzz (address)` and `fuzz (undefined)` are
required for `main` next to `test` (2026-12-16). A rename of one of those jobs needs the same change in the branch
rules, or a pull request waits for ever.

Not run: the score after a release exists (Packaging, Signed-Releases); any change of the branch rules for
administrators, up-to-date branches or required pull requests.
