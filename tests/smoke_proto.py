"""Runs build/proto in a pty of 120x40 cells, presses Enter and checks the bytes:
cell backgrounds are used, no picture protocol, the alternate screen is left."""
import base64, fcntl, os, pty, re, struct, sys, termios, time

def run(args=[]):
    pid, fd = pty.fork()
    if pid == 0:
        os.execv("build/proto", ["build/proto"] + args)
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 120, 1200, 800))
    attrs = termios.tcgetattr(fd)
    attrs[3] &= ~termios.ECHO          # our Enter must not be echoed into the picture
    termios.tcsetattr(fd, termios.TCSANOW, attrs)
    out = b""
    sent = False
    while True:
        try:
            d = os.read(fd, 1 << 20)
        except OSError:
            break
        if not d:
            break
        out += d
        if not sent and b"Enter to leave" in out:
            os.write(fd, b"\n")
            sent = True
    _, status = os.waitpid(pid, 0)
    return out, status

out, status = run()
assert status == 0, status
assert b"\x1b_G" not in out, "picture protocol used"
assert out.count(b"\x1b[48;2;") > 120 * 20, "too few coloured cells"
plain = re.sub(rb"\x1b\[[0-9;?]*[A-Za-z]", b"", out)
assert b"node-1" in plain and (b"cilium" in plain or b"coredns" in plain), "no names"
assert out.rstrip().endswith(b"\x1b[?1049l"), "screen not restored"
print("cells with background: %d, ok" % out.count(b"\x1b[48;2;"))

def killed(sig):
    """Starts build/proto, sends `sig` while it waits for Enter, returns (output, exit status)."""
    pid, fd = pty.fork()
    if pid == 0:
        os.execv("build/proto", ["build/proto"])
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 120, 0, 0))
    out = b""
    while b"Enter to leave" not in out:
        out += os.read(fd, 1 << 20)
    os.kill(pid, sig)
    while True:
        try:
            d = os.read(fd, 1 << 20)
        except OSError:
            break
        if not d:
            break
        out += d
    return out, os.waitpid(pid, 0)[1]

import signal
for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
    out, status = killed(sig)
    assert out.endswith(b"\x1b[0m\x1b[?25h\x1b[?1049l"), (sig, out[-30:])
    assert os.WIFEXITED(status) and os.WEXITSTATUS(status) == 128 + sig, (sig, status)
print("cursor and screen restored after SIGINT, SIGTERM, SIGHUP")

def blinking():
    """Lets build/proto run 1.4 s: frames must alternate, the alarm colour only in some of them."""
    import select
    pid, fd = pty.fork()
    if pid == 0:
        os.execv("build/proto", ["build/proto"])
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 120, 0, 0))
    out = b""
    end = time.time() + 1.4
    while time.time() < end:
        if select.select([fd], [], [], 0.1)[0]:
            out += os.read(fd, 1 << 20)
    os.kill(pid, signal.SIGTERM)
    os.waitpid(pid, 0)
    return [f for f in out.split(b"\x1b[H")[1:]]

frames = blinking()
lit = [b"\x1b[48;2;215;35;35;" in f for f in frames]
assert len(frames) >= 3, len(frames)
assert any(lit) and not all(lit), lit
assert all(a != b for a, b in zip(lit, lit[1:])), "frames do not alternate: %s" % lit
print("blinking: %d frames, alternating %s" % (len(frames), lit))
