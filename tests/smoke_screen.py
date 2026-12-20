"""Runs build/kubik against a fake API server (nodes, pods, metrics.k8s.io), in a pty:
the screen shows the nodes and pods, pages with n and p, leaves with q and restores the
terminal; --plain prints one frame; a pod with no number is counted, not drawn as zero;
a dead API ends with a message and status 1."""
import fcntl, json, os, pty, re, select, signal, struct, subprocess, sys, termios, threading, time
PROGRAM = os.environ.get("KUBIK_PROGRAM", "build/kubik")   # tools/coverage.py runs an instrumented build
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import faulthandler
faulthandler.dump_traceback_later(30, exit=True)    # a hang ends with a traceback, not a silent timeout
MI = 1024 * 1024
NODES = ["alpha-1", "alpha-2", "alpha-3", "alpha-4", "alpha-5"]

def pods():
    items = []
    for i, n in enumerate(NODES):
        for j in range(3):
            items.append({"metadata": {"name": "web-%d-%d" % (i, j), "namespace": "app",
                                       "ownerReferences": [{"kind": "ReplicaSet", "name": "web-abc", "controller": True}]},
                          "spec": {"nodeName": n, "containers": [{"name": "c", "resources": {"requests": {"cpu": "100m", "memory": "64Mi"}}}]},
                          "status": {"phase": "Running"}})
    items.append({"metadata": {"name": "mute", "namespace": "app"}, "spec": {"nodeName": NODES[0], "containers": [{"name": "c"}]},
                  "status": {"phase": "Running"}})
    # a pod that makes the first node busy (1.4 of 2 cores, with the others 83%): the hints move a small one
    items.append({"metadata": {"name": "hog-0", "namespace": "app",
                               "ownerReferences": [{"kind": "ReplicaSet", "name": "hog-rs", "controller": True}]},
                  "spec": {"nodeName": NODES[0], "containers": [{"name": "c", "resources": {"requests": {"cpu": "1", "memory": "64Mi"}}}]},
                  "status": {"phase": "Running"}})
    for it in items: it["metadata"]["uid"] = "uid-" + it["metadata"]["name"]
    return {"items": items}

FLOORS = {}             # name of a ConfigMap -> its object (the store of OOM floors)
PUTS = []

EVICTIONS = []          # (path, body) of every POST the program sent
EVICT_CODE = [201]

def metrics():
    items = []
    for i in range(len(NODES)):
        for j in range(3):
            items.append({"metadata": {"name": "web-%d-%d" % (i, j), "namespace": "app"},
                          "containers": [{"name": "c", "usage": {"cpu": "%dm" % (50 + 40 * j), "memory": "%dMi" % (100 + 50 * j)}}]})
    items.append({"metadata": {"name": "mute", "namespace": "app"}, "containers": []})     # no number
    items.append({"metadata": {"name": "hog-0", "namespace": "app"}, "containers": [{"name": "c", "usage": {"cpu": "1400m", "memory": "100Mi"}}]})
    return {"items": items}

PROM = "/api/v1/namespaces/vm/services/vm:8428/proxy/api/v1/query"
def vec(*items):
    return {"status": "success", "data": {"resultType": "vector", "result": [{"metric": m, "value": [1765000000, v]} for m, v in items]}}
CTR = {"namespace": "app", "pod": "web-0-0", "container": "c"}
PROM_ANSWERS = [("ringstore_info", vec(({"version": "0.3.1"}, "1"))),
                ("ringstore_signal_enabled", vec(({"signal": "crate"}, "1"))),
                ("quantile_over_time", vec((CTR, "0.3"))),
                ("count_over_time", vec((CTR, "36000"))),
                ("cpu_cores_max", vec((CTR, "0.9"))),
                ("working_set_bytes_max", vec((CTR, "209715200"))),
                ("time() - ringstore_container_start_time_seconds", vec((CTR, "864000"))),
                ("termination_timestamp_seconds", vec(({**CTR, "reason": "OOMKilled", "exit_code": "137", "uid": "u1", "qos": "Burstable"}, "1764999000"))),
                ("termination_memory_limit_bytes", vec(({**CTR, "reason": "OOMKilled", "exit_code": "137", "uid": "u1", "qos": "Burstable"}, "536870912"))),
                ("termination_working_set_bytes", vec(({**CTR, "reason": "OOMKilled", "exit_code": "137", "uid": "u1", "qos": "Burstable"}, "524288000")))]

