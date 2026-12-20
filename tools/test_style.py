#!/usr/bin/env python3
"""Tests of tools/style.py. Run: python3 -I tools/test_style.py [--xml FILE]

They use a stand-in for nimpretty (a script that removes trailing spaces), so they need no Nim; the real
nimpretty is run on the repository by tools/ci.py."""
import argparse
import importlib.util
import sys
import tempfile
import time
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("kubik_style", HERE / "style.py")
style = importlib.util.module_from_spec(spec)
spec.loader.exec_module(style)

FAKE = """#!{python}
import sys
out = [a for a in sys.argv[1:] if a.startswith("--out:")][0][6:]
src = sys.argv[-1]
text = open(src).read()
if "BROKEN" in text:
    sys.exit(3)
open(out, "w").write("".join(l.rstrip() + "\\n" for l in text.splitlines()))
"""


class Style(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        (self.root / "src" / "sub").mkdir(parents=True)
        (self.root / "tests").mkdir()
        self.fake = self.root / "fake-nimpretty"
        self.fake.write_text(FAKE.format(python=sys.executable))
        self.fake.chmod(0o755)

    def tearDown(self):
        self.tmp.cleanup()

    def put(self, name, text):
        (self.root / name).write_text(text)

    def test_formatted_files_pass_and_are_all_listed(self):
        self.put("src/a.nim", "let a = 1\n")
        self.put("src/sub/b.nim", "let b = 2\n")
        self.put("tests/t.nim", "let t = 3\n")
        self.put("src/notnim.txt", "x  \n")
        results = style.check(str(self.fake), self.root)
        self.assertEqual([(r[0], r[2]) for r in results],
                         [("src/a.nim", None), ("src/sub/b.nim", None), ("tests/t.nim", None)])

    def test_a_file_that_differs_fails_and_is_not_changed(self):
        self.put("src/a.nim", "let a = 1   \n")
        (name, _, problem), = style.check(str(self.fake), self.root)
        self.assertIn("not formatted", problem)
        self.assertIn("src/a.nim", problem)
        self.assertEqual((self.root / "src/a.nim").read_text(), "let a = 1   \n")

    def test_fix_rewrites_and_the_next_check_passes(self):
        self.put("src/a.nim", "let a = 1   \n")
        style.check(str(self.fake), self.root, fix=True)
        self.assertEqual((self.root / "src/a.nim").read_text(), "let a = 1\n")
        self.assertIsNone(style.check(str(self.fake), self.root)[0][2])

    def test_a_nimpretty_failure_is_a_failure_not_a_pass(self):
        self.put("src/a.nim", "BROKEN\n")
        (_, _, problem), = style.check(str(self.fake), self.root)
        self.assertIn("nimpretty failed", problem)

    def test_junit_has_one_case_per_file_and_the_failure(self):
        self.put("src/a.nim", "let a = 1\n")
        self.put("src/b.nim", "let b = 1  \n")
        xml = self.root / "r.xml"
        style.write_junit(xml, style.check(str(self.fake), self.root))
        suite = ET.parse(xml).getroot()
        self.assertEqual((suite.get("tests"), suite.get("failures")), ("2", "1"))
        cases = {c.get("name"): c for c in suite.iter("testcase")}
        self.assertIsNone(cases["src/a.nim"].find("failure"))
        self.assertIsNotNone(cases["src/b.nim"].find("failure"))


class Runner(unittest.TextTestResult):
    def __init__(self, *a, **kw):
        super().__init__(*a, **kw)
        self.cases = []
        self._t = 0.0

    def startTest(self, test):
        super().startTest(test)
        self._t = time.time()

    def addSuccess(self, test):
        super().addSuccess(test)
        self.cases.append((str(test), time.time() - self._t, None))

    def addFailure(self, test, err):
        super().addFailure(test, err)
        self.cases.append((str(test), time.time() - self._t, "failure"))

    def addError(self, test, err):
        super().addError(test, err)
        self.cases.append((str(test), time.time() - self._t, "error"))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--xml")
    a = ap.parse_args()
    suite = unittest.defaultTestLoader.loadTestsFromModule(sys.modules[__name__])
    result = unittest.TextTestRunner(resultclass=Runner, verbosity=1).run(suite)
    if a.xml:
        root = ET.Element("testsuite", name="style tool", tests=str(len(result.cases)),
                          failures=str(sum(1 for c in result.cases if c[2])))
        for name, secs, problem in result.cases:
            case = ET.SubElement(root, "testcase", name=name, time=f"{secs:.2f}")
            if problem:
                ET.SubElement(case, "failure", message=problem)
        ET.ElementTree(root).write(a.xml, encoding="utf-8", xml_declaration=True)
    return 0 if result.wasSuccessful() else 1


if __name__ == "__main__":
    sys.exit(main())
