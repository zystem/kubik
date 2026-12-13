## A `Fetch` that goes through nim-kubeclient's transport: the API server
## (in a cluster), or `kubectl proxy` / a fake server in development.

import std/httpcore
import kubeclient/[config, transport, types]
import ./[usage, floorclient]

proc viaKubeApi*(cfg: ClusterConfig): Fetch =
  ## GETs `apiBase & path`: the Kubernetes API itself, the aggregated APIs
  ## (metrics.k8s.io, ringstore.zystem.io) and the topology lists.
  let send = newTransport(cfg)
  let base = cfg.apiBase
  result = proc (path: string): Reply {.gcsafe.} =
    let r = send(HttpGet, base & path, "")
    (r.code, r.body)

proc viaKubeApiSend*(cfg: ClusterConfig): floorclient.Send =
  ## The same transport for the store of OOM floors: any method, with a body.
  let send = newTransport(cfg)
  let base = cfg.apiBase
  result = proc (meth: HttpMethod, path, body: string): Reply {.gcsafe.} =
    let r = send(meth, base & path, body)
    (r.code, r.body)
