#!/usr/bin/env python3
"""Exercise kx-build-slot against a hand-written semaphore.

    python3 scripts/kx-build-slot.test.py

NO CONTROLLER IS STARTED, and that is the point. kx-build-slot only ever READS
the published state -- it never negotiates -- so the state file can be written by
hand, which makes every assertion here deterministic and the whole run finish in
seconds. Behaviour that can be tested without the clock should be.

Blocking is asserted from the log (RESIDENT-WAIT / TIMEOUT lines), not from
elapsed time: a `waited >= 5s` proxy both slowed the suite by its own timeout
and bet against the scheduler. The keeper's poll interval is driven down via
KX_KEEPER_POLL so its lifetime tests converge in tenths of a second, polled by
wait_for rather than padded with sleeps.

Covers the client half: the resident gate, the keeper's lifetime, and the three
fail-open paths. The controller half has its own suites (policy + machinery).
"""

import fcntl
import importlib.util
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from testlib import check, summary, wait_for  # noqa: E402

# The controller module, loaded once for the sections that bind the two halves
# of a contract together: the state-file format (section 7) and the resident
# marker (section 2) both need the REAL producer or parser, not a hand-written
# stand-in. The filename has dashes, so the import is spelled out.
spec = importlib.util.spec_from_file_location(
    "bsc", HERE / "build-semaphore-controller.py"
)
bsc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bsc)

SLOT = HERE.parent / "scriptBins" / "bins" / "kx-build-slot.sh"
# Resolve bash at runtime rather than via `#!/usr/bin/env bash`: the nix build
# sandbox (where this runs as a flake check) has no /usr/bin/env.
BASH = shutil.which("bash")
BASE = Path(tempfile.mkdtemp(prefix="kx-slot-test."))
SEM = BASE / "sem"
HOME = BASE / "home"
SEM.mkdir(parents=True)
HOME.mkdir(parents=True)
# The client moves ITSELF into a transient/<worktree> leaf when it finds itself
# inside the build pool (ACCOUNTING HOME), and this suite is routinely run from
# an agent shell that IS inside the pool. Every env below is a copy of
# os.environ, so pointing the pool at a fixture HERE keeps every section --
# present and future -- from migrating itself into the real pool. Section 15
# overrides it deliberately, together with the KX_SELF_CGROUP seam.
os.environ["KX_POOL"] = str(BASE / "no-pool")
os.environ.pop("KX_SELF_CGROUP", None)
LOG = HOME / ".local/state/cgroup-pressure/build-semaphore.log"

# A fake "daemon": a sleep with a distinctive argv we can match exactly. Stands
# in for the playwright cliDaemon -- the point under test is the handoff, not
# what is on the other end of it.
MARK = "987654321"
PROBE = BASE / "probe.sh"
PROBE.write_text(
    f"#!{BASH}\n"
    "for c in /proc/[0-9]*/cmdline; do\n"
    '  a=$( { tr \'\\0\' \'\\n\' < "$c" | sed -n 2p; } 2>/dev/null ) || continue\n'
    f'  [ "$a" = "{MARK}" ] || continue\n'
    '  p=${c#/proc/}; printf \'%s\\n\' "${p%/cmdline}"\n'
    "done\n"
)
PROBE.chmod(0o755)

# A command that leaves something DETACHED behind, the way `playwright-cli open`
# forks a daemon that outlives it.
SPAWN = BASE / "spawn.sh"
SPAWN.write_text(
    f"#!{BASH}\n"
    f"setsid sleep {MARK} </dev/null >/dev/null 2>&1 &\n"
    "sleep 0.3\n"
    'exit "${1:-0}"\n'
)
SPAWN.chmod(0o755)


def slots(n=4):
    for p in SEM.glob("slot.*"):
        p.unlink()
    for i in range(n):
        (SEM / f"slot.{i:02d}").touch()


def publish(allowed=4, effective=4, occupied=0, target=4, mark=0, resident=0,
            healthy=1):
    (SEM / "allowed").write_text(
        f"{allowed} {effective} 16 {occupied} {target} {mark} {resident} "
        f"{healthy}\n"
    )


def log_text():
    """The semaphore log so far, then reset -- each check reads only what its
    own run wrote."""
    try:
        text = LOG.read_text()
    except OSError:
        text = ""
    LOG.parent.mkdir(parents=True, exist_ok=True)
    LOG.write_text("")
    return text


def run(*args, timeout="2", extra_env=None):
    env = dict(os.environ)
    env.update(KX_BUILD_SEM_DIR=str(SEM), HOME=str(HOME),
               KX_KEEPER_POLL="0.2")
    if extra_env:
        env.update(extra_env)
    env.pop("KX_BUILD_SLOT_HELD", None)
    t = time.time()
    # -o nounset matches the built writeShellApplication wrapper's bashOptions
    # (scriptBins/default.nix) -- without it the test exercises the script
    # under DIFFERENT shell options than production, and an unset-variable slip
    # on a rarely-taken branch would only ever surface live.
    p = subprocess.run(
        ["bash", "-o", "nounset", str(SLOT), "--timeout", timeout, *args],
        env=env, capture_output=True, text=True,
    )
    return p, time.time() - t


def held(slot="slot.00"):
    """True if anything holds an exclusive flock on the slot."""
    r = subprocess.run(["flock", "-n", str(SEM / slot), "-c", "true"],
                       capture_output=True)
    return r.returncode != 0


def probe_pids():
    r = subprocess.run([str(PROBE)], capture_output=True, text=True)
    return [int(x) for x in r.stdout.split() if x.isdigit()]


def reap():
    """Kill exactly the pids the probe sees (its match is argv-field exact),
    never a machine-global pkill pattern."""
    for pid in probe_pids():
        try:
            os.kill(pid, 9)
        except (ProcessLookupError, PermissionError):
            pass
    wait_for(lambda: not probe_pids(), timeout=5)


def markers():
    d = SEM / "resident"
    return sorted(p.name for p in d.iterdir()) if d.is_dir() else []


