# Connecting kubik to a cluster (how-to)

kubik only reads. Pick one way to reach the API server.

| Way | Command | Needs |
|---|---|---|
| kubeconfig | `kubik --kubeconfig[=FILE] [--context=NAME]` | a token or a client certificate in the file |
| In a Pod | `kubik --in-cluster` | the ServiceAccount of the Pod |
| `kubectl proxy` | `kubik --api=http://127.0.0.1:8001` (the default) | a running proxy |
| Explicit | `kubik --api=URL --token-file=F --ca-file=F` | the URL, token and CA |

## kubeconfig

- File: the `--kubeconfig=FILE` argument, else `KUBECONFIG` (one file only), else `~/.kube/config`.
  `--kubeconfig` alone uses the default file. `--context=NAME` alone also reads the default file.
- Context: `--context=NAME`, else `current-context`. A name that is not in the file is an error that lists the names.
- Read: server, `certificate-authority(-data)`, `client-certificate(-data)`, `client-key(-data)`, `token`, `tokenFile`.
- Refused with a message that names the key: `exec`, `auth-provider`, user name and password, impersonation,
  `insecure-skip-tls-verify`, `proxy-url`, `tls-server-name`, several files in `KUBECONFIG`, Ed25519 keys.
  A cluster that logs in with `exec` (for example OIDC) still needs `kubectl proxy`.
- `--kubeconfig` with `--in-cluster` is an error. `--ca-file` together with a CA in the file is an error.
- The client library compares no key with its certificate: a wrong pair fails in the handshake (alert 47).

## What was run

- 2026-12-14: `kubik --kubeconfig --context=<home Talos cluster> --plain` listed the nodes and pods (client certificate, read only).
  A context that is not in the file and `--in-cluster` together gave the messages above.
- Smoke test `tests/smoke_screen.py` (scenario 9): a token kubeconfig with two contexts against a fake server.
- Not run: a token kubeconfig on a real cluster, TLS 1.2, RSA client keys, `KUBECONFIG` set to a file.
