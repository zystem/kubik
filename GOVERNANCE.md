# Governance

Written 2026-12-17. Kubik is a small project with one active maintainer.

## Roles

| Role | Who | Can |
|---|---|---|
| Maintainer | Andrii Zagriadskyi (`zystem`) | merge, release, change repository settings, decide |
| Contributor | anyone | open issues and pull requests, take part in discussions |

The people with access to sensitive resources (admin of the repository, the right to merge and release): the maintainer
only. Before a person gets more rights, the maintainer reads their earlier changes and asks in an issue.

## Decisions

The maintainer decides; a disagreement is talked through in the issue or pull request. The checks of `main` must pass.
There is no required second reviewer (one active author), so changes of the maintainer are not approved by another human
before the merge.

## Continuity

Everything needed to build, test and release is in the repository (`tools/`, `.github/`). The project cannot continue
without the maintainer today: there is no second person with access. Adding one is on [docs/roadmap.md](docs/roadmap.md).
The licence (MIT) allows anyone to fork.
