# Releases

Kind: how-to (verify a release) and reference (how one is made). Written 2026-12-17.

## What a release holds

| File | What |
|---|---|
| `kubik-X.Y.Z-linux-amd64.tar.gz` | `kubik` (the program), `LICENSE`, `README.md`, in a folder of the same name |
| `kubik-X.Y.Z-linux-amd64.tar.gz.intoto.jsonl` | the signed provenance of the archive (a GitHub artifact attestation) |
| `kubik.spdx.json` | the SBOM (SPDX 2.3): kubik, the packages it is built from (each by commit), the Nim that builds it (with the SHA-256 of its archive), the test package. No licence is stated for the packages: none was looked up. It has an attestation too |
| `SHA256SUMS` | the SHA-256 of the archive and of the SBOM |

The SBOM and its attestation are made from 0.1.2 on; 0.1.0 and 0.1.1 have none. The tag `v0.1.2` is signed with the
maintainer's SSH key (see [SECURITY.md](../SECURITY.md)); the two earlier tags are not.

Checked 2026-12-21 on the files downloaded from the release 0.1.2: `sha256sum --check SHA256SUMS` was `OK` for the archive
and the SBOM; `gh attestation verify` of the archive exited 0, and so did the same command with
`--predicate-type https://spdx.dev/Document/v2.3` (the SBOM); `kubik --version` printed
`kubik 0.1.2 (commit 1c67b0fdc6e4cfc60efb855a4f44bf7495deb975)`; the SBOM has 7 packages. Before the tag, two builds of that
commit on the maintainer's machine gave the same program, archive and SBOM, and the SHA-256 of the archive and of the SBOM
from the runner are the same as that machine's (`28bd35af…`, `c0ca232d…`). Not run: a build with another gcc.

## Check a download

You need the [GitHub CLI](https://cli.github.com/) (`gh`):

```bash
gh attestation verify kubik-0.1.0-linux-amd64.tar.gz --repo zystem/kubik
sha256sum --check SHA256SUMS
gh attestation verify kubik-X.Y.Z-linux-amd64.tar.gz --repo zystem/kubik --predicate-type https://spdx.dev/Document/v2.3   # the SBOM, from 0.1.2
tar -xzf kubik-0.1.0-linux-amd64.tar.gz
kubik-0.1.0-linux-amd64/kubik --version
```

Run on 2026-12-19 for 0.1.0 (downloaded from the release): `gh attestation verify` exited 0 (it printed nothing when its
output was not a terminal; with `--format json` the signer is
`https://github.com/zystem/kubik/.github/workflows/release.yml@refs/tags/v0.1.0`, the commit
`c0f1a303469177dc47b6bcbb946547a598ba0324`, a GitHub-hosted runner); `sha256sum --check` printed `OK` for the archive;
`kubik --version` printed `kubik 0.1.0 (commit c0f1a303469177dc47b6bcbb946547a598ba0324)`.

`kubik --version` prints `kubik 0.1.0 (commit <40 hex digits>)`; the commit is the one of the tag. A build that did not
come from a release says `commit unknown`.

The attestation says which workflow, which commit and which tag made the file. Without `gh`, the `.intoto.jsonl` file
is a Sigstore bundle that any tool that reads one can check.

**SLSA level:** the attestation alone is Build L2 (GitHub signs it, outside the steps of the job). It is **not** claimed
to be L3: the build runs in the repository's own workflow, not in a reusable workflow that its steps cannot change.

## How a release is made

1. The change of version: `version` in `kubik.nimble`, `Version` in `src/kubik.nim`, and a section `## X.Y.Z - date` in
   [CHANGELOG.md](../CHANGELOG.md), all in one pull request that is merged into `main`.
2. Before the tag, by hand: the maintainer looks at the advisories of the pins in `tools/ci.py` and of Nim, and stops
   if a finding of the first row of [vulnerability-policy.md](vulnerability-policy.md) is open. No tool does this yet.
3. The maintainer pushes the tag `vX.Y.Z` on that commit.
4. [release.yml](../.github/workflows/release.yml) runs the checks of `ci.yml` and then `tools/release.py`:
   `check` (the tag is `vX.Y.Z`, it is on `main`, the versions and the changelog agree, the tree is clean: no changed and
   no untracked file), `same` (the program is built twice from nothing and both builds must give the same SHA-256),
   `build` (the archive and `SHA256SUMS`), the attestation, and `finish` (the checks of the sums and of the provenance;
   a failure stops the release). Then `gh release create` publishes the files with the notes from the changelog.

## Is the build repeatable?

From the next release on, yes on the same gcc: `tools/release.py same` builds the commit twice from nothing and both
builds must give the same SHA-256 (run 2026-12-19 on Ubuntu 24.04 with gcc 13.3.0: the same program and the same archive).
Three things are part of the input:

- **The directory of the sources.** The C code that Nim writes carries values that depend on the path, so the same source
  built in two directories gave two different programs (found 2026-12-17). The release is built from `git archive` of
  the commit in a fixed directory, `/tmp/kubik-release`, wherever the clone is.
- **The directory of Nim.** The same holds for the path where Nim is installed (found 2026-12-19). `tools/release.py` always
  installs the Nim pinned in `tools/ci.py` (SHA-256 checked) in `/tmp/kubik-release-nim` and never uses the `nim` of `PATH`.
- **gcc.** The one of the machine; the release notes name the one the workflow ran with.

To repeat a build: `python3 -I tools/release.py build --out DIR --commit <tag>`, then compare the SHA-256 in
`DIR/SHA256SUMS` with the release's.

**Version 0.1.0 cannot be repeated this way.** It was built before the Nim directory was fixed (the workflow installed Nim
in the runner's temporary folder), and a build of the same commit on the maintainer's machine gave a different program
(checked 2026-12-19: the archive of the release has SHA-256 `4f96a73f…`, the local rebuild `f157cba4…`; 338 bytes of the
program differ, in the places where the paths of the build show). Its provenance is valid: it says which workflow and
commit built it.

**Version 0.1.1 is repeatable.** Checked 2026-12-20 on the maintainer's machine, which is not the runner: `python3 -I tools/release.py build --out DIR --commit v0.1.1` gave the archive `kubik-0.1.1-linux-amd64.tar.gz` with SHA-256 `ffa1e68dca6bc2b34268f6dd991525884a1605c38343c939399efe1de5c1c9b4`, the same as the release's `SHA256SUMS`. Not run: a repeat on a machine with another gcc, or on another day of a changed `ubuntu-24.04` image (the release notes name the gcc of the run).