def waiters():
    """The waiting/ markers that are actually flock'd -- the queue as the bar
    counts it. Probing a MARKER with flock is safe in a way probing a SLOT
    never is: a marker reserves nothing, so a test-and-release denies no job
    and restarts no grant clock."""
    d = SEM / "waiting"
    if not d.is_dir():
        return []
    return sorted(
        f.name for f in d.iterdir()
        if subprocess.run(["flock", "-n", str(f), "-c", "true"],
                          capture_output=True).returncode != 0
    )


def spawn(*args, timeout="30"):
    """run(), but without waiting for it -- the queue is only observable while
    a job is still in it."""
    env = dict(os.environ)
    env.update(KX_BUILD_SEM_DIR=str(SEM), HOME=str(HOME), KX_KEEPER_POLL="0.2")
    env.pop("KX_BUILD_SLOT_HELD", None)
    return subprocess.Popen(
        ["bash", "-o", "nounset", str(SLOT), "--timeout", timeout, *args],
        env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
    )


# Prints every fd this process holds. Used to prove the waiting marker is
# CLOSED before the gated command exists: fds survive both fork and exec.
FDS = BASE / "fds.sh"
# `exit 0` because readlink on the glob's own (already closed) fd fails, and a
# nonzero rc here would read as the gated command failing.
FDS.write_text(
    f"#!{BASH}\nfor f in /proc/self/fd/*; do readlink \"$f\"; done\nexit 0\n")
FDS.chmod(0o755)


# 1. THE RESIDENT GATE. A build takes the slot the floor keeps free however
#    hostile the box looks; a resident job must wait for the load test, because
#    that free slot exists to keep BUILDS moving and a browser that took it would
#    raise the floor and open the next one. Asserted from the log: a gated run
#    writes RESIDENT-WAIT and then a TIMEOUT ... UNGATED line; an ungated one
#    writes neither.
slots()
publish(healthy=0)
log_text()
p, _ = run("--label", "build", "--", "true")
check("build ignores the health gate", p.returncode, 0)
check("build never waited on the gate", "RESIDENT-WAIT" in log_text(), False)

p, _ = run("--label", "browser", "--resident", "--", "true")
blocked_log = log_text()
check("resident blocked while unhealthy", "RESIDENT-WAIT" in blocked_log, True)
check("blocked resident fails open at timeout",
      "TIMEOUT" in blocked_log and "UNGATED" in blocked_log, True)
check("fail-open still ran the command", p.returncode, 0)

publish(healthy=1)
p, _ = run("--label", "browser", "--resident", "--", "true")
check("resident admitted when healthy", "RESIDENT-WAIT" in log_text(), False)

# An older controller publishes seven fields. Reading a missing field as
# "unhealthy" would wedge every browser on the machine for a whole deploy, so
# the gate fails OPEN on anything it cannot read.
(SEM / "allowed").write_text("4 4 16 0 4 0 0\n")
p, _ = run("--label", "browser", "--resident", "--", "true")
check("gate fails open on a short state line",
      "RESIDENT-WAIT" in log_text(), False)

# 2. THE KEEPER. A command that leaves a daemon behind keeps its slot after
#    kx-build-slot itself has exited, and releases it when the daemon dies.
reap()
slots()
publish(healthy=1)
p, _ = run("--label", "pw", "--resident", "--resident-probe", str(PROBE),
           "--", str(SPAWN))
check("wrapped command's rc propagates", p.returncode, 0)
check("slot still held after exit", held(), True)
check("marker written", len(markers()), 1)

# THE MARKER CONTRACT, producer to parser. Every resident() test elsewhere
# writes its marker BY HAND, so the real keeper and the real parser could
# drift apart without failing any suite. Feed the marker the keeper just
# wrote to the real Semaphore.resident(): it must count 1, and the marker
# must SURVIVE -- resident() unlinks markers it cannot attribute to a live
# pid, so a format drift would surface as a prune, not merely a zero.
check("real resident() counts the keeper's marker",
      bsc.Semaphore(SEM, 4).resident(), 1)
check("real resident() left the live marker alone", len(markers()), 1)

reap()
check("slot released when daemon dies",
      bool(wait_for(lambda: not held(), timeout=10)), True)
wait_for(lambda: markers() == [], timeout=10)
check("marker cleaned up", markers(), [])

# 3. A FAILED command that still spawned something must STILL be accounted. The
#    invariant is "a live browser holds a slot", not "a successful command holds
#    a slot" -- an unaccounted browser after a failed open is the whole hole.
reap()
slots()
publish(healthy=1)
p, _ = run("--label", "pwfail", "--resident", "--resident-probe", str(PROBE),
           "--", str(SPAWN), "7")
check("failing command's rc propagates", p.returncode, 7)
check("slot held despite failure", held(), True)
reap()
check("released after failure path too",
      bool(wait_for(lambda: not held(), timeout=10)), True)

# 4. NO SPAWN, NO KEEPER. A gated command that leaves nothing behind must return
#    its slot immediately, or every build would leak one.
slots()
publish(healthy=1)
run("--label", "nospawn", "--resident-probe", str(PROBE), "--", "true")
check("no keeper when nothing was spawned", held(), False)
check("no marker when nothing was spawned", markers(), [])

# 5. PROBE STRICTNESS. Only lines that are ENTIRELY digits may become pids. A
#    probe that prints a diagnostic must not be able to fabricate one -- a
#    fabricated pid never dies, and a keeper waiting on it holds a slot forever.
junk = BASE / "junk.sh"
junk.write_text(f"#!{BASH}\necho 'error: cannot read /proc/1234/x'\n"
                "echo 'warning 999999'\n")
junk.chmod(0o755)
slots()
publish(healthy=1)
run("--label", "junk", "--resident-probe", str(junk), "--", "true")
check("junk probe output fabricates no pid", held(), False)

# 6. FAIL-OPEN PATHS. No semaphore directory at all, and an empty one, both mean
#    "nothing to coordinate with" -- the command must still run. A build that
#    runs unthrottled is a nuisance; one that never runs is a broken machine.
env = dict(os.environ)
env.update(KX_BUILD_SEM_DIR=str(BASE / "nope"), HOME=str(HOME))
env.pop("KX_BUILD_SLOT_HELD", None)
p = subprocess.run(["bash", "-o", "nounset", str(SLOT), "--", "echo", "ran"],
                   env=env, capture_output=True, text=True)
check("runs with no semaphore dir", p.stdout.strip(), "ran")

