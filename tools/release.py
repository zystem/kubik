#!/usr/bin/env python3
"""Steps of the release workflow (.github/workflows/release.yml).

  check --tag vX.Y.Z [--notes FILE] [--branch origin/main]
      Fails unless the work tree is clean (no changed and no untracked file), the version
      of the tag equals `version` in kubik.nimble and `Version` in src/kubik.nim,
      CHANGELOG.md has a section "## X.Y.Z - <date>" with text, and the tag is on the
      branch. Writes that section to FILE (the release notes).
  build --out DIR [--commit SHA]
      Builds kubik from the commit (default HEAD) in a fixed directory, packs it into
      DIR/kubik-X.Y.Z-linux-amd64.tar.gz and writes DIR/SHA256SUMS.
  same [--commit SHA]
      Builds twice, from nothing each time, and fails unless both give the same
      SHA-256 for the program and for the archive.

  (build also writes DIR/kubik.spdx.json: an SPDX 2.3 list of what the program is built from, with the
   pins of tools/ci.py; it is listed in SHA256SUMS)

  finish --dist DIR --bundle FILE --repo OWNER/NAME --notes FILE
      Copies the attestation bundle next to the archive as <archive>.intoto.jsonl, checks
      SHA256SUMS with hashlib, runs `gh attestation verify` on the archive, and appends the
      list of tools and the way to verify to the notes FILE.

Why fixed directories: the C code that Nim writes carries values that depend on the
path of the sources and on the path where Nim itself is installed, so the same source
gives different programs when either path changes (found 2026-12-17 and 2026-12-19).
The build is done in WORK from `git archive` of the commit, with the pinned Nim that
this script installs in NIM_DIR (the nim of PATH is never used), so a clone anywhere
gives the same file. gcc is part of the input too: the workflow says which one it ran with.

Exit code 0 on success, 1 on a failed check or command. Needs git; python3 otherwise.
"""
import argparse
import gzip
import hashlib
import datetime
import json
import importlib.util
import io
import re
import shutil
import subprocess
import sys
import tarfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
WORK = Path("/tmp/kubik-release")        # fixed: see the docstring
NIM_DIR = Path("/tmp/kubik-release-nim")  # the pinned Nim of tools/ci.py is installed here, always
TAG = re.compile(r"^v(\d+\.\d+\.\d+)$")
TARGET = "linux-amd64"


def fail(message):
    print("release: " + message, file=sys.stderr)
    return 1


