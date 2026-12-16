# OpenSSF Scorecard

Kind: explanation and record. The workflow is [.github/workflows/scorecard.yml](../.github/workflows/scorecard.yml):
it runs on every push to `main`, when a branch rule changes, weekly (Monday 04:23 UTC) and by hand, publishes to
scorecard.dev and uploads the SARIF result to code scanning. The action is pinned by commit hash; the job has the
least permissions it needs.

## First read, 2026-12-16 (Scorecard v5 by hand, before the workflow existed): 5.4

| Check | Score | What is done or why it stays |
|---|---|---|
| Binary-Artifacts, Dangerous-Workflow, Fuzzing, License, Pinned-Dependencies, Token-Permissions, Vulnerabilities | 10 | nothing to do |
| CI-Tests | 9 | one old merged PR had no CI test; time will fix it |
| Dependency-Update-Tool | 0 | mended: `.github/dependabot.yml` (actions, base image). Nimble is not read by Dependabot; Nim packages are pinned in `tools/ci.py` |
| Security-Policy | 0 | mended: `SECURITY.md` |
| SAST | 0 | **stays.** CodeQL does not read Nim; the sanitizers of the fuzz targets and the compiler warnings-as-errors are what runs |
| CII-Best-Practices | 0 | open: the project is not on bestpractices.dev yet (a separate task, see the badge rule) |
| Branch-Protection | 3 | the rules ask for `test`, forbid force push and deletion. Not on: required PRs, rules for administrators, up-to-date branches, review items. A change of the settings is the owner's decision |
| Code-Review | 0 | **stays.** One active author; no required approval (the standing decision on OSPS-QA-07.01) |
| Contributors, Maintained | 0 | by definition: one organisation, and the repository is younger than 90 days |
| Packaging, Signed-Releases | n/a | there is no release yet; provenance is added with the first one |

Not run: the first run of the workflow on GitHub; the score after the fixes above.
