#!/usr/bin/env python3
"""Statement coverage of the Nim sources by the unit tests (tests/t_*.nim).

  python3 -I tools/coverage.py [--install-nim DIR] --out DIR [--min PERCENT] [--xml FILE]

Each test program is built with `--lineDir:on --passC:--coverage --passL:--coverage` (the C code that Nim writes
then carries `#line` marks of the Nim files), run, and read with `gcov --json-format`. A line of a Nim file counts as
covered when any test program ran it, and as a statement when gcc made code for it in any of them. So the number is
"lines with code that were run", measured on the C that Nim writes: a line that Nim turns into no C is not counted, and
branches are not measured (the branches of generated C are not the branches of the Nim code).

Measured: the files of src/kubik/ (the library the tests call) and src/kubik.nim (the main program, started by
tests/smoke_screen.py, which runs the instrumented build through the variable KUBIK_PROGRAM; a run that ends by a signal
writes no coverage data, so that file may read lower than it is). Not measured: src/proto.nim (the prototype).

Writes OUT/coverage.json (per file: statements, covered, percent, lines not run) and, with --xml, a JUnit file with one
case per file and one for the total (a failure when the total is under --min). Exit 0 when the total is at least --min.
The programs are built with the pinned Nim and the pinned packages of tools/ci.py (fetched into build/deps when absent);
without --install-nim the `nim` of PATH is used.
"""
import argparse
import importlib.util
import json
import os
import subprocess
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MEASURED = ("src/kubik/", "src/kubik.nim")


