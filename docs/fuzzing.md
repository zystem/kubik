# Fuzzing

Kind: how-to and reference. Written 2026-12-16. Targets: [fuzz/](../fuzz/), build and run: [tools/fuzz.py](../tools/fuzz.py), ClusterFuzzLite: [.clusterfuzzlite/](../.clusterfuzzlite/).

Kubik reads bytes it does not control: the answers of the API server, of metrics.k8s.io, of a Prometheus-compatible server, of ringstore, and the document of an OOM floor in a ConfigMap (anybody who may write the ConfigMap can put anything there). Each of these parsers has a fuzz target.

## The targets

| Target | Entry point it calls | What it checks besides "no crash" |
|---|---|---|
| `f_floor` | `floorstore.decode`, `encode` | a document that decodes encodes to text that decodes again to the same text |
| `f_topology` | `topology.readTopology` (nodes, pods, ReplicaSets, HPAs, PodDisruptionBudgets) | a list that names a next page ends |
| `f_ringprom` | `ringprom`: signals, numbers of now, stats of containers, terminations (both flavours) | |
| `f_metrics` | `metricsk8s.quantity`, `newMetricsApiSource` | |
| `f_ringtext` | `ringstore.parseKeys`, `parseRange`, `cpuRate`, `ringevents.parseEvents` | no NaN in a range; events oldest first |

A target catches the exceptions its parser documents (`FloorError`, `SourceError`). Any other exception, a `Defect`, a leak, an undefined behaviour of C (UBSan halts), a hang over 10 s or memory over 2 GiB is a crash. Targets without a check of their own (`f_ringprom`, `f_metrics`) are the weak form: they find crashes only.

## Run it

```bash
python3 -I tools/fuzz.py --seconds 300 --corpus build/fuzz/corpus --crashes build/fuzz/crashes --cache build --junit build/fuzz.xml
```

It builds each target with clang (`-fsanitize=fuzzer,address,undefined`, runtime checks of Nim on, no leak check off). `--seconds` is the total, divided equally among the targets (300 s over 5 targets: 60 s each). `--corpus DIR` is kept between runs: `DIR/<target>/` is filled from `fuzz/corpus/<target>/` when empty, fuzzed in, and merged at the end (`-merge=1`) so it does not grow without end. Before the fuzzing the repository's corpus and the crashes saved by earlier runs (`--crashes DIR/<target>/`) are replayed. `--cache DIR` (default `build/`) is a folder that may be wiped at any time: the pinned yyjson and the compiler's cache (`DIR/deps`, `DIR/nimcache/<sanitizers>/<target>`) go there and nowhere else, so a wiped cache only makes the next run slower (the first run of two targets took 262 s, the second on the kept cache 15 s, checked 2026-12-20). `--junit FILE` (default `build/fuzz.xml`) has one case for each target with the properties `seconds_requested`, `seconds_measured` (timed around the fuzzer), `execs` and `corpus_files`; the log of each target is `build/fuzz/<target>.log`. Exit status 0 only when no target failed and each one measured at least 90 % of its seconds. Before an AddressSanitizer run it stops when `vm.mmap_rnd_bits` is above 28 (where the file cannot be read it says so and goes on). The network is used before the fuzzing only, to fetch the pinned yyjson. `--targets f_floor,f_topology` picks some; `--build-only --out DIR` builds for ClusterFuzzLite.

A finding is mended in the code and its input is added to `fuzz/corpus/<target>/` (a regression input; the short run replays it).

## ClusterFuzzLite

[cflite_pr.yml](../.github/workflows/cflite_pr.yml) fuzzes every pull request for 5 minutes (code-change mode); [cflite_batch.yml](../.github/workflows/cflite_batch.yml) runs one hour in all, by hand only (no schedule: the weekly long run is on CiNim, below). The image is [.clusterfuzzlite/Dockerfile](../.clusterfuzzlite/Dockerfile): the OSS-Fuzz base builder (pinned by digest) and Nim 2.4.4 copied from the mirror image `nim-upstream` (by digest). `build.sh` is one line that calls `tools/fuzz.py`.

## The long run (CiNim)

The weekly long run is made by CiNim, the maintainer's own CI (the trigger `fuzz-kubik-weekly`), not by GitHub: it calls `python3 -I tools/fuzz.py` with the flags above, keeps `--corpus` from run to run, and keeps the JUnit file and logs of each run. A run of GitHub would start from the seed corpus each time and throw away what it found. The long run was made by a Buildbot until it was removed on 2026-12-27; the first run through the contract passed there on 2026-12-21, and its corpus was imported into CiNim. The first CiNim run passed on 2026-12-26 (run `s1_1k3gd3skhhp`, 3600 s in all, the sanitize profile): 5 targets, 720 s requested and 721 s measured for each, no crash, no failing case (JUnit read by CiNim's session, as it told us; not read by this one). The corpus was restored with 13 274 files and saved with 16 335. `f_floor` made only 40 570 runs in those 721 s (about 56 a second); measured here on 2026-12-26, it does about 390 a second against 37 000 for `f_metrics`, because it decodes and encodes the document twice and ASan makes the many small allocations slow (a plain build does a round in 21 µs); it was left as it is. Not run: a second weekly run on CiNim, and a pull request that copies the grown corpus back into `fuzz/corpus/`.

## Found so far (2026-12-16)

| Where | Fault | Fix |
|---|---|---|
| `floorstore.decode` | a key copy leaked when a container of the document was bad (Nim 2.4.0 leaks the key of `t[key] = f()` when `f()` raises) | the value is made first |
| `topology.field` | every document read by `readTopology` leaked (`result = n` then `return newJNull()` in Nim 2.4.0 with ORC): five lists on each refresh | a local variable |
| `topology.pages` | a server that always names a next page ran for ever | at most 1000 pages, then `SourceError` |
| every parser of JSON or of a number | Nim's own `parseJson` reads a number with `parseFloat`, which overflows a signed integer on 19 or more digits (undefined behaviour in C; UBSan halts on it) | `jsonsafe.parseJsonText` reads with yyjson, `parseDecimal` uses the C library's `strtod`; a number that is not finite is refused. No suppression: the list of what UBSan ignores is empty |
| `ringprom`, `metricsk8s` | a missing `data.result`, `value` or `containers` was read through a null pointer | `jsonsafe.kindOf`, `elemsOf` |

## Not done, not run

- Run 2026-12-20 on this machine with the contract flags: five targets, 50 s in all (10 s each), then a second run on the kept corpus (2 targets, 20 s); no crash, the corpus kept and merged, JUnit with the properties read back. The run of 2026-12-16 (before the contract): all five targets, 60 s each after replaying the corpus, no crash; the unit tests (19 programs) pass. The long run is on CiNim (above).
- The workflows of ClusterFuzzLite were **not run on GitHub**; the image and `build.sh` were built and run locally with the `compile` command of the base builder (address sanitizer).
- No OSS-Fuzz. The corpus of the long run is kept by CiNim (a backup copy of the last Buildbot corpus exists elsewhere), not in the repository. Not checked: where CiNim keeps it.
- Not fuzzed: command-line arguments, kubeconfig (read by kubeclient: its own project), the TLS and HTTP layer (kubeclient, BearSSL), the yyjson wrapper.
