import unittest2
import kubik/[usage, metricsk8s]

const podList = """{"kind":"PodMetricsList","items":[
 {"metadata":{"name":"web-0","namespace":"app"},"containers":[
   {"name":"a","usage":{"cpu":"250m","memory":"1024Ki"}},
   {"name":"b","usage":{"cpu":"123456789n","memory":"1Mi"}}]},
 {"metadata":{"name":"idle","namespace":"app"},"containers":[]}]}"""

suite "metrics.k8s.io source":
  test "quantities":
    check quantity("250m") == 0.25
    check quantity("2") == 2.0
    check quantity("1Ki") == 1024.0
    check quantity("3Gi") == 3221225472.0
    check abs(quantity("123456789n") - 0.123456789) < 1e-12
    expect SourceError: discard quantity("12 parsecs")
    expect SourceError: discard quantity("m")

  test "pods are summed over their containers":
    var path = ""
    let src = newMetricsApiSource(proc (p: string): Reply {.gcsafe.} =
      {.cast(gcsafe).}: path = p
      (200, podList))
    let u = src.now()
    check path == "/apis/metrics.k8s.io/v1beta1/pods"
    check u.len == 2
    check u[0].id == PodRef(ns: "app", pod: "web-0")
    check abs(u[0].cpu - 0.373456789) < 1e-12
    check u[0].mem == 1024.0 * 1024 * 2
    check u[0].hasCpu and u[0].hasMem
    check not u[1].hasCpu and not u[1].hasMem      # no containers listed: unknown, not zero
    check not src.hasHistory

  test "a missing quantity is not a zero":
    let src = newMetricsApiSource(proc (p: string): Reply {.gcsafe.} =
      (200, """{"items":[{"metadata":{"name":"ram-only","namespace":"app"},"containers":[{"name":"a","usage":{"memory":"2Mi"}}]},
        {"metadata":{"name":"half","namespace":"app"},"containers":[
          {"name":"a","usage":{"cpu":"100m","memory":"1Mi"}},{"name":"b","usage":{"memory":"1Mi"}}]}]}"""))
    let u = src.now()
    check u[0].hasMem and u[0].mem == 2.0 * 1048576
    check not u[0].hasCpu                          # CPU sizing must abstain
    check not u[1].hasCpu and u[1].hasMem and u[1].mem == 2.0 * 1048576

  test "errors":
    let notFound = newMetricsApiSource(proc (p: string): Reply {.gcsafe.} = (503, "no endpoints"))
    expect SourceError: discard notFound.now()
    let junk = newMetricsApiSource(proc (p: string): Reply {.gcsafe.} = (200, "[]"))
    expect SourceError: discard junk.now()