for f in SEM.glob("slot.*"):
    f.unlink()
log_text()
p, _ = run("--label", "emptysem", "--", "echo", "ran")
check("runs with an empty semaphore", p.stdout.strip(), "ran")
check("empty semaphore does not stall (no wait was logged)",
      log_text(), "")

# 7. THE STATE-FILE CONTRACT. Every test above wrote the `allowed` line BY
#    HAND, which means a controller that changed the format could never fail
#    this suite. Bind the two ends: the REAL producer (Semaphore.publish) must
#    emit a line whose field positions match both this suite's writer and the
#    client's positional read (`cut -d' ' -f8` for healthy). The FIELDS tuple
#    in the controller is the contract; these assertions are its enforcement.
F = bsc.Semaphore.FIELDS
check("healthy is field 8 (client cut -f8)", F.index("healthy"), 7)
check("allowed is field 1 (i3status fields[0])", F.index("allowed"), 0)
check("effective is field 2 (i3status fields[1])", F.index("effective"), 1)
check("resident is field 7 (i3status fields[6])", F.index("resident"), 6)

pub_sem = bsc.Semaphore(SEM / "pub", 16)
pub_sem.publish(4, 4, occupied=2, target=4, mark=3, resident=1, healthy=False)
line = (SEM / "pub" / "allowed").read_text().split()
check("publish emits one value per FIELDS entry", len(line), len(F))
check("publish healthy=False emits the 0 the gate blocks on",
      line[F.index("healthy")], "0")
check("publish resident lands where readers look",
      line[F.index("resident")], "1")

# And end-to-end: the REAL publisher's unhealthy line must actually gate a
# resident job (everything above it only checked bytes on disk).
slots()
pub_sem.dir = SEM
pub_sem.publish(4, 4, occupied=0, target=4, mark=0, resident=0, healthy=False)
log_text()
run("--label", "contract", "--resident", "--", "true")
check("real publish(healthy=False) blocks a resident job",
      "RESIDENT-WAIT" in log_text(), True)

# 8. STALENESS. A controller that dies (or fails to start after a bad deploy)
#    leaves its last line standing in tmpfs, and a stale healthy=0 would wedge
#    every resident job for its full timeout -- waiting on nobody. The
#    controller re-publishes every tick, so file AGE is the liveness signal
#    and an aged file fails OPEN. Aged with utime rather than by sleeping; the
#    KX_SEM_STALE_AFTER override (which exists for tests) is exercised in the
#    other direction, by raising the threshold past the file's age and
#    watching the same bytes block again.
slots()
pub_sem.publish(4, 4, occupied=0, target=4, mark=0, resident=0, healthy=False)
_old = time.time() - 1000
os.utime(SEM / "allowed", (_old, _old))
log_text()
p, _ = run("--label", "stale", "--resident", "--", "true")
check("stale unhealthy line fails open (no wait)",
      "RESIDENT-WAIT" in log_text(), False)
check("stale-line resident job still ran", p.returncode, 0)

os.utime(SEM / "allowed", (_old, _old))
log_text()
run("--label", "notstale", "--resident", "--", "true",
    extra_env={"KX_SEM_STALE_AFTER": "100000"})
check("raised threshold un-stales the same file (override honored)",
      "RESIDENT-WAIT" in log_text(), True)

# 9. --HELP THROUGH THE WRAPPER. The installed artifact is a
#    writeShellApplication wrapper: shebang, set line and PATH export sit
#    ABOVE the header comment, and the old from-line-1 extractor printed that
#    preamble as mangled help (verified live 2026-08-07). Reproduce the
#    wrapper shape and assert the anchor skips it.
HDR = ("kx-build-slot -- take a slot from the machine-global build semaphore,"
       " run a")
wrapped = BASE / "wrapped-kx-build-slot.sh"
wrapped.write_text(
    f"#!{BASH}\n"
    "set -o nounset\n"
    'export PATH="/nix/store/0000000000000000-fake/bin:$PATH"\n'
    'CGLIB="/nix/store/0000000000000000-cgroup-lib.sh"\n'
    + SLOT.read_text()
)
p = subprocess.run(["bash", "-o", "nounset", str(wrapped), "--help"],
                   capture_output=True, text=True)
check("wrapped --help starts at the real header",
      p.stdout.splitlines()[:1], [HDR])
check("wrapped --help drops the preamble", "set -o nounset" in p.stdout, False)
p = subprocess.run(["bash", "-o", "nounset", str(SLOT), "--help"],
                   capture_output=True, text=True)
check("unwrapped --help anchors identically",
      p.stdout.splitlines()[:1], [HDR])

# 10. THE BUILD CAP. The controller's own enforcement is withholding slots, and
#     it LOSES that race: it retries once per 5 s control interval while
#     clients retry every 0.2-0.5 s, so under a queue of short jobs it reclaims
#     almost nothing. Measured 2026-08-17: allowed fell 8 -> 1 in seventeen
#     seconds and `effective` stayed at 8 for eleven minutes, admitting 87
#     typechecks at eight-wide against a cap of one. The client therefore
#     honours the published cap directly. Asserted from the log, like every
#     other gate here.
slots()
publish(allowed=1, occupied=1, healthy=1)
log_text()
p, _ = run("--label", "capped", "--", "true", timeout="1")
capped_log = log_text()
check("build blocked at the published cap", "CAP-WAIT" in capped_log, True)
check("capped build fails open at timeout",
      "TIMEOUT" in capped_log and "UNGATED" in capped_log, True)
check("fail-open still ran the command", p.returncode, 0)

publish(allowed=2, occupied=1, healthy=1)
log_text()
p, _ = run("--label", "under", "--", "true", timeout="1")
check("build admitted below the cap", "CAP-WAIT" in log_text(), False)
check("admitted build ran", p.returncode, 0)

# The boundary is `>=`, not `>`: occupied == allowed is AT capacity, not one
# short of it. Off by one here is a permanent extra concurrent build.
publish(allowed=2, occupied=2, healthy=1)
log_text()
run("--label", "boundary", "--", "true", timeout="1")
check("occupied == allowed is at capacity, not under it",
      "CAP-WAIT" in log_text(), True)

