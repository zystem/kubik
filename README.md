# kubik

A terminal view of a Kubernetes cluster: every node is a block, every pod a strip whose length is its CPU or memory. It
also suggests requests and limits from the history of use, and lists pods that the descheduler could move.

Status (2026-12-19): version 0.1.1, the latest release is the Linux amd64 archive on the [releases page](https://github.com/zystem/kubik/releases) (see [docs/releasing.md](docs/releasing.md) to verify it). It reads the cluster; the only writes are
two things you switch on yourself (see [When not to use it](#when-to-use-it-and-when-not)).

## When to use it, and when not

Use it when you want to see where CPU and memory of a cluster really go, node by node, in one screen, and to get a
first idea of what the requests and limits of a workload should be.

Do not use it:
- as a monitoring system: it keeps no history of its own (it reads Prometheus or VictoriaMetrics for that);
- to change a cluster without looking: it writes only with `--evict` (one pod, after you press a key) and
  `--save-floors` (a ConfigMap of OOM floors in its own namespace);
- on a cluster whose API you cannot reach with a token or a client certificate.

## The parts

```
 kubernetes API ──► topology (nodes, pods, PDBs)   ┐
 metrics.k8s.io ──► usage of every pod              ├─► view (strips)   ──► screen or --plain text
 Prometheus /     ─► history for the recommendations┘   hints (descheduler) ──► e = evict one pod, asks first
 VictoriaMetrics                                        recommend       ──► requests and limits, with the reasons
                      OOM floors (ConfigMaps) ◄────── lowered by a button, only with --save-floors
```

More in [docs/architecture.md](docs/architecture.md).

## Try it in a minute (no cluster)

A prototype draws fake data. You need the Nim compiler (2.2 or newer, see [CONTRIBUTING.md](CONTRIBUTING.md)):

```bash
nim c --threads:on --mm:orc --path:src -o:build/proto src/proto.nim
build/proto --plain --rows=3
```

It prints a block for each node (output cut to the first lines; run on 2026-12-17):

```
node-1      #CPU#55%################................... #RAM#66%#####################...............
CPU _ingress-14_____________cilium-2______________redis-9____________nginx-6___________worker-8_____
    __api-7______ceph-osd-_ringstor_vm-agent_harbor_post_gra_______.................................
    ................................................................................................
```

Without `--plain` it takes the whole screen (24-bit colour terminal); Enter leaves.

Next: [Connecting to a cluster](docs/connecting.md).

## Install

| Way | For | State |
|---|---|---|
| `python3 tools/ci.py` | development: installs a pinned Nim, fetches the pinned packages, builds and runs all tests | run on every pull request |
| `nimble build` from a clone | a build for yourself | not run for this README |
| a release archive (Linux amd64) | users | built and signed by the release workflow; how to verify it: [docs/releasing.md](docs/releasing.md); there is no image |

## Words

- **strip**: the cells of one pod on a node, in proportion to its use.
- **hint**: a pod that could move to another node, with what the move would and would not break.
- **floor**: the lowest memory a container survived OOM kills at; kubik never recommends below it.

## The other documents

| You want to | Read |
|---|---|
| connect to a cluster | [docs/connecting.md](docs/connecting.md) |
| know what it advises and why | [docs/recommendation-rules.md](docs/recommendation-rules.md), [docs/descheduler-hints.md](docs/descheduler-hints.md) |
| know what to expect of its security | [docs/security.md](docs/security.md), [SECURITY.md](SECURITY.md) |
| contribute | [CONTRIBUTING.md](CONTRIBUTING.md), [GOVERNANCE.md](GOVERNANCE.md), [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md) |
| see what is planned | [docs/roadmap.md](docs/roadmap.md) |
| verify and understand a release | [docs/releasing.md](docs/releasing.md), [CHANGELOG.md](CHANGELOG.md) |
| see how the code is checked | [docs/fuzzing.md](docs/fuzzing.md), [docs/scorecard.md](docs/scorecard.md) |
| all pages, by kind | [docs/README.md](docs/README.md) |

Licence: MIT, see [LICENSE](LICENSE).
