#!/usr/bin/env python3
"""Tests of tools/release.py. Run: python3 -I tools/test_release.py [--xml FILE]

With --xml the result is written as JUnit XML (one case per test), which tools/ci.py reads."""
import argparse
import gzip
import importlib.util
import io
import subprocess
import sys
import tarfile
import tempfile
import time
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("kubik_release", HERE / "release.py")
release = importlib.util.module_from_spec(spec)
spec.loader.exec_module(release)

CHANGELOG = """# Changelog

## 0.2.0 - 2026-02-01

Second.

## 0.1.0 - 2026-01-01

First release.
More text.

## 0.0.9
"""


def make_repo(root, nimble="0.1.0", source="0.1.0", changelog=CHANGELOG):
    root.mkdir(parents=True, exist_ok=True)
    (root / "src").mkdir(exist_ok=True)
    (root / "kubik.nimble").write_text(f'version       = "{nimble}"\n')
    (root / "src" / "kubik.nim").write_text(f'const\n  Version = "{source}"\n')
    (root / "CHANGELOG.md").write_text(changelog)
    for args in (["init", "-q", "-b", "main"], ["add", "-A"],
                 ["-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-q", "-m", "x"],
                 ["tag", "v0.1.0"]):
        subprocess.run(["git", "-C", str(root), *args], check=True)


class Parsing(unittest.TestCase):
    def test_versions(self):
        self.assertEqual(release.nimble_version('# P\nversion       = "1.2.3"\n'), "1.2.3")
        self.assertIsNone(release.nimble_version("nothing"))
        self.assertEqual(release.source_version('const\n  Version = "1.2.3"\n  Commit = "x"\n'), "1.2.3")
        self.assertIsNone(release.source_version('const NotVersion = "1"'))

    def test_changelog_section(self):
        self.assertEqual(release.changelog_section(CHANGELOG, "0.1.0"), "First release.\nMore text.")
        self.assertEqual(release.changelog_section(CHANGELOG, "0.2.0"), "Second.")
        self.assertEqual(release.changelog_section(CHANGELOG, "0.0.9"), "")        # heading without text
        self.assertEqual(release.changelog_section(CHANGELOG, "0.1"), "")          # not a prefix match
        self.assertEqual(release.changelog_section(CHANGELOG, "9.9.9"), "")