# THE RESIDENT TERMS CANCEL. `allowed` caps TOTAL occupancy and decide() shifts
# every bound by the live resident count, so builds running (occupied -
# resident) against build capacity (allowed - resident) reduces to
# `occupied >= allowed`. This case is the one that separates it from the
# plausible-looking `occupied - resident >= allowed`: two builds and one
# browser against a cap of three is AT capacity, but the wrong form reads
# 3 - 1 >= 3 as false and admits a third build -- the resident quota spent
# twice, one extra build per open browser.
publish(allowed=3, occupied=3, resident=1, healthy=1)
log_text()
run("--label", "resmath", "--", "true", timeout="1")
check("resident terms cancel (occupied>=allowed, not occupied-resident)",
      "CAP-WAIT" in log_text(), True)

# RESIDENTS ARE EXEMPT. A job about to become resident is not yet counted in
# `resident`, so the bounds have not shifted for it; holding it to the build
# cap would queue browsers behind builds whenever the cap is saturated. It is
# gated by the load test and the resident cap instead, both folded into
# `healthy`.
publish(allowed=1, occupied=4, healthy=1)
log_text()
p, _ = run("--label", "browser", "--resident", "--", "true", timeout="1")
check("resident job exempt from the build cap", "CAP-WAIT" in log_text(), False)
check("exempt resident ran", p.returncode, 0)

# FAIL-OPEN, on the same three conditions sem_healthy fails open on. A cap that
# can stall a build on a dead controller or a mid-deploy format change is worse
# than no cap.
publish(allowed=1, occupied=8, healthy=1)
_old = time.time() - 1000
os.utime(SEM / "allowed", (_old, _old))
log_text()
p, _ = run("--label", "stalecap", "--", "true", timeout="1")
check("stale cap line fails open", "CAP-WAIT" in log_text(), False)
check("stale-cap build ran", p.returncode, 0)

(SEM / "allowed").write_text("notanumber 4 16 8 4 0 0 1\n")
log_text()
p, _ = run("--label", "junkcap", "--", "true", timeout="1")
check("non-numeric cap fails open", "CAP-WAIT" in log_text(), False)

# A short line cannot yield an `occupied` field at all. Empty operands under
# `set -u` are exactly what the separate per-field digit checks defend.
(SEM / "allowed").write_text("1 1\n")
log_text()
p, _ = run("--label", "shortcap", "--", "true", timeout="1")
check("short state line fails open on the cap", "CAP-WAIT" in log_text(), False)
check("short-line build ran", p.returncode, 0)

# THE FIELD INDICES, bound to the controller's own tuple like the healthy gate
# above. The client reads `allowed` and `occupied` positionally
# (`read -r a _ _ o _`), so a reordered FIELDS would silently compare the
# wrong two numbers.
check("occupied is field 4 (client read -r a _ _ o)", F.index("occupied"), 3)

# End-to-end against the REAL publisher: everything above wrote the line by
# hand, so only this can catch producer/consumer drift on the cap.
slots()
pub_sem.publish(1, 1, occupied=1, target=1, mark=1, resident=0, healthy=True)
log_text()
run("--label", "realcap", "--", "true", timeout="1")
check("real publish() at capacity blocks a build", "CAP-WAIT" in log_text(),
      True)

reap()
# 12. THE QUEUE MARKER. Occupancy is observable from outside -- a held slot is
#     a lock in /proc/locks -- but DEMAND is not: this client polls with
#     `flock -n` and sleeps, so ten jobs backed up behind a cap of one look
#     exactly like one job from every readout on the machine. A waiting job
#     therefore holds a lock on waiting/<pid> for as long as it waits, and the
#     bar's ⧗ field counts the locked ones (waiting_count in
#     scriptBins/bins/wt-cgroup-i3status.py).
slots()
publish(allowed=1, occupied=1, healthy=1)
q = spawn("--label", "queued", "--", "true")
check("a blocked job announces itself in the queue",
      bool(wait_for(lambda: waiters())), True)
check("the marker is named for the waiting job's pid", waiters(), [str(q.pid)])

# THE LOCK IS THE CONTRACT, and the kernel is what enforces it: a job killed
# outright leaves the file but not the lock, so the queue empties on its own
# with no reaper anywhere. This is the same argument the slots themselves rest
# on -- and the reason the marker is a lock rather than a pid file.
q.kill()
q.wait()
check("the kernel empties the queue when a job is killed",
      wait_for(lambda: not waiters(), timeout=10) is None
      or waiters() == [], True)
check("the killed job's marker file is left behind, merely unlocked",
      (SEM / "waiting" / str(q.pid)).exists(), True)

# A job that gets a slot on its first pass never queues at all: the marker
# costs nothing in the common case, exactly like slotlog.
slots()
publish(allowed=4, occupied=0, healthy=1)
run("--label", "instant", "--", "true")
check("an admitted job never enters the queue", waiters(), [])

# THE MARKER MUST BE CLOSED BEFORE THE COMMAND EXISTS. fds survive fork and
# exec, so a marker still open here would be inherited by the very build it
# was counting the wait for -- and that job would report itself as queued for
# its whole runtime, which on a typecheck is exactly the burst being watched.
# Blocked first, then released, so the drop happens on the ACQUIRE path.
slots()
publish(allowed=1, occupied=1, healthy=1)
q = spawn("--label", "acquires", "--", str(FDS))
wait_for(lambda: waiters())
publish(allowed=4, occupied=0, healthy=1)
out, _ = q.communicate(timeout=30)
check("the gated command ran after queueing", q.returncode, 0)
# Asserted non-empty first: with no output at all, "no marker in the fds"
# would pass for the wrong reason.
check("the fd probe actually listed fds", "/dev/null" in out or "/" in out,
      True)
check("no waiting marker among the command's fds",
      "/waiting/" in out, False)
check("acquiring a slot leaves the queue", waiters(), [])

# ALL THREE WAITS COUNT, not just the cap. A job blocked on the published cap,
# one blocked on a full slot scan, and a --resident job blocked on the load
# test are all queued from the user's point of view -- a ⧗ that only counted
# one of them would read as an empty queue on exactly the box where the other
# two are what is happening.
slots(2)
publish(allowed=8, occupied=0, healthy=1)
busy = [open(SEM / f"slot.{i:02d}", "w") for i in range(2)]
for fh in busy:
    fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
