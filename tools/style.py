#!/usr/bin/env python3
"""The code style check: every .nim file of src/ and tests/ must be what `nimpretty` writes.

  python3 -I tools/style.py [--nimpretty PATH] [--fix] [--xml FILE]

nimpretty is the formatter that comes with Nim; the pinned Nim of tools/ci.py is the one whose output counts
(another version may format differently). The options are fixed here, so that a run on any machine gives the
same answer: indent 2, longest line 160. Without --fix nothing is changed: a file that differs is a failure,
and the first lines of the difference are printed. With --fix the files are rewritten.
--xml writes one JUnit test case for each file.

Exit code 0 when every file is formatted, 1 otherwise (and when nimpretty cannot be run).
"""
import argparse
import difflib
import shutil
import subprocess
import sys
import tempfile
import time
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
OPTIONS = ["--indent:2", "--maxLineLen:160"]
FOLDERS = ["src", "tests"]


def files(root):
    return sorted(p for f in FOLDERS for p in (root / f).rglob("*.nim"))


def formatted(nimpretty, path, scratch):
    """What nimpretty writes for the file, or raise RuntimeError."""
    out = Path(scratch) / "out.nim"
    r = subprocess.run([nimpretty, *OPTIONS, f"--out:{out}", str(path)], capture_output=True, text=True)
    if r.returncode != 0 or not out.is_file():
        raise RuntimeError(f"nimpretty failed on {path}: {(r.stdout + r.stderr).strip()}")
    return out.read_text(encoding="utf-8")


def check(nimpretty, root, fix=False):
    """[(relative name, seconds, problem or None)] for every file."""
    results = []
    with tempfile.TemporaryDirectory() as scratch:
        for path in files(root):
            started = time.time()
            name = str(path.relative_to(root))
            problem = None
            try:
                want = formatted(nimpretty, path, scratch)
                have = path.read_text(encoding="utf-8")
                if want != have:
                    if fix:
                        path.write_text(want, encoding="utf-8")
                    else:
                        diff = list(difflib.unified_diff(have.splitlines(), want.splitlines(), name, "nimpretty", lineterm="", n=0))
                        problem = f"{name} is not formatted ({len(diff)} lines of difference):\n" + "\n".join(diff[:12])
            except RuntimeError as e:
                problem = str(e)
            results.append((name, time.time() - started, problem))
    return results


def write_junit(path, results):
    failures = sum(1 for r in results if r[2])
    suite = ET.Element("testsuite", name="code style", tests=str(len(results)), failures=str(failures))
    for name, secs, problem in results:
        case = ET.SubElement(suite, "testcase", name=name, time=f"{secs:.2f}")
        if problem:
            ET.SubElement(case, "failure", message=problem.splitlines()[0]).text = problem
    ET.ElementTree(suite).write(path, encoding="utf-8", xml_declaration=True)


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--nimpretty", help="path of nimpretty (default: the one of PATH)")
    ap.add_argument("--fix", action="store_true", help="rewrite the files that differ")
    ap.add_argument("--xml", help="write the result as JUnit XML")
    a = ap.parse_args(argv)
    nimpretty = a.nimpretty or shutil.which("nimpretty")
    if not nimpretty or not Path(nimpretty).is_file():
        print("style: nimpretty not found (it comes with Nim; use --nimpretty PATH)", file=sys.stderr)
        return 1
    results = check(nimpretty, ROOT, a.fix)
    if a.xml:
        write_junit(a.xml, results)
    bad = [r for r in results if r[2]]
    for _, _, problem in bad:
        print("style: " + problem, file=sys.stderr)
    print(f"style: {len(results) - len(bad)} of {len(results)} files {'formatted' if not a.fix else 'checked and fixed'}")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
