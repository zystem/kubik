# What to expect of kubik's security

Kind: reference. Written 2026-12-17. To report a fault, see [../SECURITY.md](../SECURITY.md).

## What kubik does with your access

- It uses **your** credentials (token, client certificate, kubeconfig, or the ServiceAccount of a Pod) and asks the API
  server for the nodes, pods, PodDisruptionBudgets and metrics. It stores no credential: a token is read from the file you
  name and kept in memory.
- Reading needs `get` and `list` on those resources. Writing is off unless you ask:

| Flag | Writes | Needs | Asks |
|---|---|---|---|
| `--evict` | one Eviction of a pod | `create` on `pods/eviction`, `get` on `pods` | a key for every pod; a capital `Y` when there are cautions |
| `--save-floors` | ConfigMaps of OOM floors in `--state-namespace` | `get`, `list`, `create`, `update` on ConfigMaps there | a key |

- Run so far: unit tests with a fake API server, and a read-only run against a real cluster. **Not run on a real cluster:** eviction and the writing of floors.
- With a remote API server the connection is TLS 1.2 or 1.3 and the certificate is checked against the CA you give, the
  kubeconfig's, or the system's. There is no flag that turns the check off. The default `--api=http://127.0.0.1:8001`
  (a `kubectl proxy`) is plain http on the loopback only.

## What it does with what the cluster sends

Every answer is parsed by one reader (`jsonsafe`) with limits: nesting depth 512, a number of at most 400 characters,
at most 1000 pages of a list. A number outside the range of its type is clamped, not wrapped. Every parser is fuzzed under
AddressSanitizer and UndefinedBehaviorSanitizer on each pull request ([fuzzing.md](fuzzing.md)); faults found that way
were fixed.

## What it does not promise

- A hostile or broken API server can make kubik show wrong numbers; it is a viewer, not a check of the server.
- **Not checked:** how kubik treats control characters in names that the cluster sends (they are printed to your terminal).
- No memory-safety hardening flags are set in a normal build; the sanitizers run in the fuzz builds only.
- A release has a signed provenance (SLSA Build L2, not L3), see [releasing.md](releasing.md). The program is built dynamically against glibc; no hardening flags beyond the compiler's defaults.
- A hint or a recommendation is advice. Check it before you act on it.