q = spawn("--label", "allbusy", "--", str(FDS))
check("a job waiting on a full slot scan is queued",
      bool(wait_for(lambda: waiters() == [str(q.pid)])), True)
for fh in busy:
    fh.close()
out, _ = q.communicate(timeout=30)
check("no marker among its fds once a slot frees", "/waiting/" in out, False)
check("the slot-scan waiter leaves the queue", waiters(), [])

slots()
publish(allowed=8, occupied=0, healthy=0)
q = spawn("--label", "resqueue", "--resident", "--", "true")
check("a resident job waiting on the load test is queued",
      bool(wait_for(lambda: waiters() == [str(q.pid)])), True)
q.kill()
q.wait()
wait_for(lambda: not waiters())

# Same for the FAIL-OPEN path, where the command replaces this shell entirely:
# `exec` keeps every open fd, so the drop has to happen before it, not after.
slots()
publish(allowed=1, occupied=1, healthy=1)
log_text()
p_out, _ = run("--label", "failopen", "--", str(FDS), timeout="1")
check("timed-out job failed open", "UNGATED" in log_text(), True)
check("no waiting marker among the exec'd command's fds",
      "/waiting/" in p_out.stdout, False)
check("failing open leaves the queue", waiters(), [])

# 13. --RESIDENT-SELF. Residency for a command that never returns (a dev server):
#     the WRAPPER is the keeper, so the marker names its own pid for exactly the
#     server's lifetime. monorepo-jobs spawns it `detached` and kills by process
#     GROUP, so every signal here is delivered the same way.
import signal  # noqa: E402

reap()
slots()
publish(healthy=1)
log_text()

SERVER = BASE / "server.sh"
SERVER.write_text(
    f"#!{BASH}\n"
    'trap \'echo TERM > "$1"; exit 0\' TERM\n'
    ': > "$1.ready"\n'
    "while :; do sleep 0.1; done\n"
)
SERVER.chmod(0o755)


def term_armed(pid):
    """Both halves have trapped TERM: the server (its ready file follows its
    trap) and the wrapper's forwarder (SigCgt bit 15). The marker is written
    BEFORE either, so signalling on the marker alone races the default action
    -- rc 143 under a loaded `nix flake check`."""
    caught = next(int(line.split()[1], 16) for line in
                  Path(f"/proc/{pid}/status").read_text().splitlines()
                  if line.startswith("SigCgt:"))
    return bool(caught & (1 << (signal.SIGTERM - 1)))


def spawn_self(*args, timeout="30"):
    """A --resident-self wrapper in its OWN process group, as spawnProcess's
    `detached: true` puts it. stdio on /dev/null so no pipe outlives it."""
    env = dict(os.environ)
    env.update(KX_BUILD_SEM_DIR=str(SEM), HOME=str(HOME))
    env.pop("KX_BUILD_SLOT_HELD", None)
    return subprocess.Popen(
        ["bash", "-o", "nounset", str(SLOT), "--timeout", timeout,
         "--label", "srv", "--resident-self", *args],
        env=env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL, start_new_session=True,
    )


def marker_text():
    return (SEM / "resident" / "slot.00").read_text().strip()


got = BASE / "got-term"
w = spawn_self("--", str(SERVER), str(got))
check("resident-self marker names the WRAPPER's own pid",
      wait_for(marker_text, timeout=10), f"keeper={w.pid}")
check("resident-self holds the slot while the server runs", held(), True)
check("real resident() counts the self-keeper", bsc.Semaphore(SEM, 4).resident(), 1)
check("real resident() left the live marker alone", markers(), ["slot.00"])
# Waited for, not read once: the client writes the marker BEFORE the log line,
# so the marker appearing does not mean the line has landed yet.
check("admission is logged",
      bool(wait_for(lambda: "RESIDENT-SELF srv holds slot.00" in LOG.read_text(),
                    timeout=10)), True)
log_text()
check("server and wrapper have both trapped TERM",
      bool(wait_for(lambda: Path(f"{got}.ready").exists() and term_armed(w.pid),
                    timeout=10)), True)

os.killpg(w.pid, signal.SIGTERM)
check("group SIGTERM reaches the server",
      bool(wait_for(lambda: got.read_text().strip() == "TERM", timeout=10)), True)
check("wrapper exits with the SERVER's rc, not the signal's", w.wait(timeout=10), 0)
check("marker removed once the server has exited", markers(), [])
check("slot released once the server has exited", held(), False)

# A group SIGKILL (spawnProcess's stop() escalation) leaves nothing able to clean
# up: the marker stays, the lock goes with the processes, and the controller
# must read that marker as nothing at all.
w = spawn_self("--", str(SERVER), str(BASE / "unused"))
wait_for(lambda: markers() == ["slot.00"], timeout=10)
os.killpg(w.pid, signal.SIGKILL)
w.wait(timeout=10)
check("group SIGKILL leaves the marker behind", markers(), ["slot.00"])
check("...the lock dies with the group",
      bool(wait_for(lambda: not held(), timeout=10)), True)
check("...and the stale marker counts for nothing (pruned)",
      (bsc.Semaphore(SEM, 4).resident(), markers()), (0, []))

# THE QUEUE MUST NOT EAT STDERR. The waiting marker used to be opened with
# `exec {fd}>marker 2>/dev/null`, and an exec with no command makes every
# redirection on the line permanent: from the first failed pass on, the script's
# stderr -- and so the stderr of the command it finally ran -- was /dev/null.
# Every job that ever queued lost its error output. Both wait paths share the
# marker, so both are asserted.
slots()
publish(healthy=0)
log_text()
p, _ = run("--label", "errq", "--resident", "--", "sh", "-c",
           "echo ERR-VISIBLE >&2", timeout="1")
log_text()
check("a job that queued on the load test keeps its stderr",
      "ERR-VISIBLE" in p.stderr, True)
publish(allowed=1, occupied=1, healthy=1)
p, _ = run("--label", "errcap", "--", "sh", "-c", "echo ERR-VISIBLE >&2",
           timeout="1")
log_text()
check("a build that queued at the cap keeps its stderr",
      "ERR-VISIBLE" in p.stderr, True)