class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_PUT(self):
        n = int(self.headers.get("Content-Length", "0"))
        obj = json.loads(self.rfile.read(n).decode())
        PUTS.append(obj)
        FLOORS[obj["metadata"]["name"]] = obj
        data = json.dumps({"metadata": {"resourceVersion": "9"}}).encode()
        self.send_response(200); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        if self.path.endswith("/selfsubjectreviews"):
            self.rfile.read(n)
            data = json.dumps({"status": {"userInfo": {"username": "anna"}}}).encode()
            self.send_response(201); self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
            return
        EVICTIONS.append((self.path, self.rfile.read(n).decode()))
        data = json.dumps({"kind": "Status", "message": "Cannot evict pod as it would violate the pod's disruption budget."}).encode()
        self.send_response(EVICT_CODE[0]); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    def do_GET(self):
        from urllib.parse import urlparse, parse_qs
        u = urlparse(self.path)
        p = u.path
        if p == PROM:
            q = parse_qs(u.query).get("query", [""])[0]
            body = next((b for part, b in PROM_ANSWERS if part in q), vec())
            data = json.dumps(body).encode()
            self.send_response(200); self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
            return
        if p.startswith("/api/v1/namespaces/kubik-system/configmaps/") and p.rsplit("/", 1)[1] in FLOORS:
            data = json.dumps(FLOORS[p.rsplit("/", 1)[1]]).encode()
            self.send_response(200); self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
            return
        if p == "/api/v1/namespaces/kubik-system/configmaps":
            data = json.dumps({"items": list(FLOORS.values()), "metadata": {}}).encode()
            self.send_response(200); self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
            return
        if p.startswith("/api/v1/namespaces/app/pods/"):
            one = next((i for i in pods()["items"] if i["metadata"]["name"] == p.rsplit("/", 1)[1]), None)
            data = json.dumps(one if one else {"message": "no"}).encode()
            self.send_response(200 if one else 404); self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
            return
        body = {"/api/v1/nodes": {"items": [{"metadata": {"name": n}, "status": {"allocatable": {"cpu": "2", "memory": "4Gi", "pods": "110"},
                                                                                  "conditions": [{"type": "Ready", "status": "True"}]}} for n in NODES]},
                "/apis/apps/v1/replicasets": {"items": []},
                "/apis/autoscaling/v2/horizontalpodautoscalers": {"items": []},
                "/apis/policy/v1/poddisruptionbudgets": {"items": []},
                "/api/v1/pods": pods(),
                "/apis/metrics.k8s.io/v1beta1/pods": metrics()}.get(p)
        code = 200 if body is not None else 404
        data = json.dumps(body if body is not None else {"message": "no"}).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

server = ThreadingHTTPServer(("127.0.0.1", 0), H)          # port 0: the kernel chooses
api = "--api=http://127.0.0.1:%d" % server.server_port
threading.Thread(target=server.serve_forever, daemon=True).start()
strip = lambda b: re.sub(rb"\x1b\[[0-9;?]*[A-Za-z]", b"", b)

# 1. --plain: one frame, no escape sequences, the status line says what has no number
r = subprocess.run([PROGRAM, "--plain", api], capture_output=True, timeout=60)
assert r.returncode == 0, r.stderr
assert b"\x1b" not in r.stdout, "escape sequences in --plain"
for n in NODES: assert n.encode() in r.stdout, n
assert b"5 nodes, 17 pods" in r.stdout, r.stdout[-200:]
assert b"no number: 1 CPU, 1 RAM" in r.stdout, r.stdout[-200:]
assert b"web-0-2" in r.stdout
print("plain: ok")

