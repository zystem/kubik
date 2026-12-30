#!/usr/bin/env python3
"""Puts the Nim packages of kubik where nim-analyzer finds them. Run by the shared workflow
zystem/ci/.github/workflows/nim-analyzer.yml (`deps-script`), from the root of the repository:

    NIM_ANALYZER_DEPS=DIR python3 -I tools/analyzer_deps.py

Each package of `DEPS` in tools/ci.py is fetched by its pinned commit (the pins are written only there) and its
sources go into DIR/<name>, so that `--path:DIR/<name>` is the folder `import` looks in: the `src` folder of the
package, or the whole checkout where the package has none. Nothing is changed in the repository."""
import importlib.util
import os
import shutil
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def load_ci():
    """tools/ci.py as a module; `python3 -I` does not put tools/ on the path."""
    spec = importlib.util.spec_from_file_location("kubik_ci", ROOT / "tools" / "ci.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def place(checkout: Path, src: str, dest: Path) -> None:
    """Copies the sources of one package (the `src` folder, or all of it) to dest, without its .git."""
    source = checkout / src if src else checkout
    if not source.is_dir():
        sys.exit(f"analyzer_deps: {source} is not a folder")
    shutil.copytree(source, dest, symlinks=True, ignore=shutil.ignore_patterns(".git"))


def fetch_all(ci, deps, out: Path) -> list:
    """Fetches every package into out/<name>; returns the names."""
    names = []
    with tempfile.TemporaryDirectory(prefix="kubik-analyzer-deps-") as tmp:
        for name, repo, commit, src in deps:
            dest = out / name
            if dest.exists():
                sys.exit(f"analyzer_deps: {dest} exists already")
            checkout = ci.fetch_git(Path(tmp) / name, repo, commit)
            place(checkout, src, dest)
            names.append(name)
    return names


def main() -> int:
    target = os.environ.get("NIM_ANALYZER_DEPS", "")
    if not target:
        sys.exit("analyzer_deps: NIM_ANALYZER_DEPS is not set")
    ci = load_ci()
    names = fetch_all(ci, ci.DEPS, Path(target))
    print("analyzer_deps: " + ", ".join(names) + " in " + target)
    return 0


if __name__ == "__main__":
    sys.exit(main())
