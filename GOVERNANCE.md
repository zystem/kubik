# Governance

Written 2026-12-17, changed 2026-12-20. Kubik is a small project: one active author and a second maintainer with write access.

## Roles

| Role | Who | Can |
|---|---|---|
| Owner and maintainer | Andrii Zagriadskyi (`zystem`) | everything: merge, release, change repository settings (admin), decide |
| Maintainer | Juliesergienko | write access: triage issues, merge a pull request whose checks pass, push a tag to make a release |
| Contributor | anyone | open issues and pull requests, take part in discussions |

The people with access to sensitive resources: admin of the repository, the settings and the badge entry: the owner only (a
personal repository has no role between write and owner); the right to merge and to push a tag (a release): both
maintainers. Before a person gets more rights, the owner reads their earlier changes and asks in an issue.

## Decisions

The owner decides; a disagreement is talked through in the issue or pull request. The checks of `main` must pass.
There is no required second reviewer (one active author), so changes of the maintainer are not approved by another human
before the merge.

## If one maintainer cannot go on

The project must be able to answer issues, accept changes and release a version within a week of the loss of either
maintainer. What each task needs, and who can do it:

| Task | What it needs | Who can do it |
|---|---|---|
| create, close, label and answer issues | write access | either |
| merge a pull request | write access; the checks of `main` pass (branch protection: `test`, `fuzz`, `fuzz (address)`, `fuzz (undefined)`) | either |
| make a release | write access to push a tag `vX.Y.Z`, signed with a key of [docs/allowed_signers](docs/allowed_signers) (the owner's or the second maintainer's); the steps in [docs/releasing.md](docs/releasing.md); `release.yml` builds, signs the provenance with its own identity (GitHub artifact attestation) and publishes with the token of the run | either |
| update the dependencies | Renovate opens the pull requests; merge them | either |
| change the settings, the branch protection, the security settings, give or take access | admin | the owner only |
| read private vulnerability reports | admin | the owner only; see [SECURITY.md](SECURITY.md) |

Nothing else is needed: the CI keeps no secret that a person could lose (the release job uses the token of its run and
the keyless signing of GitHub), the project has no domain name, and the licence (MIT) lets anyone who has the
repository carry on.

If the **owner** is the one who cannot go on, the second maintainer carries on with write access as above. Taking over
the settings and the badge entry needs the owner's account to be handed over or the repository to be transferred
(Settings, Transfer ownership); the owner keeps the arrangement for that in a place the second maintainer can reach.
Moving the project to an organisation with two owners removes this single point. Not done; it is on
[docs/roadmap.md](docs/roadmap.md).

The second maintainer has write access since 2026-12-20 (`gh api repos/zystem/kubik/collaborators`). The code is
still written almost only by one person; that is the honest answer to `bus_factor`.