# 2. the screen in a pty of 14 lines: five nodes do not fit, so there are pages
def screen(keys, rows=14, extra=()):
    pid, fd = pty.fork()
    if pid == 0:
        os.execv(PROGRAM, [PROGRAM, api, *extra])
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, 100, 0, 0))
    attrs = termios.tcgetattr(fd)
    attrs[3] &= ~termios.ECHO
    termios.tcsetattr(fd, termios.TCSANOW, attrs)
    out = b""
    def pump(until, since=0, secs=20):
        nonlocal out
        end = time.time() + secs
        while time.time() < end and until not in out[since:]:
            if select.select([fd], [], [], 0.1)[0]:
                try: out += os.read(fd, 1 << 20)
                except OSError: return
    pump(b"q to leave")
    marks = []
    for k, want in keys:
        marks.append(len(out))
        os.write(fd, k)
        pump(want, marks[-1])
    pump(b"\x1b[?1049l", 0, 5)
    try:
        while True:
            d = os.read(fd, 1 << 20)
            if not d: break
            out += d
    except OSError: pass
    return out, os.waitpid(pid, 0)[1], marks

# keys that arrive together are all used: "nn" goes one page on (the second is clamped), "pq" goes back and leaves
out, status, marks = screen([(b"n", b"page 2/"), (b"p", b"page 1/"), (b"nn", b"page 2/"), (b"pq", b"\x1b[?1049l")])
assert os.WIFEXITED(status) and os.WEXITSTATUS(status) == 0, status
text = strip(out)
assert b"page 1/" in text and b"page 2/" in text, "no pages"
assert b"alpha-1" in text and b"alpha-5" in text, "a node is missing on every page"
assert out.count(b"\x1b[48;2;") > 100, "no coloured cells"
assert out.rstrip().endswith(b"\x1b[0m\x1b[?25h\x1b[?1049l"), out[-40:]
print("screen: pages, keys and restore ok")

# 3. a signal restores the terminal (and the line settings)
pid, fd = pty.fork()
if pid == 0:
    os.execv(PROGRAM, [PROGRAM, api])
fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 14, 100, 0, 0))
o = b""
while b"q to leave" not in o: o += os.read(fd, 1 << 20)
os.kill(pid, signal.SIGTERM)
try:
    while True:
        d = os.read(fd, 1 << 20)
        if not d: break
        o += d
except OSError: pass
st = os.waitpid(pid, 0)[1]
assert o.endswith(b"\x1b[0m\x1b[?25h\x1b[?1049l"), o[-30:]
assert os.WIFEXITED(st) and os.WEXITSTATUS(st) == 128 + signal.SIGTERM, st
print("signal: restored")

# 4. a dead API: a message and status 1, no screen switching
r = subprocess.run([PROGRAM, "--plain", "--api=http://127.0.0.1:1"], capture_output=True, timeout=60)
assert r.returncode == 1 and b"kubik:" in r.stderr, (r.returncode, r.stderr)
print("dead API: ok")

# 5. the recommendations as text: one workload, the reasons, read only
prom = "--prom=vm/vm:8428"
r = subprocess.run([PROGRAM, "--plain", "--recommend", prom, api], capture_output=True, timeout=90)
assert r.returncode == 0, r.stderr
text = r.stdout.decode()
assert "WORKLOAD" in text and "app/ReplicaSet/web-abc" in text, text[:300]
assert "c x15" in text, "replicas were not merged"
assert "CPU request" in text and "raise:" in text and "peak 200 MiB" in text, text
assert "\x1b" not in text
print("recommend (plain): ok")

# 6. without a Prometheus: a message and status 1; in the screen the view says what to do
r = subprocess.run([PROGRAM, "--plain", "--recommend", api], capture_output=True, timeout=60)
assert r.returncode == 1 and b"--prom=NAMESPACE/SERVICE:PORT" in r.stderr, (r.returncode, r.stderr)
out, status, _ = screen([(b"v", b"not available"), (b"q", b"\x1b[?1049l")], rows=24)
assert os.WEXITSTATUS(status) == 0 and b"Recommendations are not available" in strip(out)
print("recommend (no Prometheus): ok")

# 7. the recommendations view in the screen: v, the table and the reasons, then back to the nodes
out, status, _ = screen([(b"v", b"kubik recommendations"), (b"j", b"1/1"), (b"v", b"5 nodes, 17 pods"), (b"q", b"\x1b[?1049l")],
                        rows=40, extra=(prom,))
