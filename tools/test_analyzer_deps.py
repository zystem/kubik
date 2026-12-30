#!/usr/bin/env python3
"""Tests of tools/analyzer_deps.py. Run: python3 -I tools/test_analyzer_deps.py [--xml FILE]

They fetch from a small git repository made in a temporary folder, so they need no network."""
import argparse
import importlib.util
import subprocess
import sys
import tempfile
import time
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("kubik_analyzer_deps", HERE / "analyzer_deps.py")
deps = importlib.util.module_from_spec(spec)
spec.loader.exec_module(deps)
CI = deps.load_ci()


def git(*args, cwd):
    subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid", *args], cwd=cwd, check=True,
                   capture_output=True)


class AnalyzerDeps(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.repo = self.root / "repo"
        (self.repo / "src").mkdir(parents=True)
        (self.repo / "src" / "lib.nim").write_text("proc f*() = discard\n")
        (self.repo / "top.nim").write_text("proc g*() = discard\n")
        git("init", "-q", cwd=self.repo)
        git("add", ".", cwd=self.repo)
        git("commit", "-q", "-m", "x", cwd=self.repo)
        self.commit = subprocess.run(["git", "rev-parse", "HEAD"], cwd=self.repo, capture_output=True, text=True,
                                     check=True).stdout.strip()

    def tearDown(self):
        self.tmp.cleanup()

    def test_the_src_folder_or_the_whole_package_is_the_folder_to_search(self):
        out = self.root / "out"
        out.mkdir()
        names = deps.fetch_all(CI, [("withsrc", str(self.repo), self.commit, "src"),
                                    ("whole", str(self.repo), self.commit, "")], out)
        self.assertEqual(names, ["withsrc", "whole"])
        self.assertTrue((out / "withsrc" / "lib.nim").is_file())
        self.assertFalse((out / "withsrc" / "top.nim").exists())
        self.assertTrue((out / "whole" / "top.nim").is_file())
        self.assertTrue((out / "whole" / "src" / "lib.nim").is_file())
        self.assertFalse((out / "whole" / ".git").exists())

    def test_a_wrong_commit_is_refused(self):
        out = self.root / "out"
        out.mkdir()
        with self.assertRaises(BaseException):
            deps.fetch_all(CI, [("p", str(self.repo), "0" * 40, "src")], out)

    def test_every_pin_of_ci_py_gets_a_folder_name(self):
        names = [d[0] for d in CI.DEPS]
        self.assertEqual(len(names), len(set(names)))
        self.assertEqual(sorted(names), ["bearssl", "bearssl_tls", "kubeclient", "yyjson"])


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
        root = ET.Element("testsuite", name="analyzer deps", tests=str(len(result.cases)),
                          failures=str(sum(1 for c in result.cases if c[2])))
        for name, secs, problem in result.cases:
            case = ET.SubElement(root, "testcase", name=name, time=f"{secs:.2f}")
            if problem:
                ET.SubElement(case, "failure", message=problem)
        ET.ElementTree(root).write(a.xml, encoding="utf-8", xml_declaration=True)
    return 0 if result.wasSuccessful() else 1


if __name__ == "__main__":
    sys.exit(main())