def load_ci():
    """tools/ci.py (the pinned Nim, the pinned packages) as a module; `python3 -I` does not put tools/ on the path."""
    spec = importlib.util.spec_from_file_location("kubik_ci", ROOT / "tools" / "ci.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def nimble_version(text):
    m = re.search(r'^version\s*=\s*"([^"]+)"', text, re.M)
    return m.group(1) if m else None


def source_version(text):
    m = re.search(r'^\s*Version\s*=\s*"([^"]+)"', text, re.M)
    return m.group(1) if m else None


def changelog_section(text, version):
    """The lines under "## <version> - ..." up to the next "## ", stripped; "" when absent."""
    lines, on = [], False
    for line in text.splitlines():
        if line.startswith("## "):
            on = line == "## " + version or line.startswith("## %s " % version)
            continue
        if on:
            lines.append(line)
    return "\n".join(lines).strip()


def git(root, *args):
    return subprocess.run(["git", "-C", str(root), *args], capture_output=True, text=True)


def check(root, tag, notes, branch):
    m = TAG.match(tag)
    if not m:
        return fail("the tag %r is not vX.Y.Z" % tag)
    version = m.group(1)
    errors = []
    dirty = git(root, "status", "--porcelain", "--untracked-files=all")
    if dirty.returncode != 0:
        errors.append("git status failed: " + dirty.stderr.strip())
    elif dirty.stdout.strip():
        errors.append("the work tree is not clean:\n" + dirty.stdout.rstrip())
    nim = nimble_version((root / "kubik.nimble").read_text())
    if nim != version:
        errors.append("kubik.nimble has version %s, the tag %s" % (nim, tag))
    src = source_version((root / "src" / "kubik.nim").read_text())
    if src != version:
        errors.append("src/kubik.nim has Version %s, the tag %s" % (src, tag))
    changelog = root / "CHANGELOG.md"
    section = changelog_section(changelog.read_text(), version) if changelog.is_file() else ""
    if not section:
        errors.append('CHANGELOG.md has no section "## %s - <date>" with text' % version)
    if branch:
        r = git(root, "merge-base", "--is-ancestor", tag + "^{commit}", branch)
        if r.returncode != 0:
            errors.append("%s is not on %s" % (tag, branch))
    for e in errors:
        fail(e)
    if errors:
        return 1
    if notes:
        Path(notes).write_text(section + "\n")
    print("release: %s: tree clean, versions %s, changelog and branch ok" % (tag, version))
    return 0


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def make_archive(dest, name, files, mtime):
    """A .tar.gz that depends only on the names, the contents and `mtime`: sorted entries,
    owner 0, fixed modes, no gzip timestamp. files: {name in the archive: (path, mode)}."""
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w", format=tarfile.PAX_FORMAT) as tar:
        for member in sorted(files):
            path, mode = files[member]
            data = Path(path).read_bytes()
            info = tarfile.TarInfo(f"{name}/{member}")
            info.size, info.mode, info.mtime = len(data), mode, mtime
            info.uid = info.gid = 0
            info.uname = info.gname = ""
            tar.addfile(info, io.BytesIO(data))
    with open(dest, "wb") as raw:
        with gzip.GzipFile(filename="", mode="wb", fileobj=raw, mtime=0, compresslevel=9) as gz:
            gz.write(buf.getvalue())


def build_once(commit, out):
    """Build the commit in WORK from nothing; give (program, archive, version)."""
    ci = load_ci()
    nim = str(ci.install_nim(NIM_DIR))   # downloaded, SHA-256 checked, never the nim of PATH
    if WORK.exists():
        shutil.rmtree(WORK)
    src = WORK / "src"
    src.mkdir(parents=True)
    tar = subprocess.run(["git", "-C", str(ROOT), "archive", "--format=tar", commit], capture_output=True)
    if tar.returncode != 0:
        raise RuntimeError("git archive: " + tar.stderr.decode(errors="replace"))
    with tarfile.open(fileobj=io.BytesIO(tar.stdout)) as t:
        t.extractall(src, filter="data")
    version = nimble_version((src / "kubik.nimble").read_text())
    if not version or version != source_version((src / "src" / "kubik.nim").read_text()):
        raise RuntimeError("the version of kubik.nimble and of src/kubik.nim differ")
    paths = []
    for name, repo, sha, sub in ci.DEPS:
        d = ci.fetch_git(WORK / "deps" / name, repo, sha)
        paths.append(f"--path:{d / sub if sub else d}")
    strict = [f"--warningAsError:{n}:on" for n in ci.STRICT_WARNINGS]
    program = WORK / "kubik"
    ci.run([nim, "c", "--hints:off", "--threads:on", "--mm:orc", "-d:release", "-d:strip", f"-d:Commit={commit}",
            f"--path:{src / 'src'}", *strict, *paths, f"--nimcache:{WORK / 'nimcache'}", f"-o:{program}",
            src / "src" / "kubik.nim"], cwd=src)
    r = subprocess.run([str(program), "--version"], capture_output=True, text=True)   # Nim's quit writes to stderr
    said = (r.stdout + r.stderr).strip()
    want = f"kubik {version} (commit {commit})"
    if said != want:
        raise RuntimeError(f"`kubik --version` says {said!r}, expected {want!r}")
    epoch = int(git(ROOT, "log", "-1", "--format=%ct", commit).stdout.strip())
    name = f"kubik-{version}-{TARGET}"
    out.mkdir(parents=True, exist_ok=True)
    archive = out / f"{name}.tar.gz"
    make_archive(archive, name, {"kubik": (program, 0o755), "LICENSE": (src / "LICENSE", 0o644),
                                 "README.md": (src / "README.md", 0o644)}, epoch)
    sbom = out / SBOM_NAME
    sbom.write_text(json.dumps(sbom_for(ci, version, commit, epoch), indent=2, sort_keys=True) + "\n")
    return program, archive, version


SPDX_PREDICATE = "https://spdx.dev/Document/v2.3"
SBOM_NAME = "kubik.spdx.json"


def spdx_id(name):
    return "SPDXRef-" + re.sub(r"[^A-Za-z0-9.-]", "-", name)


def make_sbom(version, commit, epoch, deps, nim_version, nim_sha256, nim_url, test_deps):
    """An SPDX 2.3 document (a dict) for the release: kubik, the packages it is built from (commit pins),
    the compiler that builds it, and the packages of the tests. Only what tools/ci.py pins: no licence
    is claimed for a package (NOASSERTION), because none was looked up. The same input gives the same
    document: the creation time is the time of the commit. deps and test_deps: (name, repo, commit)."""
    created = datetime.datetime.fromtimestamp(epoch, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    top = spdx_id("kubik")
    packages = [{
        "SPDXID": top, "name": "kubik", "versionInfo": version,
        "downloadLocation": f"git+https://github.com/zystem/kubik@{commit}",
        "filesAnalyzed": False, "licenseConcluded": "MIT", "licenseDeclared": "MIT",
        "copyrightText": "NOASSERTION", "supplier": "NOASSERTION",
    }]
    relationships = [{"spdxElementId": "SPDXRef-DOCUMENT", "relationshipType": "DESCRIBES", "relatedSpdxElement": top}]

    def add(name, version_info, location, kind, checksum=None):
        ref = spdx_id(name)
        pkg = {"SPDXID": ref, "name": name, "versionInfo": version_info, "downloadLocation": location,
               "filesAnalyzed": False, "licenseConcluded": "NOASSERTION", "licenseDeclared": "NOASSERTION",
               "copyrightText": "NOASSERTION", "supplier": "NOASSERTION"}
        if checksum:
            pkg["checksums"] = [{"algorithm": "SHA256", "checksumValue": checksum}]
        packages.append(pkg)
        relationships.append({"spdxElementId": ref, "relationshipType": kind, "relatedSpdxElement": top})

    for name, repo, sha in deps:
        add(name, sha, f"git+{repo}@{sha}", "DEPENDENCY_OF")
    add("nim", nim_version, nim_url, "BUILD_TOOL_OF", nim_sha256)
    for name, repo, sha in test_deps:
        add(name, sha, f"git+{repo}@{sha}", "TEST_DEPENDENCY_OF")
    return {
        "spdxVersion": "SPDX-2.3", "dataLicense": "CC0-1.0", "SPDXID": "SPDXRef-DOCUMENT",
        "name": f"kubik-{version}",
        "documentNamespace": f"https://github.com/zystem/kubik/releases/sbom/{version}/{commit}",
        "creationInfo": {"created": created, "creators": ["Tool: kubik tools/release.py"]},
        "packages": packages, "relationships": relationships,
    }


def sbom_for(ci, version, commit, epoch):
    deps = [(name, repo, sha) for name, repo, sha, _ in ci.DEPS]
    return make_sbom(version, commit, epoch, deps, ci.NIM_VERSION, ci.NIM_SHA256, ci.NIM_URL,
                     [("unittest2", ci.UNITTEST2_REPO, ci.UNITTEST2_COMMIT)])


def archives(dist):
    found = sorted(Path(dist).glob("kubik-*.tar.gz"))
    if len(found) != 1:
        raise RuntimeError(f"expected one kubik-*.tar.gz in {dist}, found {len(found)}")
    return found[0]


def check_sums(dist):
    """SHA256SUMS lines "<hex>  <name>" against the files; the problems found."""
    problems = []
    lines = (Path(dist) / "SHA256SUMS").read_text().splitlines()
    if not lines:
        problems.append("SHA256SUMS is empty")
    for line in lines:
        m = re.fullmatch(r"([0-9a-f]{64})  ([^/\\]+)", line)
        if not m:
            problems.append(f"SHA256SUMS: bad line {line!r}")
        elif not (Path(dist) / m.group(2)).is_file() or sha256(Path(dist) / m.group(2)) != m.group(1):
            problems.append(f"SHA256SUMS: {m.group(2)} does not match")
    return problems


def cmd_finish(a):
    ci = load_ci()
    dist = Path(a.dist).resolve()
    archive = archives(dist)
    shutil.copyfile(a.bundle, f"{archive}.intoto.jsonl")
    problems = check_sums(dist)
    for p in problems:
        fail(p)
    if problems:
        return 1
    subprocess.run(["gh", "attestation", "verify", str(archive), "--repo", a.repo], check=True)
    subprocess.run(["gh", "attestation", "verify", str(archive), "--repo", a.repo, "--predicate-type", SPDX_PREDICATE], check=True)
    gcc = subprocess.run(["gcc", "--version"], capture_output=True, text=True).stdout.splitlines()
    with open(a.notes, "a") as f:
        f.write(f"\n## Files\n\nBuilt on `ubuntu-24.04` with Nim {ci.NIM_VERSION} and {gcc[0] if gcc else 'gcc (unknown)'}.\n"
                f"Verify: `gh attestation verify {archive.name} --repo {a.repo}`, see docs/releasing.md. The SBOM is {SBOM_NAME}.\n")
    print(f"release: {archive.name}: sums, bundle and provenance ok")
    return 0


def resolve(commit):
    r = git(ROOT, "rev-parse", "--verify", commit + "^{commit}")
    if r.returncode != 0:
        raise RuntimeError(f"no commit {commit!r}")
    return r.stdout.strip()


def cmd_build(a):
    commit = resolve(a.commit)
    out = Path(a.out).resolve()
    program, archive, _ = build_once(commit, out)
    (out / "SHA256SUMS").write_text(f"{sha256(archive)}  {archive.name}\n{sha256(out / SBOM_NAME)}  {SBOM_NAME}\n")
    print(f"release: commit {commit}\nrelease: program {sha256(program)}\nrelease: {sha256(archive)}  {archive.name}\nrelease: {sha256(out / SBOM_NAME)}  {SBOM_NAME}")
    return 0


def cmd_same(a):
    commit = resolve(a.commit)
    seen = []
    scratch = WORK.parent / "kubik-release-same"
    for n in (1, 2):
        program, archive, _ = build_once(commit, scratch / str(n))
        seen.append((sha256(program), sha256(archive), sha256(scratch / str(n) / SBOM_NAME)))
        print(f"release: build {n}: program {seen[-1][0]}, archive {seen[-1][1]}, sbom {seen[-1][2]}")
    shutil.rmtree(scratch, ignore_errors=True)
    if seen[0] != seen[1]:
        return fail("two builds of the same commit differ")
    print("release: two builds of the same commit are the same file")
    return 0


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    c = sub.add_parser("check")
    c.add_argument("--tag", required=True)
    c.add_argument("--notes")
    c.add_argument("--branch", default="origin/main")
    b = sub.add_parser("build")
    b.add_argument("--out", required=True)
    s = sub.add_parser("same")
    for p in (b, s):
        p.add_argument("--commit", default="HEAD")
    f = sub.add_parser("finish")
    f.add_argument("--dist", required=True)
    f.add_argument("--bundle", required=True)
    f.add_argument("--repo", required=True)
    f.add_argument("--notes", required=True)
    a = ap.parse_args(argv)
    try:
        if a.cmd == "check":
            return check(ROOT, a.tag, a.notes, a.branch)
        if a.cmd == "finish":
            return cmd_finish(a)
        return cmd_build(a) if a.cmd == "build" else cmd_same(a)
    except (RuntimeError, subprocess.CalledProcessError) as e:
        return fail(str(e))


if __name__ == "__main__":
    sys.exit(main())
