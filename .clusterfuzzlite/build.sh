#!/bin/sh
# ClusterFuzzLite wants a shell script here; the work is in tools/fuzz.py.
set -eu
cd "${SRC:?}/kubik" || exit 1
exec python3 -I tools/fuzz.py --build-only --nim "${NIM:?}" --out "${OUT:?}"
