# Test coverage

Kind: reference and record. Written 2026-12-20. It says what the coverage number means, how to get it, and what it was.

## What is measured

**Statement coverage** of `src/kubik/` (the library) and `src/kubik.nim` (the main program): the share of lines with code
that were run by the tests. `src/proto.nim` (the prototype) is not measured.

- Every `tests/t_*.nim` is built with `--lineDir:on --passC:--coverage --passL:--coverage`, so the C that Nim writes carries
  `#line` marks of the Nim files, and `gcov --json-format` reports Nim lines.
- `src/kubik.nim` is built the same way and run by `tests/smoke_screen.py` (the pty checks), through the variable
  `KUBIK_PROGRAM`. A run that ends by a signal writes no data, so that file may read lower than it is.
- A line is covered when any program ran it, and is a statement when gcc made code for it in any program. A line that
  Nim turns into no C is not counted. **Branches are not measured**: the branches of the generated C are not the branches
  of the Nim code, so a branch number would say nothing about the Nim.

## Run it

```bash
python3 -I tools/coverage.py --install-nim build/nim --out build/coverage --min 90 --xml build/coverage.xml
```

It builds the programs (about a minute), prints one line for each file and the total, writes `build/coverage/coverage.json`
(per file: statements, covered, percent and the lines that were not run) and the JUnit file. The exit status is 1 when
the total is under `--min`. CI runs it as the job `coverage` ([ci.yml](../.github/workflows/ci.yml)) with `--min 90`.
The floor 90 is a rule of the project: a change that lowers the coverage under it adds tests, the floor is not lowered.
The job is not a required check of `main` yet.

## Result, 2026-12-20 (main at a8ccc6e with this change, gcc 13.3.0, Nim 2.4.0)

Total: **3041 of 3249 statements (93.6 %)**. Below 90 %: `src/kubik/floorstore.nim` 87.5 %, `src/kubik.nim` 88.4 %,
`src/kubik/evict.nim` 89.2 %, `src/kubik/floorclient.nim` 89.2 %. The lines not run are in the JSON.
Not run: a measurement on another machine or compiler; the eviction and the writing of floors on a real cluster
(see [security.md](security.md)) are covered by tests with a fake server only.
