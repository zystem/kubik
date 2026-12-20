# Secrets policy

Kind: reference. Written 2026-12-20. It says which secrets and credentials the project has or touches, how they are stored,
who may use them, and when they are rotated. The state it describes was read on 2026-12-20 with `gh secret list`,
`gh variable list` and `gh api repos/zystem/kubik/actions/permissions/workflow`.

## What exists

| What | Where | Rule |
|---|---|---|
| **No repository, environment or organisation secret** is used by the workflows | GitHub Actions | The CI and the release need none. A new secret is added only with a line in this table and in the pull request that needs it. |
| The token of a workflow run (`github.token`) | one run | Read-only by default (`permissions: contents: read` at the top of each workflow); a job asks for more only for itself: the release job gets `contents: write`, `id-token: write` and `attestations: write`. The default of the repository is "read". |
| The signing identity of a release | Sigstore, keyless (GitHub artifact attestation) | There is **no signing key to store, copy or lose**; the proof is the workflow's own identity. |
| The maintainer's own account and keys (GitHub login, SSH key for tags, if used) | the maintainer's machine | Never in the repository, a workflow, an issue or a log. Not checked here: the two-factor setting of those accounts. |
| A user's token, client key or kubeconfig that kubik reads | the user's machine | kubik reads it from the file the user names, keeps it in memory and stores nothing ([security.md](security.md)). |

## Storing

- A secret is never committed. GitHub secret scanning and its push protection are on for the repository (checked 2026-12-20).
- A secret that a workflow needs would be a GitHub Actions secret, used by the one step that needs it, never put in a
  command line (it can be read from `/proc`), never printed, and never in a log: no `set -x` where it is in a variable.
- Test and fuzz inputs contain no real credential; a test that needs a token makes a fake one.

## Accessing

- Who can read or change a repository secret: the owner. The second maintainer (write access) cannot read it
  ([GOVERNANCE.md](../GOVERNANCE.md)).
- Third-party actions are pinned by commit hash and get the least `permissions`. No workflow uses a secret today, so a pull request
  cannot reach one.

## Rotating

- A secret is rotated at once when it may have been seen (a log, a leak, a lost machine, a change of the person who holds
  it), and the old one is revoked first. With no repository secret today, there is nothing on a schedule.
- When one is added, this page gets its rotation interval in the same pull request. Not run: a rotation (there is nothing
  to rotate yet).

## If one leaks

1. Revoke it at its issuer first, then make a new one.
2. Look for use in the logs of the runs and in the history of the repository.
3. Say what happened: a security advisory if users could be affected ([SECURITY.md](../SECURITY.md)).