# Queued on the load test / resident cap: a second server waits exactly like a
# browser, and HEARTBEATS while it does -- otherwise the caller's 180 s
# port-discovery idle timer kills the group before the wait can fail open.
slots()
publish(healthy=0)
log_text()
p, _ = run("--label", "srv2", "--resident-self", "--", "true", timeout="1",
           extra_env={"KX_BUILD_SLOT_HEARTBEAT": "0"})
lg = log_text()
check("a second server queues on the load test / resident cap",
      "RESIDENT-WAIT srv2" in lg, True)
check("a queued server heartbeats on stderr",
      "waiting for a build slot" in p.stderr, True)
check("...and still fails open at its timeout",
      ("UNGATED" in lg, p.returncode), (True, 0))
check("a timed-out server runs unmarked", markers(), [])
p, _ = run("--label", "brw", "--resident", "--", "true", timeout="1",
           extra_env={"KX_BUILD_SLOT_HEARTBEAT": "0"})
log_text()
check("plain --resident never heartbeats (its stderr belongs to its caller)",
      "waiting for a build slot" in p.stderr, False)

# Fail-open 1 is unchanged: no semaphore at all means exec, no marker.
env = dict(os.environ)
env.update(KX_BUILD_SEM_DIR=str(BASE / "nope"), HOME=str(HOME))
env.pop("KX_BUILD_SLOT_HELD", None)
p = subprocess.run(["bash", "-o", "nounset", str(SLOT), "--resident-self", "--",
                    "echo", "ran"], env=env, capture_output=True, text=True)
check("resident-self runs with no semaphore dir", p.stdout.strip(), "ran")

publish(healthy=1)
p, _ = run("--resident-self", "--resident-probe", str(PROBE), "--", "true")
check("--resident-self and --resident-probe are exclusive", p.returncode, 2)

# 14. PRIORITY. There is no queue order -- whoever polls first after a slot
#     frees takes it -- so a dev server someone is waiting on could lose the race
#     to a stream of typechecks for its whole wait. A queued --resident-self
#     names its marker <pid>.priority, and every other job leaves free slots to
#     it while that marker is LOCKED and FRESH and the load test passes.
#     Asserted from the log: a yielding job writes YIELD <label>.
PRIO = SEM / "waiting" / "999999.priority"


def hold_priority(age=0):
    """A stand-in queued server: the lock is what makes it live, the mtime what
    makes it fresh."""
    PRIO.parent.mkdir(exist_ok=True)
    fh = open(PRIO, "w")
    fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
    if age:
        t = time.time() - age
        os.utime(PRIO, (t, t))
    return fh


slots()
publish(allowed=8, occupied=0, healthy=1)
log_text()
fh = hold_priority()
q = spawn("--label", "yielder", "--", "true")
check("a build leaves a free slot to a waiting dev server",
      bool(wait_for(lambda: "YIELD yielder" in LOG.read_text(), timeout=10)),
      True)
check("...and counts itself queued while it yields",
      bool(wait_for(lambda: str(q.pid) in waiters(), timeout=10)), True)
fh.close()
q.communicate(timeout=30)
check("...then takes the slot once no server is waiting",
      (q.returncode, "UNGATED" in log_text()), (0, False))

fh = hold_priority()
p, _ = run("--label", "yieldout", "--", "true", timeout="1")
check("a yielding build still fails open at its timeout",
      ("TIMEOUT yieldout" in log_text(), p.returncode), (True, 0))
p, _ = run("--label", "brwy", "--resident", "--", "true", timeout="1")
check("a --resident browser yields too", "YIELD brwy" in log_text(), True)
p, _ = run("--label", "srvy", "--resident-self", "--", "true", timeout="1")
lg = log_text()
check("a server never yields to another server",
      ("YIELD" in lg, "UNGATED" in lg, p.returncode), (False, False, 0))

# Yielding a slot the server may not take would idle it: the server waits on
# the load test, so while that is shut the builds keep the slots.
publish(allowed=8, occupied=0, healthy=0)
p, _ = run("--label", "shut", "--", "true", timeout="1")
check("no yield while the load test is shut",
      ("YIELD" in log_text(), p.returncode), (False, 0))
publish(allowed=8, occupied=0, healthy=1)

# A garbage threshold must read as stale -- the unordered race, never a stall.
p, _ = run("--label", "junkthr", "--", "true", timeout="1",
           extra_env={"KX_SEM_PRIORITY_STALE_AFTER": "abc"})
check("a garbage staleness threshold fails open",
      ("YIELD" in log_text(), p.returncode), (False, 0))
fh.close()

# DEAD MARKERS STALL NOTHING. Unlocked is a SIGKILLed server's litter; locked
# but stale is a server that is frozen or ^Z'd, which keeps its lock and never
# takes the slot -- without the freshness test every build would sit in YIELD
# until its own timeout.
p, _ = run("--label", "unlocked", "--", "true", timeout="1")
check("an unlocked priority marker is ignored",
      ("YIELD" in log_text(), p.returncode), (False, 0))
fh = hold_priority(age=60)
p, _ = run("--label", "stale", "--", "true", timeout="1")
check("a stale (frozen) priority marker is ignored",
      ("YIELD" in log_text(), p.returncode), (False, 0))
fh.close()

# END TO END, with a real server. One slot, held; the server queues on the
# full scan, then a build queues behind it. When the slot frees, the server
# gets it every time -- not whichever of the two happened to poll first.
slots(1)
publish(allowed=8, occupied=0, healthy=1)
log_text()
busy = open(SEM / "slot.00", "w")
fcntl.flock(busy, fcntl.LOCK_EX | fcntl.LOCK_NB)
w = spawn_self("--", str(SERVER), str(BASE / "unused"))
pm = SEM / "waiting" / f"{w.pid}.priority"
check("a queued server's marker carries the priority suffix",
      bool(wait_for(lambda: pm.name in waiters(), timeout=10)), True)
t = time.time() - 60
os.utime(pm, (t, t))
check("...and is re-touched every pass (the freshness heartbeat)",
      bool(wait_for(lambda: time.time() - pm.stat().st_mtime < 5, timeout=10)),
      True)
