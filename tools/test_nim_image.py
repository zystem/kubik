#!/usr/bin/env python3
"""Tests of tools/ci.py install_nim_from_image and of its pins. Run: python3 -I tools/test_nim_image.py [--xml FILE]

They use a stand-in for `docker` (a Python script that logs its calls and copies a prepared folder), so they need
neither Docker nor the network; the real image is used by the CI jobs (`--from-image`)."""
import argparse
import hashlib
import importlib.util
import re
import sys
import tempfile
import time
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("kubik_ci", HERE / "ci.py")
ci = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ci)

FAKE = """#!{python}
import pathlib, shutil, sys
root = pathlib.Path({root!r})
args = sys.argv[1:]
with open(root / "calls.log", "a") as f:
    f.write(" ".join(args) + "\\n")
if args[0] == "create":
    print("cid1")
elif args[0] == "cp":
    src = root / "image-opt-nim"
    if src.exists():
        shutil.copytree(src, args[-1], symlinks=True)
    else:
        sys.exit(1)
"""


class NimImage(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.docker = self.root / "fake-docker"
        self.docker.write_text(FAKE.format(python=sys.executable, root=str(self.root)))
        self.docker.chmod(0o755)
        self.dest = self.root / "nim"
        self.saved = ci.NIM_BIN_SHA256

    def tearDown(self):
        ci.NIM_BIN_SHA256 = self.saved
        self.tmp.cleanup()

    def image_with(self, content: bytes):
        (self.root / "image-opt-nim" / "bin").mkdir(parents=True)
        (self.root / "image-opt-nim" / "bin" / "nim").write_bytes(content)

    def calls(self):
        return (self.root / "calls.log").read_text().splitlines()

    def test_the_nim_of_the_image_is_copied_and_the_container_removed(self):
        self.image_with(b"the compiler")
        ci.NIM_BIN_SHA256 = hashlib.sha256(b"the compiler").hexdigest()
        nim = ci.install_nim_from_image(self.dest, "img@sha256:x", str(self.docker))
        self.assertEqual(nim, self.dest / f"nim-{ci.NIM_VERSION}" / "bin" / "nim")
        self.assertEqual([c.split()[0] for c in self.calls()], ["pull", "create", "cp", "rm"])
        self.assertEqual(self.calls()[-1], "rm -- cid1")

    def test_a_second_call_does_not_use_docker_again(self):
        self.image_with(b"the compiler")
        ci.NIM_BIN_SHA256 = hashlib.sha256(b"the compiler").hexdigest()
        ci.install_nim_from_image(self.dest, "img@sha256:x", str(self.docker))
        ci.install_nim_from_image(self.dest, "img@sha256:x", str(self.docker))
        self.assertEqual(len(self.calls()), 4)

    def test_a_different_compiler_is_refused_and_removed(self):
        self.image_with(b"another compiler")
        ci.NIM_BIN_SHA256 = hashlib.sha256(b"the compiler").hexdigest()
        with self.assertRaises(SystemExit) as e:
            ci.install_nim_from_image(self.dest, "img@sha256:x", str(self.docker))
        self.assertIn("SHA-256", str(e.exception))
        self.assertFalse((self.dest / f"nim-{ci.NIM_VERSION}").exists())
        self.assertEqual(self.calls()[-1], "rm -- cid1")

    def test_an_image_without_nim_fails_and_the_container_is_still_removed(self):
        with self.assertRaises(Exception):
            ci.install_nim_from_image(self.dest, "img@sha256:x", str(self.docker))
        self.assertEqual(self.calls()[-1], "rm -- cid1")

    def test_the_pinned_image_is_by_digest(self):
        self.assertRegex(ci.NIM_IMAGE, r"@sha256:[0-9a-f]{64}$")
        self.assertRegex(ci.NIM_BIN_SHA256, r"^[0-9a-f]{64}$")

    def test_the_image_is_the_one_of_the_dockerfile_and_has_the_version_of_nim_version(self):
        dockerfile = (Path(ci.__file__).resolve().parent.parent / ".clusterfuzzlite" / "Dockerfile").read_text()
        self.assertEqual(dockerfile.count(ci.NIM_IMAGE), 1)
        # A new image from Renovate must come with a new NIM_VERSION, NIM_SHA256 and NIM_BIN_SHA256 (by hand).
        self.assertEqual(ci.NIM_IMAGE.split(":")[1].split("@")[0], ci.NIM_VERSION)

    def test_the_unittest2_of_the_tests_is_the_version_kubik_nimble_requires(self):
        # The comment after UNITTEST2_COMMIT names its version; Renovate moves it with `requires "unittest2 == X"` (renovate.json).
        root = Path(ci.__file__).resolve().parent.parent
        nimble = (root / "kubik.nimble").read_text()
        required = re.search(r'requires "unittest2 == (\d+\.\d+\.\d+)"', nimble).group(1)
        line = [l for l in (root / "tools" / "ci.py").read_text().splitlines() if l.startswith("UNITTEST2_COMMIT")]
        self.assertEqual(len(line), 1)
        self.assertIn(f'# {required}, as kubik.nimble requires', line[0])
        self.assertRegex(ci.UNITTEST2_COMMIT, r"^[0-9a-f]{40}$")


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
        root = ET.Element("testsuite", name="nim image", tests=str(len(result.cases)),
                          failures=str(sum(1 for c in result.cases if c[2])))
        for name, secs, problem in result.cases:
            case = ET.SubElement(root, "testcase", name=name, time=f"{secs:.2f}")
            if problem:
                ET.SubElement(case, "failure", message=problem)
        ET.ElementTree(root).write(a.xml, encoding="utf-8", xml_declaration=True)
    return 0 if result.wasSuccessful() else 1


if __name__ == "__main__":
    sys.exit(main())