assert os.WEXITSTATUS(status) == 0, status
text = strip(out)
assert b"WORKLOAD" in text and b"app/ReplicaSet/web-abc" in text and b"memory request" in text, text[-600:]
assert out.rstrip().endswith(b"\x1b[0m\x1b[?25h\x1b[?1049l")
print("recommend (screen): ok")

# 8. hints for the descheduler: the first node is busy, a small pod could move; text, list and blinking
r = subprocess.run([PROGRAM, "--plain", "--hints", api], capture_output=True, timeout=60)
assert r.returncode == 0, r.stderr
text = r.stdout.decode()
assert "alpha-1" in text and "app/web-0-1" in text and "advised" in text, text[:400]
assert "not checked: node affinity" in text and "CPU" in text
assert "\x1b" not in text
print("hints (plain): ok")
out, status, _ = screen([(b"", b"\x1b[48;2;215;35;35;38;2;255;255;255m"), (b"h", b"kubik hints"), (b"h", b"hints: 1"), (b"q", b"\x1b[?1049l")], rows=40)
assert os.WEXITSTATUS(status) == 0, status
text = strip(out)
assert b"app/web-0-1" in text and b"read only" in text, text[-500:]
print("hints (screen, blinking): ok")
# 11. saving the floors: without --save-floors a note says how; with it one ConfigMap is created in kubik-system
EVICTIONS.clear()
r = subprocess.run([PROGRAM, "--plain", "--recommend", prom, api], capture_output=True, timeout=90)
assert r.returncode == 0 and b"--save-floors" in r.stdout and not EVICTIONS, (r.stdout[-300:], EVICTIONS)
r = subprocess.run([PROGRAM, "--plain", "--recommend", "--save-floors", prom, api], capture_output=True, timeout=90)
assert r.returncode == 0 and b"saved to ConfigMaps in 'kubik-system'" in r.stdout, r.stdout[-400:]
assert len(EVICTIONS) == 1 and EVICTIONS[0][0] == "/api/v1/namespaces/kubik-system/configmaps", EVICTIONS
cm = json.loads(EVICTIONS[0][1])
assert cm["metadata"]["labels"]["kubik.zystem.io/kind"] == "oom-floor" and "floor.json" in cm["data"], cm
print("floors saved: ok")
EVICTIONS.clear()
EVICT_CODE[0] = 201

# 12. lowering a floor by the button: needs --save-floors; asks; "n" writes nothing; "y" writes the measured peak by name
import hashlib, time as _t
def floor_cm(floor_bytes, set_at):
    name = "oomfloor-" + hashlib.sha256(b"app/ReplicaSet/web-abc").hexdigest()[:16]
    doc = {"schema": 1, "workload": {"namespace": "app", "kind": "ReplicaSet", "name": "web-abc"},
           "containers": {"c": {"floorBytes": floor_bytes, "setAt": set_at, "source": "oom",
                                "evidence": {"eventUid": "u1", "eventLastAt": set_at, "memLimit": floor_bytes, "workingSet": floor_bytes,
                                             "margin": 1.2, "marginMinBytes": 104857600},
                                "image": "", "seenImage": "", "appliedUntil": set_at, "appliedUids": ["u1"], "log": []}}}
    return name, {"metadata": {"name": name, "resourceVersion": "5"}, "data": {"floor.json": json.dumps(doc)}}
name, obj = floor_cm(900 * MI, int(_t.time()) - 13 * 86400)
FLOORS[name] = obj
def reco_keys(*steps, extra=()):
    return screen([(b"v", b"kubik recommendations"), *steps, (b"q", b"\x1b[?1049l")], rows=40, extra=[prom, *extra])