q = spawn("--label", "racer", "--", "true")
wait_for(lambda: str(q.pid) in waiters(), timeout=10)
busy.close()
check("the freed slot goes to the server, not the build",
      wait_for(marker_text, timeout=10), f"keeper={w.pid}")
check("...and the build is still queued behind it",
      (q.poll(), str(q.pid) in waiters()), (None, True))
check("...having yielded rather than lost a race",
      "YIELD racer" in log_text(), True)
os.killpg(w.pid, signal.SIGKILL)
w.wait(timeout=10)
q.communicate(timeout=30)
check("the build runs once the server holds nothing", q.returncode, 0)
bsc.Semaphore(SEM, 4).resident()  # prune the SIGKILLed server's marker

# 15. ACCOUNTING HOME. A job started inside the pool moves itself into the
#     transient/<worktree> leaf of its own slice BEFORE it allocates, because
#     cgroup v2 never migrates a memory charge after the fact (measured
#     2026-11-24: a swept leaf charged 0.31G for 4.33G resident). Run against a
#     synthetic pool: KX_POOL names it and KX_SELF_CGROUP says which of its
#     cgroups the job "is in". A plain directory accepts the cgroup.procs write
#     as an ordinary file, so the assertion is exactly what was written where.
CGP = BASE / "pool"
AGENTS = CGP / "worktrees-agents.slice"
WTDIR = BASE / "k" / ".claude" / "worktrees" / "feat-x" / "packages" / "a"
WTDIR.mkdir(parents=True)
(AGENTS / "fleet").mkdir(parents=True)


def placed(cg, *cmd, cwd=WTDIR, sem=None, nested=False, flags=(), extra=None):
    """Run kx-build-slot as a job sitting in cgroup `cg`; the child prints its
    PARENT's pid, which is the wrapper on the gated path. On the fail-open
    path the wrapper EXECs the child and $PPID is the test runner instead, so
    gated runs are the ones that pin the pid."""
    env = dict(os.environ)
    env.update(KX_POOL=str(CGP), KX_SELF_CGROUP=str(cg), HOME=str(HOME),
               KX_BUILD_SEM_DIR=str(sem or BASE / "nope"))
    env.pop("KX_BUILD_SLOT_HELD", None)
    env.pop("KX_DEV_SERVER_HIGH", None)
    env.update(extra or {})
    if nested:
        env["KX_BUILD_SLOT_HELD"] = "1"
    return subprocess.run(
        ["bash", "-o", "nounset", str(SLOT), "--timeout", "5", *flags, "--",
         *(cmd or ("bash", "-c", 'echo "$PPID"; pwd -P'))],
        env=env, capture_output=True, text=True, cwd=cwd,
    )


def procs(leaf):
    f = leaf / "cgroup.procs"
    return f.read_text().split() if f.is_file() else []


def reset_pool():
    shutil.rmtree(CGP)
    (AGENTS / "fleet").mkdir(parents=True)


slots(4)
publish(allowed=4, occupied=0)
log_text()
p = placed(AGENTS / "fleet", sem=SEM)
out = p.stdout.split()
check("a fleet job joins transient/<its worktree>, keyed from its cwd",
      procs(AGENTS / "transient" / "feat-x"), out[:1])
check("...and runs in the directory it was started in",
      out[1:], [str(WTDIR.resolve())])
check("...and the move is silent when it works", log_text(), "")
check("...and nothing else in the pool was written",
      sorted(x.name for x in (AGENTS / "transient").iterdir()), ["feat-x"])

reset_pool()
p = placed(AGENTS / "fleet", "sh", "-c", "exit 3",
           cwd=BASE)
check("the fail-open path moves too (ungated jobs allocate all the same), "
      "and its exit status survives", p.returncode, 3)
check("...keyed `misc` when neither cwd nor argv names a worktree",
      len(procs(AGENTS / "transient" / "misc")), 1)

reset_pool()
placed(AGENTS / "fleet", "true", "/k/.claude/worktrees/from-argv/bin/heft",
       cwd=BASE)
check("the argv names the worktree when the cwd does not",
      len(procs(AGENTS / "transient" / "from-argv")), 1)

reset_pool()
scope = CGP / "worktrees-feat-x.slice" / "claude-feat-x.scope"
scope.mkdir(parents=True)
placed(scope)
check("an agent's claude-<name>.scope job moves within ITS OWN slice",
      len(procs(CGP / "worktrees-feat-x.slice" / "transient" / "feat-x")), 1)

for why, cg, kw in [
    ("an mj-*.scope build daemon's job stays put (already its own unit)",
     CGP / "worktrees-feat-x.slice" / "mj-feat-x.scope", {}),
    ("a job already in a transient leaf stays put",
     AGENTS / "transient" / "feat-x", {}),
    ("a job outside the pool is not touched",
     BASE / "elsewhere.scope", {}),
    ("a nested gated job (KX_BUILD_SLOT_HELD) stays put",
     AGENTS / "fleet", {"nested": True}),
]:
    reset_pool()
    cg.mkdir(parents=True, exist_ok=True)
    p = placed(cg, **kw)
    written = sorted(str(f.relative_to(BASE)) for f in BASE.rglob("cgroup.procs"))
    check(why, (p.returncode, written), (0, []))

reset_pool()
# A cgroup.procs that is a DIRECTORY refuses the write, the way a cgroup the
# user may not write to (no delegation) refuses it live.
(AGENTS / "transient" / "feat-x" / "cgroup.procs").mkdir(parents=True)
log_text()
p = placed(AGENTS / "fleet", "sh", "-c", "echo ran; exit 4", sem=SEM)
check("a refused move still runs the job, status intact",
      (p.stdout.strip(), p.returncode), ("ran", 4))
lt = log_text()
check("...and says so in the log, naming where its memory went",
      "CGROUP-MOVE-FAILED" in lt and "worktrees-agents.slice/fleet" in lt, True)

# DEV-SERVER CAP. A --resident-self job lands in a SIBLING leaf
# transient/<worktree>.server carrying its own memory.high, so a server that
# grows for hours throttles itself instead of the whole pool.
SRV = AGENTS / "transient" / "feat-x.server"
reset_pool()
log_text()
p = placed(AGENTS / "fleet", "sh", "-c", "echo ran", sem=SEM,
           flags=("--resident-self", "--label", "srv"),
           extra={"KX_DEV_SERVER_HIGH": "5G"})
