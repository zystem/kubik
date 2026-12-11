## A `Fetch` that goes through nim-kubeclient's transport: the API server
## (in a cluster), or `kubectl proxy` / a fake server in development.

import std/httpcore
import kubeclient/[config, transport, types]
import ./usage

proc viaKubeApi*(cfg: ClusterConfig): Fetch =
  ## GETs `apiBase & path`. Used with the proxy path of a Service, e.g.
  ## `/api/v1/namespaces/victoriametrics/services/victoriametrics:8428/proxy`
  ## as the base path of a source.
  let send = newTransport(cfg)
  let base = cfg.apiBase
  result = proc (path: string): Reply {.gcsafe.} =
    let r = send(HttpGet, base & path, "")
    (r.code, r.body)