class Archive(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        (self.dir / "a").write_bytes(b"program")
        (self.dir / "b").write_bytes(b"licence")

    def tearDown(self):
        self.tmp.cleanup()

    def pack(self, name, files, mtime=1000):
        dest = self.dir / name
        release.make_archive(dest, "kubik-1", files, mtime)
        return dest

    def test_same_input_same_bytes_whatever_the_file_times(self):
        files = {"kubik": (self.dir / "a", 0o755), "LICENSE": (self.dir / "b", 0o644)}
        one = self.pack("1.tgz", files).read_bytes()
        time.sleep(1.1)
        (self.dir / "a").touch()
        two = self.pack("2.tgz", {"LICENSE": files["LICENSE"], "kubik": files["kubik"]}).read_bytes()   # other order
        self.assertEqual(one, two)
        self.assertNotEqual(one, self.pack("3.tgz", files, mtime=2000).read_bytes())

    def test_contents_modes_and_owner(self):
        path = self.pack("1.tgz", {"kubik": (self.dir / "a", 0o755), "LICENSE": (self.dir / "b", 0o644)})
        with tarfile.open(path) as tar:
            members = {m.name: m for m in tar.getmembers()}
            self.assertEqual(sorted(members), ["kubik-1/LICENSE", "kubik-1/kubik"])
            self.assertEqual(members["kubik-1/kubik"].mode, 0o755)
            self.assertEqual((members["kubik-1/kubik"].uid, members["kubik-1/kubik"].gid), (0, 0))
            self.assertEqual(tar.extractfile("kubik-1/kubik").read(), b"program")
        raw = path.read_bytes()
        self.assertEqual(raw[4:8], b"\0\0\0\0")        # the gzip timestamp is zero
        self.assertEqual(gzip.decompress(raw)[:1] != b"", True)


class Sums(unittest.TestCase):
    def test_sums(self):
        with tempfile.TemporaryDirectory() as d:
            d = Path(d)
            (d / "kubik-1.tar.gz").write_bytes(b"x")
            good = release.sha256(d / "kubik-1.tar.gz")
            (d / "SHA256SUMS").write_text(f"{good}  kubik-1.tar.gz\n")
            self.assertEqual(release.check_sums(d), [])
            self.assertEqual(release.archives(d), d / "kubik-1.tar.gz")
            (d / "SHA256SUMS").write_text(f"{'0' * 64}  kubik-1.tar.gz\n")
            self.assertIn("does not match", release.check_sums(d)[0])
            (d / "SHA256SUMS").write_text(f"{good}  ../kubik-1.tar.gz\n")
            self.assertIn("bad line", release.check_sums(d)[0])
            (d / "SHA256SUMS").write_text("")
            self.assertEqual(release.check_sums(d), ["SHA256SUMS is empty"])
            (d / "kubik-2.tar.gz").write_bytes(b"y")
            with self.assertRaises(RuntimeError):
                release.archives(d)


class Check(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name) / "repo"
        self.notes = Path(self.tmp.name) / "notes.md"

    def tearDown(self):
        self.tmp.cleanup()

    def run_check(self, tag="v0.1.0", branch="main"):
        err = io.StringIO()
        old, sys.stderr = sys.stderr, err
        try:
            status = release.check(self.root, tag, str(self.notes), branch)
        finally:
            sys.stderr = old
        return status, err.getvalue()

    def test_good(self):
        make_repo(self.root)
        status, err = self.run_check()
        self.assertEqual((status, err), (0, ""))
        self.assertEqual(self.notes.read_text(), "First release.\nMore text.\n")

    def test_bad_tag_name(self):
        make_repo(self.root)
        self.assertEqual(self.run_check("0.1.0")[0], 1)
        self.assertEqual(self.run_check("v0.1")[0], 1)

    def test_versions_must_match_the_tag(self):
        make_repo(self.root, nimble="0.1.1")
        status, err = self.run_check()
        self.assertEqual(status, 1)
        self.assertIn("kubik.nimble has version 0.1.1", err)

    def test_source_version_must_match(self):
        make_repo(self.root, source="0.0.9")
        status, err = self.run_check()
        self.assertEqual(status, 1)
        self.assertIn("src/kubik.nim has Version 0.0.9", err)

    def test_changelog_needs_a_section(self):
        make_repo(self.root, changelog="# Changelog\n\n## 0.0.9 - x\n\ntext\n")
        status, err = self.run_check()
        self.assertEqual(status, 1)
        self.assertIn("CHANGELOG.md has no section", err)

    def test_dirty_tree_and_untracked_file_fail(self):
        make_repo(self.root)
        (self.root / "dist").mkdir()
        (self.root / "dist" / "x").write_text("x")
        status, err = self.run_check()
        self.assertEqual(status, 1)
        self.assertIn("not clean", err)
        self.assertIn("dist/x", err)

    def test_tag_must_be_on_the_branch(self):
        make_repo(self.root)
        subprocess.run(["git", "-C", str(self.root), "checkout", "-q", "-b", "other"], check=True)
        subprocess.run(["git", "-C", str(self.root), "-c", "user.name=t", "-c", "user.email=t@example.invalid",
                        "commit", "-q", "--allow-empty", "-m", "y"], check=True)
        subprocess.run(["git", "-C", str(self.root), "tag", "v0.1.1"], check=True)
        (self.root / "kubik.nimble").write_text('version = "0.1.1"\n')     # would also fail on versions; the branch error must show
        status, err = self.run_check("v0.1.1", branch="main")
        self.assertEqual(status, 1)
        self.assertIn("is not on main", err)


class Runner(unittest.TextTestResult):
    def __init__(self, *a, **kw):
        super().__init__(*a, **kw)
        self.cases = []
        self._t = 0.0

    def startTest(self, test):
        super().startTest(test)
        self._t = time.time()

    def _add(self, test, problem):
        self.cases.append((str(test), time.time() - self._t, problem))

    def addSuccess(self, test):
        super().addSuccess(test)
        self._add(test, None)

    def addFailure(self, test, err):
        super().addFailure(test, err)
        self._add(test, "failure")

    def addError(self, test, err):
        super().addError(test, err)
        self._add(test, "error")

    def addSkip(self, test, reason):
        super().addSkip(test, reason)
        self._add(test, "skipped: " + reason)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--xml")
    a = ap.parse_args()
    suite = unittest.defaultTestLoader.loadTestsFromModule(sys.modules[__name__])
    runner = unittest.TextTestRunner(resultclass=Runner, verbosity=1)
    result = runner.run(suite)
    if a.xml:
        root = ET.Element("testsuite", name="release tools", tests=str(len(result.cases)),
                          failures=str(sum(1 for c in result.cases if c[2])))
        for name, secs, problem in result.cases:
            case = ET.SubElement(root, "testcase", name=name, time=f"{secs:.2f}")
            if problem:
                ET.SubElement(case, "failure", message=problem)
        ET.ElementTree(root).write(a.xml, encoding="utf-8", xml_declaration=True)
    return 0 if result.wasSuccessful() else 1


if __name__ == "__main__":
    sys.exit(main())
