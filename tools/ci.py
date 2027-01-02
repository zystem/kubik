#!/usr/bin/env python3
"""Build kubik and run its tests, as CI does; the verdict comes from JUnit XML
files, read with an XML parser, and from the exit status of every program.

    python3 -I tools/ci.py [--install-nim DIR [--from-image]] [--unittest2 DIR]

--install-nim DIR  download Nim NIM_VERSION into DIR (checked against its
                   SHA-256 below) and use it; without it `nim` from PATH.
--from-image       with --install-nim: take the same Nim from NIM_IMAGE (the
                   mirror of the upstream image, by digest) with `docker`, not
                   from nim-lang.org. The files are the same (see NIM_BIN_SHA256).
--unittest2 DIR    a checkout of nim-unittest2 to build with; without it the
                   commit pinned below is fetched into build/deps/unittest2.

What runs:
  1. every tests/t_*.nim, built with warnings that are errors, run with
     --xml:build/<name>.xml (unittest2 writes the JUnit file);
  2. the prototype build/proto, built in release mode;
  3. the pty checks tests/smoke_proto.py and tests/check_colours.py against it;
  4. the program build/kubik (with kubeclient, bearssl_tls, bearssl and yyjson, fetched by commit)
     and its pty check tests/smoke_screen.py against a fake API server;
     this script writes their result as build/smoke.xml (one case each) and
     reads it back like the others.
A program fails when it does not build, exits with a status other than 0,
when its XML is missing or not well-formed, holds no test case, or a case
failed, had an error or was skipped. Exit status 0 only when all passed.
"""

import argparse
import hashlib
import os
import re
import shutil
import subprocess
import sys
import tarfile
import time
import urllib.request
import xml.etree.ElementTree as ET
from pathlib import Path

NIM_VERSION = "2.4.4"
NIM_SHA256 = "8b6b8f7c633d2dd90051dbf22ab3b7cbac24a59d33dcf9a6426dceac2ac4ecd2"
NIM_URL = f"https://nim-lang.org/download/nim-{NIM_VERSION}-linux_x64.tar.xz"
# The same Nim from the mirror of the upstream image (github.com/zystem/nim-alpine, `nim-upstream`), pinned by digest:
# /opt/nim of it holds the same 12070 entries (files, links, folders) as the archive above (compared 2026-12-30), so bin/nim has this SHA-256.
# The image is written once, in the `COPY --from=` line of .clusterfuzzlite/Dockerfile, where Renovate moves it;
# this file reads it from there. NIM_BIN_SHA256, NIM_VERSION and NIM_SHA256 are not moved by Renovate: after a new image
# the test in tools/test_nim_image.py and the check of bin/nim fail until they are changed by hand.
def _nim_image_of_the_dockerfile() -> str:
    text = (Path(__file__).resolve().parent.parent / ".clusterfuzzlite" / "Dockerfile").read_text()
    found = re.findall(r"^COPY --from=(ghcr\.io/zystem/nim-upstream:\S+@sha256:[0-9a-f]{64}) ", text, re.M)
    if len(found) != 1:
        sys.exit(f"ci: .clusterfuzzlite/Dockerfile must have exactly one `COPY --from=ghcr.io/zystem/nim-upstream:...@sha256:...` line, found {len(found)}")
    return found[0]


NIM_IMAGE = _nim_image_of_the_dockerfile()
NIM_BIN_SHA256 = "7ab3fff427a69ee144b3cd7070ede35e15b405ee86393e12acdb29d52ab2b78f"
UNITTEST2_REPO = "https://github.com/status-im/nim-unittest2"
UNITTEST2_COMMIT = "59ec288906efe3c2e422f1ab74d4f402a457069b"   # 0.3.2, as kubik.nimble requires
TEST_TIMEOUT = 600          # seconds per program

ROOT = Path(__file__).resolve().parent.parent
BUILD = ROOT / "build"

