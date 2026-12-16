# Package
version       = "0.0.1"
author        = "Andrii Zagriadskyi"
description   = "A terminal view of a Kubernetes cluster: CPU and memory of every pod as strips, with hints for the descheduler"
license       = "MIT"
srcDir        = "src"

# Dependencies

requires "nim >= 2.2.0"
requires "https://github.com/zystem/nim-kubeclient#789699c6facc33e9478602bb07fa660726e3fd83"
requires "unittest2 == 0.3.0"

# Tasks

task test, "Runs the tests and writes JUnit XML to build/test-results":
  mkDir "build/test-results"
  for t in ["t_metricsk8s", "t_ringstore", "t_topology", "t_floorstore", "t_floorclient", "t_ringprom", "t_recommend", "t_ringevents", "t_collect", "t_view", "t_recoload", "t_recoview", "t_hints", "t_evict", "t_floorlower", "t_jsonsafe"]:
    exec "nim c -r --threads:on --mm:orc --path:src --nimcache:build/nimcache/" & t &
      " --out:build/" & t & " tests/" & t & ".nim --xml:build/test-results/" & t & ".xml"
