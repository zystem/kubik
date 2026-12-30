# OpenSSF Scorecard

Kind: explanation and record. The workflow is [.github/workflows/scorecard.yml](../.github/workflows/scorecard.yml):
it runs on every push to `main`, when a branch rule changes, weekly (Monday 04:23 UTC) and by hand, publishes to
scorecard.dev and uploads the SARIF result to code scanning. The job is the shared workflow `scorecard.yml` of
[zystem/ci](https://github.com/zystem/ci), called by commit hash (v0.1.5, from 2026-12-29, taken by Renovate's pull request on 2026-12-30, not run yet by the scorecard workflow; v0.1.3 from 2026-12-26 before it, then v0.1.2 from 2026-12-23 and v0.1.1; before that the workflow
held its own copy of the same steps); the caller grants the four permissions the job needs and no more. The runs on `main` through the shared
workflow ended `success` (v0.1.1: 2026-12-21 and 2026-12-22; v0.1.2: 2026-12-24). The result of the run on `d129836` was read in full
(third read below). **Not checked:** that scorecard.dev has it (its page for the repository answered 404 on 2026-12-24).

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

## Third read, 2026-12-24 (the workflow at zystem/ci v0.1.2, run 51625039088 on `d129836`, Scorecard v5.7.0): 7.4

Read from the `results.json` of the run's artifact `scorecard-results`; all 18 checks are listed.

| Check | Second read | Third read | Why |
|---|---|---|---|
| Binary-Artifacts, Dangerous-Workflow, Fuzzing, License, Pinned-Dependencies, Security-Policy, Token-Permissions, Vulnerabilities | 10 | 10 | nothing to do |
| Dependency-Update-Tool | 10 | 10 | "update tool detected", after the move from Dependabot to Renovate |
| CI-Tests | 9 | **10** | 30 of 30 merged pull requests had a CI test |
| Signed-Releases | n/a | **10** | 3 of the last 3 releases have 3 signed artifacts |
| CII-Best-Practices | 0 | **5** | badge detected: Passing (Silver is not counted here) |
| Code-Review | 0 | 0 | **stays.** 0 of 29 changesets; the standing decision on OSPS-QA-07.01 |
| SAST | 0 | 0 | **stays.** CodeQL does not read Nim |
| Contributors, Maintained | 0 | 0 | by definition: one organisation; the repository is younger than 90 days |
| Packaging | n/a | -1 (not counted) | "packaging workflow not detected": the release is made by `release.yml` with `gh release create`, which Scorecard does not take as packaging. Not decided whether to change that |
| Branch-Protection | 3 | -1 (not counted) | `internal error … some github tokens can't read classic`: the `GITHUB_TOKEN` of the job cannot read the classic branch protection, so no score was made. The settings did not change. A token that can read them is a decision of the owner; not given |

Not run: a Scorecard run with a token that reads the branch protection (so the score of Branch-Protection is unknown
since the second read); a change of the branch rules; the page on scorecard.dev.