def load_ci():
    """tools/ci.py as a module (the pinned Nim and packages); `python3 -I` does not put tools/ on the path."""
    spec = importlib.util.spec_from_file_location("kubik_ci", ROOT / "tools" / "ci.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def merge(documents, root, measured=MEASURED):
    """{relative file: {line: count}} from gcov JSON documents (dicts), for the files under `measured` only.
    A line seen in several documents keeps the largest count; a line is present when any document has code for it."""
    lines = {}
    for doc in documents:
        for f in doc.get("files", []):
            path = Path(f["file"])
            try:
                rel = str(path.resolve().relative_to(root))
            except ValueError:
                continue
            if not rel.startswith(tuple(measured)):
                continue
            target = lines.setdefault(rel, {})
            for ln in f.get("lines", []):
                n = ln["line_number"]
                target[n] = max(target.get(n, 0), ln["count"])
    return lines


def summarize(lines):
    """[(file, statements, covered, [lines not run])] sorted by file, and the total as (statements, covered)."""
    rows, total, hit = [], 0, 0
    for rel in sorted(lines):
        counts = lines[rel]
        missed = sorted(n for n, c in counts.items() if c == 0)
        rows.append((rel, len(counts), len(counts) - len(missed), missed))
        total += len(counts)
        hit += len(counts) - len(missed)
    return rows, (total, hit)


def percent(hit, total):
    return 100.0 * hit / total if total else 0.0


def gcov_documents(gcda_dir):
    docs = []
    for gcda in sorted(Path(gcda_dir).glob("*.gcda")):
        r = subprocess.run(["gcov", "--json-format", "--stdout", str(gcda)], capture_output=True, cwd=gcda_dir)
        if r.returncode != 0:
            raise RuntimeError(f"gcov failed on {gcda}: {r.stderr.decode(errors='replace').strip()}")
        for chunk in r.stdout.splitlines():
            if chunk.strip():
                docs.append(json.loads(chunk))
    return docs


def run_tests(nim, unittest2, packages, out):
    """Build and run every tests/t_*.nim with coverage; return the folders that hold the .gcda files."""
    folders = []
    for t in sorted((ROOT / "tests").glob("t_*.nim")):
        cache = out / "nimcache" / t.stem
        exe = out / t.stem
        cmd = [nim, "c", "--hints:off", "--threads:on", "--mm:orc", "--lineDir:on", "--passC:--coverage", "--passL:--coverage",
               f"--path:{ROOT / 'src'}", f"--path:{unittest2}", *[f"--path:{p}" for p in packages],
               f"--nimcache:{cache}", f"-o:{exe}", str(t)]
        print("+", " ".join(cmd), flush=True)
        subprocess.run(cmd, check=True, cwd=ROOT)
        print("+", exe, flush=True)
        subprocess.run([str(exe)], check=True, cwd=ROOT)
        folders.append(cache)
    cache = out / "nimcache" / "kubik"
    exe = out / "kubik"
    cmd = [nim, "c", "--hints:off", "--threads:on", "--mm:orc", "--lineDir:on", "--passC:--coverage", "--passL:--coverage",
           f"--path:{ROOT / 'src'}", *[f"--path:{p}" for p in packages], f"--nimcache:{cache}", f"-o:{exe}", str(ROOT / "src" / "kubik.nim")]
    print("+", " ".join(cmd), flush=True)
    subprocess.run(cmd, check=True, cwd=ROOT)
    print("+ KUBIK_PROGRAM=%s python3 -I tests/smoke_screen.py" % exe, flush=True)
    subprocess.run([sys.executable, "-I", "tests/smoke_screen.py"], check=True, cwd=ROOT, env={**os.environ, "KUBIK_PROGRAM": str(exe)})
    folders.append(cache)
    return folders


def write_junit(path, rows, total, minimum):
    suite = ET.Element("testsuite", name="coverage", tests=str(len(rows) + 1), failures="0")
    for rel, n, hit, _missed in rows:
        case = ET.SubElement(suite, "testcase", name=rel)
        ET.SubElement(case, "system-out").text = f"{hit} of {n} statements run ({percent(hit, n):.1f} %)"
    p = percent(total[1], total[0])
    case = ET.SubElement(suite, "testcase", name=f"total of {', '.join(MEASURED)} (at least {minimum:g} %)")
    case.set("time", "0")
    if p < minimum:
        ET.SubElement(case, "failure", message=f"{p:.1f} % is under {minimum:g} %")
        suite.set("failures", "1")
    ET.ElementTree(suite).write(path, encoding="utf-8", xml_declaration=True)


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--install-nim", type=Path, help="download the pinned Nim into DIR (as tools/ci.py does)")
    ap.add_argument("--from-image", action="store_true", help="with --install-nim: copy Nim out of the pinned image with docker (tools/ci.py)")
    ap.add_argument("--out", type=Path, required=True)
    ap.add_argument("--min", type=float, default=0.0)
    ap.add_argument("--xml")
    a = ap.parse_args(argv)
    a.out.mkdir(parents=True, exist_ok=True)
    ci = load_ci()
    if a.from_image and not a.install_nim:
        ap.error("--from-image needs --install-nim DIR")
    get_nim = ci.install_nim_from_image if a.from_image else ci.install_nim
    nim = str(get_nim(a.install_nim.resolve())) if a.install_nim else "nim"
    unittest2 = ci.fetch_unittest2(ci.BUILD / "deps" / "unittest2")
    packages = []
    for name, repo, commit, src in ci.DEPS:
        d = ci.fetch_git(ci.BUILD / "deps" / name, repo, commit)
        packages.append(d / src if src else d)
    docs = []
    for folder in run_tests(nim, unittest2, packages, a.out.resolve()):
        docs.extend(gcov_documents(folder))
    rows, total = summarize(merge(docs, ROOT))
    if not rows:
        print("coverage: no measured line found", file=sys.stderr)
        return 1
    for rel, n, hit, _ in rows:
        print(f"coverage: {rel}: {hit} of {n} ({percent(hit, n):.1f} %)")
    p = percent(total[1], total[0])
    print(f"coverage: total of {', '.join(MEASURED)}: {total[1]} of {total[0]} statements ({p:.1f} %)")
    (a.out / "coverage.json").write_text(json.dumps(
        {"measured": list(MEASURED), "statements": total[0], "covered": total[1], "percent": round(p, 2),
         "files": [{"file": r, "statements": n, "covered": h, "percent": round(percent(h, n), 2), "not_run": m} for r, n, h, m in rows]},
        indent=2) + "\n")
    if a.xml:
        write_junit(a.xml, rows, total, a.min)
    if p < a.min:
        print(f"coverage: {p:.1f} % is under the minimum {a.min:g} %", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
