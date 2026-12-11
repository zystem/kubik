"""Runs build/proto in a pty of 140x50 cells and measures how different the
colours of neighbouring pods are (left-right, and above-below, also across the
CPU / RAM strips of one node). Prints the smallest "redmean" distance found."""
import fcntl, math, os, pty, re, struct, sys, termios

pid, fd = pty.fork()
if pid == 0:
    os.execv("build/proto", ["build/proto", "--rows=2"])
fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 50, 140, 0, 0))
attrs = termios.tcgetattr(fd); attrs[3] &= ~termios.ECHO; termios.tcsetattr(fd, termios.TCSANOW, attrs)
out = b""; sent = False
while True:
    try: d = os.read(fd, 1 << 20)
    except OSError: break
    if not d: break
    out += d
    if not sent and b"Enter to leave" in out: os.write(fd, b"\n"); sent = True
os.waitpid(pid, 0)
text = out.decode()
VEIL = (46, 46, 52)
cell = re.compile(r"\x1b\[48;2;(\d+);(\d+);(\d+)(?:;38;2;\d+;\d+;\d+)?m(.)")
lines = text.split("\r\n")
grid = []   # lines of strips only: a list of colours per line
for ln in lines:
    plain = re.sub(r"\x1b\[[0-9;]*m", "", ln)
    if plain.startswith("CPU ") or plain.startswith("RAM ") or plain.startswith("    "):
        cs = [(int(a), int(b), int(c)) for a, b, c, ch in cell.findall(ln)]
        grid.append(cs[-136:] if len(cs) >= 136 else cs)
    else:
        grid.append(None)
def dist(a, b):
    rm = (a[0] + b[0]) / 2
    return math.sqrt((2 + rm / 256) * (a[0]-b[0])**2 + 4 * (a[1]-b[1])**2 + (2 + (255 - rm) / 256) * (a[2]-b[2])**2)
worst = 1e9; pairs = 0
for y, row in enumerate(grid):
    if not row: continue
    for x, c in enumerate(row):
        if c == VEIL: continue
        for ny, nx in ((y, x + 1), (y + 1, x)):
            if ny >= len(grid) or not grid[ny] or nx >= len(grid[ny]): continue
            n = grid[ny][nx]
            if n == VEIL or n == c: continue
            pairs += 1; worst = min(worst, dist(c, n))
print("different neighbour pairs: %d, smallest distance: %.0f" % (pairs, worst))
# measured 2026-12-11: 501 pairs, smallest distance 293; the palette must keep neighbours clearly apart
assert pairs > 300, "too few neighbour pairs measured: %d" % pairs
assert worst >= 250, "neighbouring strips are too alike: smallest distance %.0f" % worst
