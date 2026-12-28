#!/usr/bin/env python3
"""Build and run the fuzz targets of kubik (clang + libFuzzer, through C).

    python3 -I tools/fuzz.py --seconds N --corpus DIR --crashes DIR --cache DIR --junit FILE

The contract that every runner (CiNim, the pull request job; a Buildbot did before 2026-12-27) calls:
  --seconds N   in all; divided equally among the targets
  --corpus DIR  kept between runs; DIR/<target>/ is seeded from fuzz/corpus/<target>/ when
                empty, fuzzed in, and merged at the end (libFuzzer -merge=1)
  --crashes DIR DIR/<target>/ gets each failing input; those saved by earlier runs and the
                repository's corpus are replayed first
  --cache DIR   a folder that outlives the run but may be wiped at any time: the pinned packages
                (fetched before the fuzzing) and the compiler's cache go here and nowhere else
                (default build/); a wiped cache only makes the next run slower
  --junit FILE  one case for each target, with the properties seconds_requested,
                seconds_measured (timed around the fuzzer), execs, corpus_files
Exit 0 only when no target failed and each one measured at least 90 % of its seconds.
Before an AddressSanitizer run it stops when vm.mmap_rnd_bits is above 28. The network
is used before the fuzzing only, to fetch the pinned yyjson (and Nim with --install-nim).
Other options: --targets a,b, --build-only [--out DIR] (for ClusterFuzzLite),
--nim PATH | --install-nim DIR [--from-image], --install-only.
A target is fuzz/f_<name>.nim; its seed corpus is a part of the repository (every
finding is added there as a regression input). The log of each target is
build/fuzz/<target>.log. Nothing is switched off: AddressSanitizer,
UndefinedBehaviorSanitizer, leak detection and the runtime checks of Nim stay on.
"""

import argparse
import os
import importlib.util
import re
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
MIN_SHARE = 0.9            # a target must have measured this share of its seconds
INPUT_TIMEOUT = 10          # seconds for one input
CACHE = BUILD            # --cache: the pinned packages and the nimcache of each target
DEPS = ["yyjson"]     # what the targets import besides src/ (the JSON reader)


def targets():
    return sorted(p.stem for p in (ROOT / "fuzz").glob("f_*.nim"))


def build(name: str, nim: str) -> Path:
    exe = OUT / name
    cmd = [nim, "c", "--hints:off", "--cc:clang", "--noMain:on", "--mm:orc", "--threads:on",
           "-d:useMalloc", "-d:release", f"--path:{ROOT / 'src'}",
           f"--passC:-fsanitize=fuzzer-no-link,{SANITIZERS}", "--passC:-fno-sanitize-recover=all", "--passC:-g",
           f"--passL:-fsanitize=fuzzer,{SANITIZERS}",
           f"--nimcache:{CACHE / 'nimcache' / SANITIZERS / name}", f"-o:{exe}", str(ROOT / "fuzz" / f"{name}.nim")]
    for d in DEPS:
        cmd.insert(-1, f"--path:{CACHE / 'deps' / d / 'src'}")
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
            ci.fetch_git(CACHE / "deps" / name, repo, commit)


def install_nim(dest: Path, from_image: bool = False) -> str:
    """Nim as tools/ci.py installs it (the same version, checked against its SHA-256; or, with from_image, from the pinned image)."""
    ci = load_ci()
    return str((ci.install_nim_from_image if from_image else ci.install_nim)(dest.resolve()))


def export(name: str, exe: Path, out: Path) -> None:
    out.mkdir(parents=True, exist_ok=True)
    shutil.copy(exe, out / name)
    corpus = ROOT / "fuzz" / "corpus" / name
    with zipfile.ZipFile(out / f"{name}_seed_corpus.zip", "w") as z:
        for f in sorted(corpus.iterdir()) if corpus.is_dir() else []:
            z.write(f, f.name)


def libfuzzer_flags(crashes: Path) -> list[str]:
    return [f"-timeout={INPUT_TIMEOUT}", f"-rss_limit_mb={RSS_LIMIT_MB}", f"-artifact_prefix={crashes}/"]