check("a dev server joins transient/<worktree>.server, not the build leaf",
      (p.stdout.strip(), len(procs(SRV)), procs(AGENTS / "transient" / "feat-x")),
      ("ran", 1, []))
check("...with memory.high set on that leaf",
      (SRV / "memory.high").read_text().strip(), "5G")
check("...and the cap is logged once, naming the leaf",
      log_text().count("DEV-SERVER srv in worktrees-agents.slice/transient/feat-x.server memory.high=5G"), 1)

reset_pool()
placed(AGENTS / "fleet", "true", sem=SEM, flags=("--label", "b"),
       extra={"KX_DEV_SERVER_HIGH": "5G"})
check("a plain build ignores the cap and keeps the worktree's build leaf",
      (len(procs(AGENTS / "transient" / "feat-x")), SRV.exists()), (1, False))

reset_pool()
log_text()
placed(AGENTS / "fleet", "true", flags=("--resident-self",))
check("no configured cap (source run, no pinned default) writes no memory.high",
      (len(procs(SRV)), (SRV / "memory.high").exists(), log_text()), (1, False, ""))

reset_pool()
(SRV / "memory.high").mkdir(parents=True)
log_text()
p = placed(AGENTS / "fleet", "sh", "-c", "echo ran", sem=SEM,
           flags=("--resident-self", "--label", "srv"),
           extra={"KX_DEV_SERVER_HIGH": "5G"})
check("a refused cap still runs the server, in its leaf",
      (p.stdout.strip(), len(procs(SRV))), ("ran", 1))
check("...and says it is running uncapped",
      "DEV-SERVER-CAP-FAILED" in log_text(), True)

# 16. THE MANUAL PAUSE (kx-builds off; contract in cgroup-lib.sh's
#     kx_pause_paths, the command's own suite in kx-builds.test.py). Every job
#     here runs with --timeout 0, so any pass that reaches a timeout check
#     fails open AT ONCE: a job that is still held proves the pause sits ahead
#     of every one of them.
os.environ["KX_POOL"] = str(BASE / "no-pool")
os.environ.pop("KX_SELF_CGROUP", None)
PAUSED = SEM / "paused"
LEDGER = SEM / "paused-total"
RAN = BASE / "pause-ran"


def logged(needle):
    try:
        return needle in LOG.read_text()
    except OSError:
        return False


# (a) Held while paused, admitted on resume -- free slots and a healthy pool
#     throughout, so the pause is the only thing standing in the way.
slots()
publish(allowed=4, occupied=0, healthy=1)
log_text()
RAN.unlink(missing_ok=True)
PAUSED.write_text(f"{int(time.time())}\n")
q = spawn("--label", "paused", "--", "touch", str(RAN), timeout="0")
check("a paused job logs PAUSE-WAIT",
      bool(wait_for(lambda: logged("PAUSE-WAIT paused"), timeout=10)), True)
check("...and has not run, timeout 0 notwithstanding", RAN.exists(), False)
check("...and is counted in the queue",
      bool(wait_for(lambda: waiters() == [str(q.pid)], timeout=10)), True)
PAUSED.unlink()
q.communicate(timeout=30)
lt = LOG.read_text()
check("resumed, it runs", (q.returncode, RAN.exists()), (0, True))
check("...through a slot, not a timeout", "UNGATED" in lt, False)
check("...and logs the resume", "PAUSE-RESUMED paused" in lt, True)

# (b) PAUSED TIME IS NOT WAITED TIME. A job frozen with the builds wakes with
#     the whole pause on its wall clock; the ledger is what keeps it from
#     timing out on its first pass. Stand-in for the freeze: a ledger claiming
#     a pause far longer than the wait, with every slot busy after resume. An
#     uncorrected clock fails open on that pass (timeout 0); a corrected one
#     keeps waiting until a slot frees.
slots(2)
publish(allowed=8, occupied=0, healthy=1)
log_text()
LEDGER.unlink(missing_ok=True)
PAUSED.write_text(f"{int(time.time())}\n")
busy = [open(SEM / f"slot.{i:02d}", "w") for i in range(2)]
for fh in busy:
    fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
q = spawn("--label", "pauseclock", "--", "true", timeout="0")
wait_for(lambda: logged("PAUSE-WAIT pauseclock"), timeout=10)
LEDGER.write_text("100000\n")
PAUSED.unlink()
check("the resumed job logs its pause-corrected wait",
      bool(wait_for(lambda: logged("PAUSE-RESUMED pauseclock"), timeout=10)), True)
check("...and is still queued on the busy slots, not timed out",
      bool(wait_for(lambda: waiters() == [str(q.pid)], timeout=10)), True)
for fh in busy:
    fh.close()
q.communicate(timeout=30)
lt = LOG.read_text()
check("it then takes a slot", q.returncode, 0)
check("...with no TIMEOUT: the pause was not counted as waiting",
      "TIMEOUT pauseclock" in lt, False)
LEDGER.unlink()

# (c) The pause outranks fail-open 1b (no slot files: a controller restarting
#     mid-pause must not be a hole in it).
slots(0)
log_text()
RAN.unlink(missing_ok=True)
PAUSED.write_text(f"{int(time.time())}\n")
q = spawn("--label", "noslots", "--", "touch", str(RAN), timeout="0")
check("with no slot files a paused job still waits",
      bool(wait_for(lambda: logged("PAUSE-WAIT noslots"), timeout=10)), True)
check("...and has not run", RAN.exists(), False)
PAUSED.unlink()
q.communicate(timeout=30)
check("resumed with no slots, it fails open as before", RAN.exists(), True)
slots()

# (d) tick_waited is the ONLY place `waited` is computed. A raw
#     `waited=$((now - start))` added to a future wait path would read every
#     pause as waiting and reopen the resume stampede.
body = SLOT.read_text()
assigns = [ln.strip() for ln in body.splitlines()
           if re.match(r"\s*waited=", ln)]
check("waited is assigned only by its init and tick_waited",
      assigns, ["waited=0", "waited=$(( now - start - (PAUSED_SECS - paused0) ))"])

summary(cleanup_dir=BASE)
