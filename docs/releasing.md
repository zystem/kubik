# Releases

Kind: how-to (verify a release) and reference (how one is made). Written 2026-12-17.

## What a release holds

| File | What |
|---|---|
| `kubik-X.Y.Z-linux-amd64.tar.gz` | `kubik` (the program), `LICENSE`, `README.md`, in a folder of the same name |
| `kubik-X.Y.Z-linux-amd64.tar.gz.intoto.jsonl` | the signed provenance of the archive (a GitHub artifact attestation) |
| `SHA256SUMS` | the SHA-256 of the archive |

Linux on amd64 only, built on Ubuntu 24.04; the program needs glibc 2.34 or newer (checked on the build 2026-12-17: the
newest symbol it asks for is `GLIBC_2.34`). There is no image and no other platform yet ([roadmap](roadmap.md)).

## Check a download

You need the [GitHub CLI](https://cli.github.com/) (`gh`):

```bash
gh attestation verify kubik-0.1.0-linux-amd64.tar.gz --repo zystem/kubik
sha256sum --check SHA256SUMS
tar -xzf kubik-0.1.0-linux-amd64.tar.gz
kubik-0.1.0-linux-amd64/kubik --version
```

`kubik --version` prints `kubik 0.1.0 (commit <40 hex digits>)`; the commit is the one of the tag. A build that did not
come from a release says `commit unknown`.

The attestation says which workflow, which commit and which tag made the file. Without `gh`, the `.intoto.jsonl` file
is a Sigstore bundle that any tool that reads one can check.

**SLSA level:** the attestation alone is Build L2 (GitHub signs it, outside the steps of the job). It is **not** claimed
to be L3: the build runs in the repository's own workflow, not in a reusable workflow that its steps cannot change.

## How a release is made

1. The change of version: `version` in `kubik.nimble`, `Version` in `src/kubik.nim`, and a section `## X.Y.Z - date` in
   [CHANGELOG.md](../CHANGELOG.md), all in one pull request that is merged into `main`.
2. The maintainer pushes the tag `vX.Y.Z` on that commit.
3. [release.yml](../.github/workflows/release.yml) runs the checks of `ci.yml` and then `tools/release.py`:
   `check` (the tag is `vX.Y.Z`, it is on `main`, the versions and the changelog agree, the tree is clean: no changed and
   no untracked file), `same` (the program is built twice from nothing and both builds must give the same SHA-256),
   `build` (the archive and `SHA256SUMS`), the attestation, and `finish` (the checks of the sums and of the provenance;
   a failure stops the release). Then `gh release create` publishes the files with the notes from the changelog.

## Is the build repeatable?

Yes, on the same compilers: the same commit built twice by `tools/release.py same` gives the same program and the same
archive (run 2026-12-17 on Ubuntu 24.04 with Nim 2.4.0 and gcc 13.3.0). Two things are part of the input:

- **The directory.** The C code that Nim writes carries values that depend on the path of the sources, so the same source
  built in two directories gave two different programs (found 2026-12-17). The release is built from `git archive` of
  the commit in a fixed directory, `/tmp/kubik-release`, wherever the clone is.
- **The compilers.** The pinned Nim (`tools/ci.py`) and the gcc of the machine. The release notes name the gcc.

To repeat a build: `python3 -I tools/release.py build --out DIR --commit <sha> --install-nim <dir>`, then compare the
SHA-256 in `DIR/SHA256SUMS` with the release's.
Not run: a repeat on another machine than the one that built the release.