def check_mmap_rnd_bits() -> None:
    """An ASan binary built with an old libasan crashes at start now and then when vm.mmap_rnd_bits is above 28."""
    if "address" not in SANITIZERS:
        return
    try:
        bits = int(Path("/proc/sys/vm/mmap_rnd_bits").read_text())
    except (OSError, ValueError) as e:
        print(f"fuzz: vm.mmap_rnd_bits could not be read here ({e.__class__.__name__}); not checked", file=sys.stderr)
        return
    if bits > 28:
        raise SystemExit(f"fuzz: vm.mmap_rnd_bits is {bits}, above 28: AddressSanitizer binaries crash at start; "
                         "the owner sets `sysctl vm.mmap_rnd_bits=28`")


def run_target(name: str, exe: Path, seconds: int, corpus_root: Path, crashes_root: Path) -> dict:
    """Replay the repository's corpus and the saved crashes, fuzz `seconds` in the kept corpus, merge it.
    Gives {ok, why, seconds_measured, execs, corpus_files}."""
    seed = ROOT / "fuzz" / "corpus" / name
    corpus = corpus_root / name
    crashes = crashes_root / name
    for d in (corpus, crashes):
        d.mkdir(parents=True, exist_ok=True)
    if not any(corpus.iterdir()) and seed.is_dir():
        for f in seed.iterdir():
            shutil.copy(f, corpus / f.name)
    flags = libfuzzer_flags(crashes)
    result = {"ok": False, "why": "", "seconds_measured": 0.0, "execs": 0, "corpus_files": 0}
    log = OUT / f"{name}.log"
    OUT.mkdir(parents=True, exist_ok=True)

    # 1. what is already known to matter: the repository's corpus and the crashes saved by earlier runs
    replay = [str(exe), "-runs=0", *flags, *[str(d) for d in (seed, crashes) if d.is_dir()]]
    print("+", " ".join(replay), flush=True)
    p = subprocess.run(replay, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    log.write_text("== replay ==\n" + p.stdout)
    if p.returncode != 0:
        result["why"] = f"replay failed, exit {p.returncode}; log: {log}"
        return result

    # 2. the run; its time is measured here, around the fuzzer, not taken from the deadline
    cmd = [str(exe), f"-max_total_time={seconds}", *flags, "-print_final_stats=1", str(corpus)]
    print("+", " ".join(cmd), flush=True)
    t0 = time.monotonic()
    p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    result["seconds_measured"] = time.monotonic() - t0
    with log.open("a") as f:
        f.write("== fuzz ==\n" + p.stdout)
    m = re.search(r"stat::number_of_executed_units:\s*(\d+)", p.stdout)
    result["execs"] = int(m.group(1)) if m else 0
    found = sorted(c.name for c in crashes.iterdir()) if crashes.is_dir() else []
    result["corpus_files"] = sum(1 for _ in corpus.iterdir())
    if p.returncode != 0:
        result["why"] = f"exit {p.returncode}; crash files: {found}; log: {log}"
        return result

    # 3. the kept corpus is merged so that it does not grow without end
    merged = corpus_root / f"{name}.merge"
    shutil.rmtree(merged, ignore_errors=True)
    merged.mkdir()
    merge = [str(exe), "-merge=1", *flags, str(merged), str(corpus)]
    print("+", " ".join(merge), flush=True)
    p = subprocess.run(merge, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    with log.open("a") as f:
        f.write("== merge ==\n" + p.stdout)
    if p.returncode != 0:
        shutil.rmtree(merged, ignore_errors=True)
        result["why"] = f"merge failed, exit {p.returncode}; the corpus is kept as it was; log: {log}"
        return result
    if any(merged.iterdir()):
        shutil.rmtree(corpus)
        merged.rename(corpus)
    else:
        shutil.rmtree(merged, ignore_errors=True)
    result["corpus_files"] = sum(1 for _ in corpus.iterdir())
    if result["seconds_measured"] < MIN_SHARE * seconds:
        result["why"] = (f"measured {result['seconds_measured']:.0f} s of {seconds} s requested "
                         f"(less than {MIN_SHARE:.0%}); log: {log}")
        return result
    result["ok"] = True
    return result


def write_junit(path: Path, cases: list, requested: int) -> None:
    suite = ET.Element("testsuite", name="fuzz", tests=str(len(cases)))
    failures = errors = 0
    for name, r, error in cases:
        case = ET.SubElement(suite, "testcase", classname="fuzz", name=name,
                             time=f"{(r or {}).get('seconds_measured', 0.0):.1f}")
        props = ET.SubElement(case, "properties")
        values = {"seconds_requested": requested, "seconds_measured": f"{(r or {}).get('seconds_measured', 0.0):.1f}",
                  "execs": (r or {}).get("execs", 0), "corpus_files": (r or {}).get("corpus_files", 0)}
        for k, v in values.items():
            ET.SubElement(props, "property", name=k, value=str(v))
        if error:
            ET.SubElement(case, "error", message=error)
            errors += 1
        elif not r["ok"]:
            ET.SubElement(case, "failure", message=r["why"])
            failures += 1
    suite.set("failures", str(failures))
    suite.set("errors", str(errors))
    root = ET.Element("testsuites")
    root.append(suite)
    path.parent.mkdir(parents=True, exist_ok=True)
    ET.ElementTree(root).write(path, encoding="utf-8", xml_declaration=True)


def main() -> int:
    ap = argparse.ArgumentParser(description="Contract: tools/fuzz.py --seconds N --corpus DIR --crashes DIR --junit FILE")
    ap.add_argument("--seconds", type=int, default=60, help="in all: divided among the targets")
    ap.add_argument("--corpus", type=Path, default=OUT / "corpus", help="kept between runs: DIR/<target>/, seeded from fuzz/corpus/ when empty, merged at the end")
    ap.add_argument("--crashes", type=Path, default=OUT / "crashes", help="DIR/<target>/: the crashes found, replayed first by the next run")
    ap.add_argument("--cache", type=Path, default=BUILD, help="kept between runs, may be wiped: pinned packages and compiler cache")
    ap.add_argument("--junit", type=Path, default=BUILD / "fuzz.xml")
    ap.add_argument("--targets", default="")
    ap.add_argument("--build-only", action="store_true")
    ap.add_argument("--nim", default="nim")
    ap.add_argument("--install-nim", type=Path)
    ap.add_argument("--from-image", action="store_true", help="with --install-nim: copy Nim out of the pinned image with docker, not from nim-lang.org")
    ap.add_argument("--out", type=Path)
    ap.add_argument("--install-only", action="store_true", help="install Nim (--install-nim), fetch the packages and stop")
    a = ap.parse_args()
    global CACHE
    CACHE = a.cache.resolve()
    if a.from_image and not a.install_nim:
        ap.error("--from-image needs --install-nim DIR")
    nim = install_nim(a.install_nim, a.from_image) if a.install_nim else a.nim
    fetch_deps()      # the only use of the network: the pinned yyjson, before the fuzzing
    if a.install_only:
        print(f"fuzz: Nim is {nim}")
        return 0
    check_mmap_rnd_bits()
    names = [n for n in a.targets.split(",") if n] or targets()
    per = max(1, a.seconds // len(names))
    cases, bad = [], 0
    for n in names:
        try:
            exe = build(n, nim)
            if a.out:
                export(n, exe, a.out)
        except subprocess.CalledProcessError:
            cases.append((n, None, "does not build"))
            bad += 1
            continue
        if a.build_only:
            continue
        r = run_target(n, exe, per, a.corpus.resolve(), a.crashes.resolve())
        cases.append((n, r, None))
        bad += 0 if r["ok"] else 1
        print(f"fuzz: {n}: {'ok' if r['ok'] else 'FAIL ' + r['why']} ({r['seconds_measured']:.0f} of {per} s, "
              f"{r['execs']} execs, {r['corpus_files']} corpus files)", flush=True)
    write_junit(a.junit, cases, per)
    if not a.build_only:
        print(f"fuzz: {len(names) - bad} of {len(names)} targets clean")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
