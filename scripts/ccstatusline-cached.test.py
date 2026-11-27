#!/usr/bin/env python3
"""Tests for ccstatusline-cached, the statusLine wrapper's per-session cache.

    python3 scripts/ccstatusline-cached.test.py

The REAL script runs against a fake ccstatusline (CCSL_BIN) that counts its
invocations and echoes what it was fed, so every assertion is about whether
the expensive render ran, never about elapsed time. Expiry is driven by
ageing the cache file's mtime, not by sleeping.
"""

import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from testlib import check, summary  # noqa: E402

REQUIRED = ["bash", "cat", "stat", "mkdir", "mktemp", "mv", "rm"]
missing = [t for t in REQUIRED if shutil.which(t) is None]
if missing:
    msg = f"ccstatusline-cached.test.py: required tool(s) not on PATH: {', '.join(missing)}"
    if os.environ.get("KX_TEST_HOST_ONLY"):
        print(f"SKIP {msg}")
        sys.exit(0)
    sys.exit(f"FAIL {msg} -- the script-tests sandbox declares these; fix flake.nix")

SCRIPT = HERE.parent / "scriptBins" / "bins" / "ccstatusline-cached.sh"
BASH = shutil.which("bash")
BASE = Path(tempfile.mkdtemp(prefix="ccsl-cached-test."))
CACHE = BASE / "cache"
COUNT = BASE / "count"
FAKE = BASE / "fake-ccstatusline"
# The fake renders "line <n> <stdin>" so a test can tell a fresh render from a
# cached one by its counter, and see that stdin arrived intact. FAKE_RC and
# FAKE_EMPTY make it fail or render nothing.
FAKE.write_text(f"""#!{BASH}
n=$(( $(cat {COUNT} 2>/dev/null || echo 0) + 1 )); echo $n > {COUNT}
in=$(cat)
[ -n "${{FAKE_EMPTY:-}}" ] && exit 0
printf 'line %s %s\\n' "$n" "$in"
exit "${{FAKE_RC:-0}}"
""")
FAKE.chmod(0o755)


def renders():
    return int(COUNT.read_text()) if COUNT.exists() else 0


def run(payload, **env):
    e = dict(os.environ, CCSL_BIN=str(FAKE), CCSL_CACHE_DIR=str(CACHE), CCSL_CACHE_TTL="30")
    e.update(env)
    stdin = payload if isinstance(payload, str) else json.dumps(payload)
    p = subprocess.run([BASH, str(SCRIPT)], input=stdin, capture_output=True, text=True, env=e)
    return p.returncode, p.stdout


def age(session, seconds):
    f = CACHE / session
    st = f.stat()
    os.utime(f, (st.st_atime - seconds, st.st_mtime - seconds))


A = {"session_id": "aaaa-1111", "cwd": "/x"}
B = {"session_id": "bbbb-2222", "cwd": "/y"}

# 1. miss renders, and stdin reaches ccstatusline byte-for-byte
rc, out = run(A)
check("first call renders", (rc, renders()), (0, 1))
check("stdin passed through intact", out, f"line 1 {json.dumps(A)}\n")

# 2. hit within TTL serves the cached bytes without rendering
rc, out2 = run(A)
check("hit within TTL does not render", (rc, renders()), (0, 1))
check("hit returns the exact cached output", out2, out)

# 3. sessions are cached independently
rc, outb = run(B)
check("other session renders its own line", (renders(), outb.startswith("line 2 ")), (2, True))
check("first session still cached", run(A)[1], out)

# 4. expiry: a line older than the TTL is re-rendered and re-cached
age("aaaa-1111", 31)
rc, out3 = run(A)
check("stale line re-renders", (renders(), out3.startswith("line 3 ")), (3, True))
check("re-render is cached again", (run(A)[1], renders()), (out3, 3))
age("aaaa-1111", 25)  # whole-second mtime: keep clear of the TTL edge
check("25 s old is still a hit", (run(A)[1], renders()), (out3, 3))

# 5. a failed render passes its output and rc through and is NOT cached
C = {"session_id": "cccc-3333"}
rc, out = run(C, FAKE_RC="3")
check("failure rc propagated", (rc, out.startswith("line 4 ")), (3, True))
check("failure not cached", (CACHE / "cccc-3333").exists(), False)
rc, out = run(C)
check("next call after failure renders", (rc, renders()), (0, 5))

# 6. an empty render is not cached either
D = {"session_id": "dddd-4444"}
rc, out = run(D, FAKE_EMPTY="1")
check("empty render: rc 0, no output", (rc, out), (0, ""))
check("empty render not cached", (CACHE / "dddd-4444").exists(), False)

# 7. no usable session_id bypasses the cache (and never builds a path from it)
before = sorted(p.name for p in CACHE.iterdir())
for payload in ({"cwd": "/z"}, {"session_id": "../../etc/x"}, {"session_id": ".."}, "not json"):
    n0 = renders()
    rc, out = run(payload)
    check(f"bypass renders every time: {payload!r}", (rc, renders()), (0, n0 + 1))
    run(payload)
    check(f"bypass never caches: {payload!r}", renders(), n0 + 2)
check("bypass wrote no cache files", sorted(p.name for p in CACHE.iterdir()), before)

# 8. no temp-file litter after hits, misses and failures
check("no leftover temp files", [p.name for p in CACHE.iterdir() if p.name.startswith(".")], [])

# 9. killed mid-render (Claude Code abandoning a slow line): no temp file
# survives, and nothing half-written is cached. The fake blocks on a FIFO so
# the kill provably lands mid-render, with no sleeps.
GATE = BASE / "gate"
os.mkfifo(GATE)
E = {"session_id": "eeee-5555"}
e = dict(os.environ, CCSL_BIN=str(FAKE), CCSL_CACHE_DIR=str(CACHE), CCSL_CACHE_TTL="30",
         FAKE_GATE=str(GATE))
FAKE.write_text(FAKE.read_text().replace("in=$(cat)", 'in=$(cat); [ -n "${FAKE_GATE:-}" ] && read -r _ < "$FAKE_GATE"'))
p = subprocess.Popen([BASH, str(SCRIPT)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=e)
p.stdin.write(json.dumps(E).encode())
p.stdin.close()
with open(GATE, "w") as g:  # blocks until the fake is parked on the gate
    p.terminate()           # SIGTERM while the render is in flight
    g.write("go\n")         # then let the render finish
rc = p.wait()
p.stdout.close()
check("SIGTERM mid-render exits 143", rc, 143)
check("killed render leaves no temp file", [x.name for x in CACHE.iterdir() if x.name.startswith(".")], [])
check("killed render is not cached", (CACHE / "eeee-5555").exists(), False)

shutil.rmtree(BASE)
summary()
