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

Only the latest commit of `main`; there is no release yet.
