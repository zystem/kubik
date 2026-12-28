# Security policy

## Report a vulnerability

Use GitHub's private report: <https://github.com/zystem/kubik/security/advisories/new>.
Please do not open a public issue for a vulnerability. This is a one-person project:
expect a first answer within a week.

## What counts

Kubik reads the cluster's API with the credentials of the user who runs it, and with
`--evict` it can evict one pod after a confirmation. A fault that lets an answer of the
API (or of a metrics source) crash it, hang it, or make it do something the user did
not confirm is in scope. The parsers of those answers are fuzzed (see
[docs/fuzzing.md](docs/fuzzing.md)).

## Supported versions

Written 2026-12-20, for the releases 0.1.0, 0.1.1 and 0.1.2 (before 1.0.0 anything may change between minor versions).

- **Scope.** The newest release and the commit of `main` get security fixes. A fix is published as a new release of the
  line (for example 0.1.2), never as a patch of an older release.
- **Duration.** An older release stops receiving security updates the day the next release is published; there is no
  fixed time, because there is one maintainer and no schedule of releases. The Releases page shows which one is newest.
- **What to do.** Move to the newest release; the changes since your version are in [CHANGELOG.md](CHANGELOG.md).

## Verifying a release

The release tags are signed with a maintainer's SSH key (`git tag -s`) from `v0.1.2`; `v0.1.0` and `v0.1.1` are not
signed. The public keys are in [docs/allowed_signers](docs/allowed_signers) (ed25519): the owner's, fingerprint
`SHA256:lW4afK66UsIcTD4xXiwz2vutEsLvEYqYk+pTx+MuPHo` (also in the owner's GitHub account as a signing key, so GitHub
shows the tag as verified), and the second maintainer's, fingerprint `SHA256:CJ6sDaGpNVxXxgfEprcfe2dzmDGtEaJmmhc2vsnVSgU`,
added 2026-12-28 so that she can sign a release when the owner cannot. **Not run:** no tag has been signed with the second key yet, so
`git tag -v` has not been tried with it; the first tag she signs is checked before anyone relies on it. To check it yourself:

```bash
git clone https://github.com/zystem/kubik && cd kubik
git -c gpg.ssh.allowedSignersFile=docs/allowed_signers tag -v v0.1.2
```

It prints `Good "git" signature for * with ED25519 key SHA256:lW4afK66UsIcTD4xXiwz2vutEsLvEYqYk+pTx+MuPHo` (run on
2026-12-21). The files of a release are checked as in [docs/releasing.md](docs/releasing.md).