out, status, _ = reco_keys((b"l", b"--save-floors"))
assert not PUTS
out, status, _ = reco_keys((b"l", b"Lower the floor of app/web-abc c"), (b"n", b"not lowered: cancelled"), extra=["--save-floors"])
assert os.WEXITSTATUS(status) == 0 and not PUTS, PUTS
out, status, _ = reco_keys((b"l", b"Lower the floor of app/web-abc c"), (b"y", b"lowered web-abc/c floor"), extra=["--save-floors"])
assert os.WEXITSTATUS(status) == 0 and len(PUTS) == 1, (status, PUTS)
doc = json.loads(PUTS[0]["data"]["floor.json"])["containers"]["c"]
assert doc["floorBytes"] == 200 * MI and doc["source"] == "button", doc
assert doc["log"][-1]["by"] == "anna" and doc["log"][-1]["kind"] == "lower-button", doc
print("floor lowered: ok")
FLOORS.clear()
PUTS.clear()

# 10. eviction: off without --evict; asks first; "n" sends nothing; "y" posts an Eviction with the uid; 429 is reported
out, status, _ = screen([(b"h", b"kubik hints"), (b"e", b"eviction is off"), (b"q", b"\x1b[?1049l")], rows=40)
assert not EVICTIONS, EVICTIONS
out, status, _ = screen([(b"h", b"kubik hints"), (b"e", b"Evict app/web-0-1 from alpha-1?"), (b"n", b"not evicted: cancelled"),
                         (b"q", b"\x1b[?1049l")], rows=40, extra=["--evict"])
assert os.WEXITSTATUS(status) == 0 and not EVICTIONS, EVICTIONS
out, status, _ = screen([(b"h", b"kubik hints"), (b"e", b"Evict app/web-0-1"), (b"y", b"evicted app/web-0-1"),
                         (b"q", b"\x1b[?1049l")], rows=40, extra=["--evict"])
assert os.WEXITSTATUS(status) == 0, status
assert len(EVICTIONS) == 1, EVICTIONS
path, body = EVICTIONS[0]
assert path == "/api/v1/namespaces/app/pods/web-0-1/eviction", path
assert json.loads(body)["deleteOptions"]["preconditions"]["uid"] == "uid-web-0-1", body
EVICT_CODE[0] = 429
out, status, _ = screen([(b"h", b"kubik hints"), (b"e", b"Evict app/web-0-1"), (b"y", b"refused (HTTP 429)"),
                         (b"q", b"\x1b[?1049l")], rows=40, extra=["--evict"])
assert os.WEXITSTATUS(status) == 0 and len(EVICTIONS) == 2, EVICTIONS
r = subprocess.run([PROGRAM, "--plain", "--evict", api], capture_output=True, timeout=60)
assert r.returncode == 2 and b"screen only" in r.stderr, r.stderr
print("eviction: ok")

# 9. a kubeconfig: two contexts, the second picked by --context; a missing one is named; no mix with --in-cluster
import tempfile
with tempfile.TemporaryDirectory() as d:
    kc = os.path.join(d, "config")
    url = "http://127.0.0.1:%d" % server.server_port
    with open(kc, "w") as f:
        f.write("apiVersion: v1\nkind: Config\ncurrent-context: dead\nclusters:\n"
                "- name: dead\n  cluster:\n    server: http://127.0.0.1:1\n"
                "- name: live\n  cluster:\n    server: %s\n"
                "users:\n- name: u\n  user:\n    token: test-token\n"
                "contexts:\n- name: dead\n  context:\n    cluster: dead\n    user: u\n"
                "- name: live\n  context:\n    cluster: live\n    user: u\n" % url)
    r = subprocess.run([PROGRAM, "--plain", "--kubeconfig=" + kc, "--context=live"], capture_output=True, timeout=60)
    assert r.returncode == 0, r.stderr
    assert b"5 nodes, 17 pods" in r.stdout, r.stdout[-200:]
    r = subprocess.run([PROGRAM, "--plain", "--kubeconfig=" + kc, "--context=nope"], capture_output=True, timeout=60)
    assert r.returncode == 1 and b'"nope" is not in the file' in r.stderr, r.stderr
    r = subprocess.run([PROGRAM, "--plain", "--kubeconfig=" + kc, "--in-cluster"], capture_output=True, timeout=60)
    assert r.returncode == 2 and b"do not go together" in r.stderr, r.stderr
print("kubeconfig: ok")
server.shutdown()
