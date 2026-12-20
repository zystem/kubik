#!/usr/bin/env python3
"""Tests of tools/coverage.py (the merging and the counting, not the build). Run: python3 -I tools/test_coverage.py [--xml FILE]"""
import argparse
import importlib.util
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path

HERE = Path(__file__).resolve().parent


def load(name):
    spec = importlib.util.spec_from_file_location(name, HERE / (name + ".py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


coverage = load("coverage")
test_style = load("test_style")
ROOT = Path("/repo")


def doc(*files):
    return {"files": [{"file": f, "lines": [{"line_number": n, "count": c} for n, c in lines]} for f, lines in files]}


class Coverage(unittest.TestCase):
    def test_only_measured_files_are_kept(self):
        d = doc(("/repo/src/kubik/a.nim", [(1, 1)]), ("/repo/src/proto.nim", [(1, 1)]), ("/usr/lib/nim/system.nim", [(1, 1)]),
                ("/repo/src/kubik.nim", [(2, 0)]), ("/repo/tests/t_a.nim", [(1, 1)]))
        self.assertEqual(sorted(coverage.merge([d], ROOT)), ["src/kubik.nim", "src/kubik/a.nim"])

    def test_a_line_is_covered_when_any_run_ran_it(self):
        one = doc(("/repo/src/kubik/a.nim", [(1, 0), (2, 3), (3, 0)]))
        two = doc(("/repo/src/kubik/a.nim", [(1, 5), (2, 0), (4, 0)]))
        lines = coverage.merge([one, two], ROOT)["src/kubik/a.nim"]
        self.assertEqual(lines, {1: 5, 2: 3, 3: 0, 4: 0})        # a line with code in one run only still counts as a statement

    def test_summary_and_percent(self):
        lines = {"src/kubik/b.nim": {1: 1, 2: 0}, "src/kubik/a.nim": {1: 1, 2: 1, 3: 0, 4: 0}}
        rows, total = coverage.summarize(lines)
        self.assertEqual(rows, [("src/kubik/a.nim", 4, 2, [3, 4]), ("src/kubik/b.nim", 2, 1, [2])])
        self.assertEqual(total, (6, 3))
        self.assertEqual(coverage.percent(*reversed(total)), 50.0)
        self.assertEqual(coverage.percent(0, 0), 0.0)             # nothing measured is not 100 %

    def test_junit_fails_under_the_minimum(self):
        rows, total = coverage.summarize({"src/kubik/a.nim": {1: 1, 2: 0}})
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / "c.xml"
            coverage.write_junit(path, rows, total, 80)
            suite = ET.parse(path).getroot()
            self.assertEqual((suite.get("tests"), suite.get("failures")), ("2", "1"))
            coverage.write_junit(path, rows, total, 50)
            self.assertEqual(ET.parse(path).getroot().get("failures"), "0")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--xml")
    a = ap.parse_args()
    suite = unittest.defaultTestLoader.loadTestsFromModule(sys.modules[__name__])
    result = unittest.TextTestRunner(resultclass=test_style.Runner, verbosity=1).run(suite)
    if a.xml:
        root = ET.Element("testsuite", name="coverage tool", tests=str(len(result.cases)),
                          failures=str(sum(1 for c in result.cases if c[2])))
        for name, secs, problem in result.cases:
            case = ET.SubElement(root, "testcase", name=name, time=f"{secs:.2f}")
            if problem:
                ET.SubElement(case, "failure", message=problem)
        ET.ElementTree(root).write(a.xml, encoding="utf-8", xml_declaration=True)
    return 0 if result.wasSuccessful() else 1


if __name__ == "__main__":
    sys.exit(main())
