#!/usr/bin/env python3
"""Build and run the fuzz targets of kubik (clang + libFuzzer, through C).

    python3 -I tools/fuzz.py [--seconds N] [--targets a,b] [--build-only]
                             [--nim PATH | --install-nim DIR] [--out DIR]

A target is fuzz/f_<name>.nim; its seed corpus is fuzz/corpus/f_<name>/ and is
a part of the repository (every finding is added there as a regression input).
The run replays the corpus and then fuzzes for --seconds (default 60) in a copy
of the corpus in build/fuzz/work/, so the repository's files stay as they are;
what the fuzzer found new goes to build/fuzz/new/<target>/ (a CI artifact), and
a crash to build/fuzz/crashes/<target>/. The verdict is written as JUnit XML to
build/fuzz.xml, one case for each target, and read back from the exit status
of the fuzzer: a crash, a leak, a timeout or an out-of-memory is a failure.
--out DIR copies each built target to DIR together with its seed corpus as
<target>_seed_corpus.zip: the layout ClusterFuzzLite (and OSS-Fuzz) expects of the
output of .clusterfuzzlite/build.sh.
Nothing is switched off: AddressSanitizer, UndefinedBehaviorSanitizer, leak
detection and the runtime checks of Nim stay on.
"""

import argparse
import os
import importlib.util
import shutil
import subprocess
import sys
import time
import zipfile
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BUILD = ROOT / "build"
OUT = BUILD / "fuzz"
# ClusterFuzzLite sets SANITIZER (address or undefined) and its build check refuses an
# address build that also has UBSan, so there the build has just that one; by hand: both.
SANITIZERS = os.environ.get("SANITIZER") or "address,undefined"
if SANITIZERS not in ("address", "undefined", "address,undefined"):
    raise SystemExit(f"fuzz: SANITIZER={SANITIZERS!r} is not address or undefined")
RSS_LIMIT_MB = 2048
INPUT_TIMEOUT = 10          # seconds for one input
DEPS = ["yyjson"]     # what the targets import besides src/ (the JSON reader)


def targets():
    return sorted(p.stem for p in (ROOT / "fuzz").glob("f_*.nim"))


def build(name: str, nim: str) -> Path:
    exe = OUT / name
    cmd = [nim, "c", "--hints:off", "--cc:clang", "--noMain:on", "--mm:orc", "--threads:on",
           "-d:useMalloc", "-d:release", f"--path:{ROOT / 'src'}",
           f"--passC:-fsanitize=fuzzer-no-link,{SANITIZERS}", "--passC:-fno-sanitize-recover=all", "--passC:-g",
           f"--passL:-fsanitize=fuzzer,{SANITIZERS}",
           f"--nimcache:{BUILD / 'nimcache' / name}", f"-o:{exe}", str(ROOT / "fuzz" / f"{name}.nim")]
    for d in DEPS:
        cmd.insert(-1, f"--path:{BUILD / 'deps' / d / 'src'}")
    print("+", " ".join(cmd), flush=True)
    OUT.mkdir(parents=True, exist_ok=True)
    subprocess.run(cmd, check=True)
    return exe


def load_ci():
    spec = importlib.util.spec_from_file_location("kubik_ci", ROOT / "tools" / "ci.py")
    ci = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(ci)
    return ci


def fetch_deps() -> None:
    """The packages the targets import (by the commit tools/ci.py pins)."""
    ci = load_ci()
    for name, repo, commit, _ in ci.DEPS:
        if name in DEPS:
            ci.fetch_git(BUILD / "deps" / name, repo, commit)


def install_nim(dest: Path) -> str:
    """Nim as tools/ci.py installs it (the same version, checked against its SHA-256)."""
    return str(load_ci().install_nim(dest.resolve()))


def export(name: str, exe: Path, out: Path) -> None:
    out.mkdir(parents=True, exist_ok=True)
    shutil.copy(exe, out / name)
    corpus = ROOT / "fuzz" / "corpus" / name
    with zipfile.ZipFile(out / f"{name}_seed_corpus.zip", "w") as z:
        for f in sorted(corpus.iterdir()) if corpus.is_dir() else []:
            z.write(f, f.name)


def run_target(name: str, exe: Path, seconds: int) -> tuple[bool, str, float]:
    corpus = ROOT / "fuzz" / "corpus" / name
    work = OUT / "work" / name
    new = OUT / "new" / name
    crashes = OUT / "crashes" / name
    for d in (work, new, crashes):
        shutil.rmtree(d, ignore_errors=True)
        d.mkdir(parents=True)
    if corpus.is_dir():
        for f in corpus.iterdir():
            shutil.copy(f, work / f.name)
    cmd = [str(exe), f"-max_total_time={seconds}", f"-timeout={INPUT_TIMEOUT}",
           f"-rss_limit_mb={RSS_LIMIT_MB}", f"-artifact_prefix={crashes}/", "-print_final_stats=1",
           str(work)]
    print("+", " ".join(cmd), flush=True)
    t0 = time.time()
    p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    took = time.time() - t0
    log = OUT / f"{name}.log"
    log.write_text(p.stdout)
    # what is new in the work folder is the finding of the run for the artifact
    known = {f.name for f in corpus.iterdir()} if corpus.is_dir() else set()
    for f in work.iterdir():
        if f.name not in known:
            shutil.copy(f, new / f.name)
    found = sorted(c.name for c in crashes.iterdir())
    if p.returncode != 0 or found:
        return False, f"exit {p.returncode}; crash files: {found}; log: {log}", took
    return True, "", took


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--seconds", type=int, default=60)
    ap.add_argument("--targets", default="")
    ap.add_argument("--build-only", action="store_true")
    ap.add_argument("--nim", default="nim")
    ap.add_argument("--install-nim", type=Path)
    ap.add_argument("--out", type=Path)
    ap.add_argument("--install-only", action="store_true", help="install Nim (--install-nim), fetch the packages and stop")
    a = ap.parse_args()
    nim = install_nim(a.install_nim) if a.install_nim else a.nim
    fetch_deps()
    if a.install_only:
        print(f"fuzz: Nim is {nim}")
        return 0
    names = [n for n in a.targets.split(",") if n] or targets()
    suite = ET.Element("testsuite", name="fuzz")
    failed = 0
    for n in names:
        case = ET.SubElement(suite, "testcase", classname="fuzz", name=n)
        try:
            exe = build(n, nim)
            if a.out:
                export(n, exe, a.out)
        except subprocess.CalledProcessError:
            ET.SubElement(case, "error", message="does not build")
            failed += 1
            continue
        if a.build_only:
            continue
        ok, why, took = run_target(n, exe, a.seconds)
        case.set("time", f"{took:.1f}")
        if not ok:
            ET.SubElement(case, "failure", message=why)
            failed += 1
        print(f"fuzz: {n}: {'ok' if ok else 'FAIL ' + why} ({took:.0f} s)", flush=True)
    suite.set("tests", str(len(names)))
    suite.set("failures", str(failed))
    BUILD.mkdir(exist_ok=True)
    root = ET.Element("testsuites")
    root.append(suite)
    ET.ElementTree(root).write(BUILD / "fuzz.xml", encoding="utf-8", xml_declaration=True)
    if not a.build_only:
        print(f"fuzz: {len(names) - failed} of {len(names)} targets clean")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