# Warnings that are errors: a change that adds one of them does not build.
# What the program itself needs (the same as `requires` of kubik.nimble and of kubeclient;
# commits, not tags; Renovate moves them, see renovate.json). (name, repository, commit, folder of the sources inside it)
DEPS = [
    ("kubeclient", "https://github.com/zystem/nim-kubeclient", "5716b00ce352f4cda8822f67afb7d8176385624a", "src"),
    ("bearssl_tls", "https://github.com/zystem/nim-bearssl-tls", "c14ee913f79a16e738d65ac401e2cb850a5fecd2", "src"),
    ("bearssl", "https://github.com/zystem/nim-bearssl", "9c3ca9501fa2e241b86783ca03bd5f90c1ed3302", ""),
    ("yyjson", "https://github.com/zystem/nim-yyjson", "6f5068894d17f8a3e4718f723007991ba9e1d143", "src"),
]
STRICT_WARNINGS = "Deprecated UnusedImport XIsNeverRead UnreachableCode ResultShadowed GcUnsafe".split()


def run(cmd, **kw):
    print("+", " ".join(str(c) for c in cmd), flush=True)
    subprocess.run(cmd, check=True, **kw)


def install_nim(dest: Path) -> Path:
    nim = dest / f"nim-{NIM_VERSION}" / "bin" / "nim"
    if nim.exists():
        return nim
    dest.mkdir(parents=True, exist_ok=True)
    archive = dest / f"nim-{NIM_VERSION}.tar.xz"
    print("+ download", NIM_URL, flush=True)
    req = urllib.request.Request(NIM_URL, headers={"User-Agent": "kubik-ci"})   # the site refuses Python's own
    with urllib.request.urlopen(req, timeout=120) as r, open(archive, "wb") as f:
        shutil.copyfileobj(r, f)
    digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    if digest != NIM_SHA256:
        sys.exit(f"ci: {NIM_URL}: SHA-256 {digest}, expected {NIM_SHA256}")
    with tarfile.open(archive) as t:
        t.extractall(dest, filter="data")
    archive.unlink()
    if not nim.exists():
        sys.exit(f"ci: {nim} not found in the archive")
    return nim


def install_nim_from_image(dest: Path, image: str = NIM_IMAGE, docker: str = "docker") -> Path:
    """The same Nim as install_nim, copied out of the pinned image (no download from nim-lang.org).
    The digest in `image` pins the files; bin/nim is checked against NIM_BIN_SHA256 as well."""
    nim = dest / f"nim-{NIM_VERSION}" / "bin" / "nim"
    if nim.exists():
        return nim
    dest.mkdir(parents=True, exist_ok=True)
    run([docker, "pull", "--quiet", "--platform", "linux/amd64", "--", image], stdout=sys.stderr)
    made = subprocess.run([docker, "create", "--platform", "linux/amd64", "--", image], check=True, capture_output=True, text=True)
    cid = made.stdout.strip()
    try:
        run([docker, "cp", "--", f"{cid}:/opt/nim", str(dest / f"nim-{NIM_VERSION}")])
    finally:
        subprocess.run([docker, "rm", "--", cid], capture_output=True)
    if not nim.exists():
        shutil.rmtree(dest / f"nim-{NIM_VERSION}", ignore_errors=True)
        sys.exit(f"ci: {nim} not found in {image}")
    digest = hashlib.sha256(nim.read_bytes()).hexdigest()
    if digest != NIM_BIN_SHA256:
        shutil.rmtree(dest / f"nim-{NIM_VERSION}", ignore_errors=True)
        sys.exit(f"ci: bin/nim of {image}: SHA-256 {digest}, expected {NIM_BIN_SHA256}")
    return nim


def update_submodules(dest: Path) -> None:
    """The C sources of BearSSL are a submodule of nim-bearssl; the commit it pins is fetched."""
    if (dest / ".gitmodules").exists():
        run(["git", "-C", dest, "submodule", "update", "--init", "--depth", "1"])


def fetch_git(dest: Path, repo: str, commit: str) -> Path:
    """A checkout of one commit (fetched by its hash, so a moved tag cannot change it)."""
    if (dest / ".git").exists():
        head = subprocess.run(["git", "-C", dest, "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
        if head == commit:
            update_submodules(dest)
            return dest
        shutil.rmtree(dest)
    dest.mkdir(parents=True)
    run(["git", "-C", dest, "init", "-q"])
    run(["git", "-C", dest, "fetch", "-q", "--depth", "1", repo, commit])
    run(["git", "-C", dest, "checkout", "-q", "FETCH_HEAD"])
    head = subprocess.run(["git", "-C", dest, "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
    if head != commit:
        sys.exit(f"ci: {repo}: got {head}, expected {commit}")
    update_submodules(dest)
    return dest


def fetch_unittest2(dest: Path) -> Path:
    return fetch_git(dest, UNITTEST2_REPO, UNITTEST2_COMMIT)


def check_xml(path: Path) -> list:
    """Problems found in one JUnit file; empty when it passed."""
    if not path.exists():
        return [f"{path.name} is missing"]
    try:
        root = ET.parse(path).getroot()
    except ET.ParseError as e:
        return [f"{path.name} is not well-formed: {e}"]
    cases = list(root.iter("testcase"))
    if not cases:
        return [f"{path.name} holds no test case"]
    problems = []
    for c in cases:
        for child in c:
            if child.tag in ("failure", "error", "skipped"):
                msg = (child.get("message") or child.text or "").strip().splitlines()
                problems.append(f"{c.get('name')}: {child.tag}: {msg[0] if msg else ''}")
    print(f"ci: {path.name}: {len(cases)} cases, {len(problems)} not passed", flush=True)
    return problems


def write_junit(path: Path, suite: str, results: list) -> None:
    """results: (name, seconds, problem or None)."""
    root = ET.Element("testsuite", name=suite, tests=str(len(results)),
                      failures=str(sum(1 for r in results if r[2])))
    for name, secs, problem in results:
        case = ET.SubElement(root, "testcase", name=name, time=f"{secs:.2f}")
        if problem:
            ET.SubElement(case, "failure", message=problem)
    ET.ElementTree(root).write(path, encoding="utf-8", xml_declaration=True)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--install-nim", type=Path)
    ap.add_argument("--from-image", action="store_true", help="with --install-nim: copy Nim out of NIM_IMAGE with docker")
    ap.add_argument("--unittest2", type=Path)
    a = ap.parse_args()

    BUILD.mkdir(exist_ok=True)
    if a.from_image and not a.install_nim:
        sys.exit("ci: --from-image needs --install-nim DIR")
    get_nim = install_nim_from_image if a.from_image else install_nim
    nim = str(get_nim(a.install_nim.resolve())) if a.install_nim else "nim"
    unittest2 = a.unittest2.resolve() if a.unittest2 else fetch_unittest2(BUILD / "deps" / "unittest2")
    strict = [f"--warningAsError:{n}:on" for n in STRICT_WARNINGS]
    # the packages the program needs, fetched by commit: the tests build with them too (yyjson reads the JSON)
    paths = []
    for name, repo, commit, src in DEPS:
        d = fetch_git(BUILD / "deps" / name, repo, commit)
        paths.append(f"--path:{d / src if src else d}")
    common = [nim, "c", "--hints:off", "--threads:on", "--mm:orc", f"--path:{ROOT / 'src'}", f"--path:{unittest2}", *strict, *paths]
    run([nim, "--version"])

    failed = {}
    tests = sorted((ROOT / "tests").glob("t_*.nim"))
    if not tests:
        sys.exit("ci: no tests/t_*.nim")
    for t in tests:
        name = t.stem
        exe = BUILD / name
        xml = BUILD / f"{name}.xml"
        xml.unlink(missing_ok=True)
        try:
            run(common + [f"--nimcache:{BUILD / 'nimcache' / name}", f"-o:{exe}", t], cwd=ROOT)
        except subprocess.CalledProcessError:
            failed[name] = ["build failed"]
            continue
        print("+", exe, f"--xml:{xml}", flush=True)
        try:
            status = subprocess.run([exe, f"--xml:{xml}"], cwd=ROOT, timeout=TEST_TIMEOUT).returncode
        except subprocess.TimeoutExpired:
            status = None
        problems = check_xml(xml)
        if status != 0:
            problems.insert(0, "timed out" if status is None else f"exit status {status}")
        if problems:
            failed[name] = problems

    # the prototype and its pty checks
    proto = BUILD / "proto"
    try:
        run([nim, "c", "--hints:off", "--warnings:on", "-d:release", "--mm:orc", f"--nimcache:{BUILD / 'nimcache' / 'proto'}",
             f"-o:{proto}", ROOT / "src" / "proto.nim"], cwd=ROOT)
    except subprocess.CalledProcessError:
        failed["proto"] = ["build failed"]
    else:
        results = []
        for script in ("smoke_proto.py", "check_colours.py"):
            started = time.time()
            print("+ python3 -I", f"tests/{script}", flush=True)
            try:
                status = subprocess.run([sys.executable, "-I", f"tests/{script}"], cwd=ROOT, timeout=TEST_TIMEOUT).returncode
                problem = None if status == 0 else f"exit status {status}"
            except subprocess.TimeoutExpired:
                problem = "timed out"
            results.append((script, time.time() - started, problem))
        xml = BUILD / "smoke.xml"
        xml.unlink(missing_ok=True)
        write_junit(xml, "pty checks", results)
        problems = check_xml(xml)
        if problems:
            failed["smoke"] = problems

    # the program itself, with kubeclient and the packages it needs, and its pty check
    program = BUILD / "kubik"
    try:
        run(common + [f"--nimcache:{BUILD / 'nimcache' / 'kubik'}", f"-o:{program}", ROOT / "src" / "kubik.nim"], cwd=ROOT)
    except subprocess.CalledProcessError:
        failed["kubik"] = ["build failed"]
    else:
        results = []
        started = time.time()
        print("+ python3 -I tests/smoke_screen.py", flush=True)
        try:
            status = subprocess.run([sys.executable, "-I", "tests/smoke_screen.py"], cwd=ROOT, timeout=TEST_TIMEOUT).returncode
            problem = None if status == 0 else f"exit status {status}"
        except subprocess.TimeoutExpired:
            problem = "timed out"
        results.append(("smoke_screen.py", time.time() - started, problem))
        xml = BUILD / "smoke_screen.xml"
        xml.unlink(missing_ok=True)
        write_junit(xml, "pty checks of kubik", results)
        problems = check_xml(xml)
        if problems:
            failed["smoke_screen"] = problems

    # the tests of our own tools: each program writes its own JUnit file
    for key, script in (("release_tools", "test_release.py"), ("style_tools", "test_style.py"), ("coverage_tools", "test_coverage.py"), ("nim_image_tools", "test_nim_image.py"), ("analyzer_deps_tools", "test_analyzer_deps.py")):
        xml = BUILD / f"{key}.xml"
        xml.unlink(missing_ok=True)
        print(f"+ python3 -I tools/{script}", flush=True)
        status = subprocess.run([sys.executable, "-I", f"tools/{script}", f"--xml={xml}"], cwd=ROOT, timeout=TEST_TIMEOUT).returncode
        problems = check_xml(xml)
        if status != 0:
            problems.insert(0, f"exit status {status}")
        if problems:
            failed[key] = problems

    # the code style: every .nim file is what nimpretty of the pinned Nim writes (tools/style.py)
    xml = BUILD / "style.xml"
    xml.unlink(missing_ok=True)
    nimpretty = str(Path(nim).parent / "nimpretty") if Path(nim).parent != Path(".") else (shutil.which("nimpretty") or "nimpretty")
    print("+ python3 -I tools/style.py", flush=True)
    status = subprocess.run([sys.executable, "-I", "tools/style.py", f"--nimpretty={nimpretty}", f"--xml={xml}"], cwd=ROOT, timeout=TEST_TIMEOUT).returncode
    problems = check_xml(xml)
    if status != 0:
        problems.insert(0, f"exit status {status}")
    if problems:
        failed["style"] = problems

    print()
    for name, problems in failed.items():
        for p in problems:
            print(f"ci: FAIL {name}: {p}")
    total = len(tests) + 8
    print(f"ci: {total - len(failed)} of {total} programs passed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
