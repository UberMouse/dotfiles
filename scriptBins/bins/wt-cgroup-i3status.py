#!/usr/bin/env @python3@
# wt-cgroup-i3status -- i3bar status_command that prepends two blocks to the
# LEFT of the normal i3status output: the build semaphore, then worktrees.slice.
#
# It runs i3status forced into i3bar (coloured JSON) output via a config
# mirroring i3status's built-in defaults, passes those coloured blocks
# through untouched, and prepends our own:
#
#   ◱ 4/6    build semaphore: slots in use / slots ACQUIRABLE RIGHT NOW.
#            "idle" dimmed when nothing holds a slot; "off" dimmed when the
#            controller is not running at all. Those two are deliberately
#            DISTINCT: a dead controller and an idle one look identical from
#            occupancy alone, and this repo has been bitten repeatedly by
#            components that were silently doing nothing while looking healthy.
#            The denominator is `effective`, not the `allowed` cap -- the cap
#            says how high concurrency may go, which is not the same as how many
#            jobs could start this instant, and reading the former as the latter
#            is what hid a live regression (see sem_block). So the gap between
#            the two numbers is the burst window, and watching it stay small is
#            watching the ramp work.
#
#   ◱ ⏸ ⧗3   builds PAUSED by hand (`kx-builds off`): nothing is admitted and
#            every build is frozen until `kx-builds on`. Drawn ahead of every
#            other reading, controller state included, because a pause
#            overrides all of them -- and a pause nobody can see is a machine
#            whose builds silently never finish.
#
#   ◱ 1/1 ⧗3  the same block with a QUEUE: three jobs are waiting for a slot.
#            Shown only when the queue is non-empty, the rule the ◐resident
#            field already follows. Occupancy alone cannot tell a cap that is
#            merely full from one that ten jobs are backed up behind, and those
#            are very different machines to be sitting in front of -- 1/1 is the
#            ordinary reading for both. Demand leaves no trace of its own here
#            (kx-build-slot polls with `flock -n` and sleeps, so a waiting job
#            touches nothing), so each waiting job holds a lock on
#            $SEM_DIR/waiting/<pid> for exactly as long as it waits and this
#            counts the locked ones -- see QUEUE DEPTH in
#            scriptBins/bins/kx-build-slot.sh for the contract. The queue does
#            NOT enter the colour: at the cap a queue is the designed
#            behaviour, so colouring it would pin the block at its warning
#            shade for the whole of every healthy burst.
#
#   ⚠ fleet escaped   a cc-daemon is running OUTSIDE worktrees-agents.slice,
#            so the agent fleet it forks is unbudgeted -- and if it was born in
#            claude-ui.slice, also running at CPUWeight=5000 with no core cap.
#            Shown only when violated. This is deliberately an assertion about
#            a process the pool does NOT contain: the ⚙ block below reads an
#            escaped fleet as a quiet pool, because a pool the fleet left really
#            is quiet. See the escape section for the incident that proved it.
#
#   ⚙ 2.4/12c 4.2G/18G 3wt   worktrees.slice: cores/cap, mem/cap, active
#            buckets, coloured by peak CPU-or-mem utilisation; "⚙ idle" dimmed
#            when the pool is absent or below the CPU floor. (Sample caps are
#            illustrative -- the real ones are read live from the cgroup;
#            policy numbers live in memory-policy.nix.)
#
#            MEM IS NOT memory.current. It is the charge minus what the kernel
#            reclaims on its own (page cache, reclaimable slab) -- see
#            scripts/cgroup-mem.py. This pool does tens of GB of file IO, so
#            the raw charge routinely renders a half-idle pool as full and RED,
#            and reconciles against nothing the user can see: `free` files that
#            same cache under buff/cache, not used. The denominator stays
#            memory.high, which is a limit on the RAW charge -- deliberately,
#            because inflating the ceiling to match would just restore the
#            optimism the numerator exists to remove.
#
# CPU% is the pool's usage_usec delta averaged over each i3status tick (~5s),
# so no extra sampling sleep is needed. cgtop convention: 100% == one core.
#
# Env: WT_BAR_ACTIVE_CORES=<cores> -- below this the ⚙ block reads "idle"
#      (default 0.15, i.e. 15% of one core).
#      KX_BUILD_SEM_DIR -- semaphore directory (default $XDG_RUNTIME_DIR/kx-build-sem).
#
# SIBLING FILE: wt-cgroup-status.sh reads the same cgroup fields in bash for
# the interactive report. A cgroup-v2 layout change needs both.
import functools
import sys
import os
import json
import time
import subprocess
import signal
import importlib.util


def _load_cgroup_mem():
    """THE page-cache correction (scripts/cgroup-mem.py), or None.

    By path, because this script ships to the store as a lone substituted file
    with no importable sibling -- @memlib@ is the store path, and the repo
    checkout is the fallback so the unsubstituted source still loads under the
    test suite.

    Unlike the controller, a failure here is NOT fatal: killing the i3 bar is a
    worse outcome than one imprecise field, so a None falls back to the raw
    charge. In production the path is a Nix path and the build fails if the
    file is missing, so the fallback only ever covers the test load.
    """
    here = os.path.dirname(os.path.abspath(__file__))
    for cand in ("@memlib@", os.path.join(here, "..", "..", "scripts", "cgroup-mem.py")):
        try:
            spec = importlib.util.spec_from_file_location("kx_cgroup_mem", cand)
            if spec is None or spec.loader is None:
                continue
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)
            return mod
        except (OSError, ImportError, SyntaxError, ValueError):
            continue
    return None


cgmem = _load_cgroup_mem()

I3STATUS = "@i3status@"

UID = os.getuid()
POOL = os.environ.get(
    "KX_POOL",
    f"/sys/fs/cgroup/user.slice/user-{UID}.slice/user@{UID}.service/worktrees.slice",
)

ACTIVE_CORES = float(os.environ.get("WT_BAR_ACTIVE_CORES", "0.15"))

# Palette lifted from the dunst catppuccin-mocha theme in home.nix.
GREEN, YELLOW, RED, DIM = "#a6e3a1", "#f9e2af", "#f38ba8", "#6c7086"

def read_int(path):
    try:
        with open(path) as f:
            return int(f.read().strip())
    except (OSError, ValueError):
        return None

def read_usage_usec():
    try:
        with open(POOL + "/cpu.stat") as f:
            for line in f:
                if line.startswith("usage_usec"):
                    return int(line.split()[1])
    except OSError:
        return None
    return None

def cap_cores():
    try:
        with open(POOL + "/cpu.max") as f:
            quota, period = f.read().split()[:2]
        return None if quota == "max" else int(quota) / int(period)
    except (OSError, ValueError):
        return None

def mem_in_use():
    """Pool memory the kernel CANNOT reclaim on its own, or the raw charge.

    NOT `memory.current`. That counts page cache, and this pool does enough
    file IO to sit half full of cold `inactive_file` -- which rendered a
    half-idle pool as full and RED, and was the visible half of a bug whose
    expensive half was the semaphore refusing builds at 0.00% pressure. See
    scripts/cgroup-mem.py. Falling back to the raw charge on no signal keeps
    the bar pessimistic rather than blank.
    """
    cur = read_int(POOL + "/memory.current")
    if cur is None or cgmem is None:
        return cur
    corrected = cgmem.in_use(cur, cgmem.read_stat(POOL))
    return cur if corrected is None else corrected


def mem_high():
    try:
        with open(POOL + "/memory.high") as f:
            v = f.read().strip()
        return None if v == "max" else int(v)
    except (OSError, ValueError):
        return None

def human(nbytes):
    if nbytes is None:
        return "?"
    g = nbytes / (1024 ** 3)
    if g >= 1:
        return f"{g:.1f}G"
    m = nbytes / (1024 ** 2)
    if m >= 1:
        return f"{m:.0f}M"
    return f"{nbytes / 1024:.0f}k"

def active_buckets():
    n = 0
    try:
        for name in os.listdir(POOL):
            pids = read_int(os.path.join(POOL, name, "pids.current"))
            if pids and pids > 0:
                n += 1
    except OSError:
        pass
    return n

def block(full, color, name="worktrees"):
    return {"full_text": full, "color": color, "name": name,
            "markup": "none", "separator": True}


# ------------------------------------------------------- fleet escape ------
# THE ESCAPED-FLEET TRIPWIRE. The cc-daemon decides the cgroup of the ENTIRE
# agent fleet: a cgroup is inherited at fork, so every bg-spare, rg and
# typecheck the daemon spawns lands wherever the daemon itself lives.
# claude-agents re-homes it into the pool at launch, but that is a one-shot,
# and when it misfires the fleet runs wherever the daemon happened to be born
# -- worst of all claude-ui.slice, which carries CPUWeight=5000 and NO cpu.max,
# so an escaped fleet outranks the desktop 50:1 and answers to no core cap at
# all.
#
# THE POINT IS THAT THE ⚙ BLOCK CANNOT SEE THIS. Measured 2026-09-22: 71
# escaped processes, load 73 on 16 cores, claude-ui at 55% cpu.pressure -- and
# ⚙ read a calm, half-empty pool the whole time, because the pool genuinely was
# calm. It was EMPTY. An idle pool and an escaped fleet are the same picture
# from inside the pool, which is why it ran for 37 minutes before anyone
# looked. So this block asserts the INVARIANT (no cc-daemon outside FLEET)
# rather than any symptom of it.
#
# Shown only when violated, the rule ⧗ and ◐ already follow: the healthy
# reading is the absence of a warning, and a block that says "ok" all day is a
# block the eye stops parsing.
FLEET = os.path.join(POOL, "worktrees-agents.slice", "fleet")

# /proc/<pid>/cgroup reports the REAL cgroup path, which no KX_POOL override
# can retarget, so membership is a suffix match on the leaf rather than a
# comparison against FLEET. Derived from FLEET anyway, so a slice rename is
# still one edit.
FLEET_SUFFIX = "/" + "/".join(FLEET.rsplit("/", 2)[-2:])

# Where to scan for processes. Overridable so the test suite can point this at
# a synthetic tree instead of needing a real cc-daemon (same technique KX_POOL
# uses for the cgroup side).
PROC = os.environ.get("KX_PROC", "/proc")

# The cc-daemon argv signature, as fields matched in order. Byte-identical to
# the kx-proc-find patterns in claude-agents-reattach.sh and claude-agents.sh,
# and pinned against the shipped claude-code bundle by the flake's
# claude-daemon-argv check -- so a release that renames it fails the build
# rather than silently disarming the repair AND this tripwire together.
DAEMON_ARGV = (b"daemon", b"run", b"--origin")

# A full argv scan per ~5 s tick is waste: the answer only changes when a fleet
# starts or is repaired. Re-checked on this interval, cached in between.
ESCAPE_TTL = float(os.environ.get("WT_BAR_ESCAPE_TTL", "30"))

_escape_cache, _escape_at = None, 0.0


# Field-exact, never a substring of the joined cmdline: matching the joined
# form finds the probe itself plus any editor or shell holding the string.
# CLAUDE.md bans that style repo-wide and kx-proc-find's header carries the
# measurement (six daemons found against four real ones). This is the Python
# twin of kx-proc-find's matcher; keeping it here rather than shelling out is
# what makes the tick cheap enough to run on a bar.
def argv_matches(argv, pats):
    """True when pats appear as whole argv FIELDS, in order (not adjacent)."""
    i = 0
    for pat in pats:
        while i < len(argv) and argv[i] != pat:
            i += 1
        if i >= len(argv):
            return False
        i += 1
    return True


def escaped_daemons():
    """pids of cc-daemons running anywhere other than the fleet leaf."""
    out = []
    try:
        names = os.listdir(PROC)
    except OSError:
        return out
    for name in names:
        if not name.isdigit():
            continue
        try:
            with open(os.path.join(PROC, name, "cmdline"), "rb") as fh:
                argv = fh.read().split(b"\0")
        except OSError:
            continue                      # exited between listdir and read
        if not argv_matches(argv, DAEMON_ARGV):
            continue
        # The one self-match field matching leaves behind: `kx-proc-find daemon
        # run --origin`, as run by the repair tool itself, holds the signature
        # as its OWN argv fields. Skipped exactly as kx-proc-find skips it, or
        # a concurrent repair reads as the thing it is repairing.
        if any(f.rsplit(b"/", 1)[-1] == b"kx-proc-find" for f in argv):
            continue
        try:
            with open(os.path.join(PROC, name, "cgroup")) as fh:
                cg = fh.read().strip()
        except OSError:
            continue
        if not cg.endswith(FLEET_SUFFIX):
            out.append(int(name))
    return out


def escape_block():
    """Warning block when a cc-daemon is outside the pool; None when healthy."""
    global _escape_cache, _escape_at
    now = time.monotonic()
    if _escape_cache is None or now - _escape_at >= ESCAPE_TTL:
        _escape_cache = escaped_daemons()
        _escape_at = now
    if not _escape_cache:
        return None
    n = len(_escape_cache)
    txt = "⚠ fleet escaped" if n == 1 else f"⚠ fleet escaped ×{n}"
    return block(txt, RED, name="fleet-escape")


# ---------------------------------------------------------------- semaphore --
SEM_DIR = os.environ.get(
    "KX_BUILD_SEM_DIR",
    os.path.join(os.environ.get("XDG_RUNTIME_DIR", f"/run/user/{UID}"), "kx-build-sem"),
)

# An `allowed` file older than this many seconds is a DEAD controller's
# leftovers: the controller re-publishes every tick, changed or not, precisely
# so the file's mtime is a heartbeat (see the publish call in its main loop).
# 15 s is ~3 of its 5 s control intervals. Overridable so the test suite can
# age the file with utime instead of sleeping; garbage degrades to the default
# (this runs unattended in the bar, same rule as the controller's from_env).
try:
    SEM_STALE_AFTER = float(os.environ.get("KX_SEM_STALE_AFTER", "15"))
except ValueError:
    SEM_STALE_AFTER = 15.0


def lock_holders():
    """{(major, minor, inode): pid} for every flock HOLDER, or None on error.

    Deliberately NOT probed with flock. Taking even a momentary LOCK_NB on a
    free slot would make a real job's acquire fail spuriously -- the status bar
    would be competing with the builds it is reporting on. /proc/locks is
    read-only, cannot interfere, and is one small read (~112 lines here).

    Read ONCE per tick and handed to both readers below, so adding the waiter
    count costs no extra syscall.
    """
    holders = {}
    try:
        with open("/proc/locks") as f:
            for line in f:
                if "FLOCK" not in line:
                    continue
                # Rows containing '->' are blocked WAITERS in the kernel's
                # sense -- a process asleep inside a BLOCKING flock -- and
                # counting them would over-report occupancy exactly when the
                # semaphore is contended. They are NOT the ⧗ queue: this
                # client polls, so its waiting jobs hold their own marker lock
                # and appear here as ordinary holders of a waiting/ file.
                if "->" in line:
                    continue
                fields = line.split()
                for idx, field in enumerate(fields):
                    parts = field.split(":")
                    if len(parts) != 3:
                        continue
                    try:
                        # maj:min are hex in this file; the inode is decimal.
                        key = (int(parts[0], 16), int(parts[1], 16), int(parts[2]))
                    except ValueError:
                        continue
                    # The pid column sits immediately before the
                    # major:minor:inode column in every /proc/locks row.
                    try:
                        holders[key] = int(fields[idx - 1])
                    except (ValueError, IndexError):
                        holders[key] = -1
                    break
    except OSError:
        return None
    return holders


def inode_map(directory, prefix=None):
    """{(major, minor, inode): name} for the files in `directory`.

    The key is the full (major, minor, inode), not the inode alone. These files
    sit on tmpfs and carry very low inode numbers -- 58-73 as measured -- which
    collide freely with inodes on any other small filesystem, and an inode-only
    match would report an unrelated lock elsewhere on the machine as a busy
    build slot. Silently, and only sometimes, which is the worst way for a
    status readout to be wrong.
    """
    out = {}
    try:
        names = os.listdir(directory)
    except OSError:
        return None
    for name in names:
        if prefix is not None and not name.startswith(prefix):
            continue
        try:
            st = os.stat(os.path.join(directory, name))
        except OSError:
            continue
        out[(os.major(st.st_dev), os.minor(st.st_dev), st.st_ino)] = name
    return out


def held_slots(holders):
    """{slot_index: holder_pid} for every flock'd slot, or None if there is no
    semaphore to read at all."""
    inodes = inode_map(SEM_DIR, prefix="slot.")
    if not inodes:
        # None: no semaphore directory. Empty: the directory exists but holds
        # no slots (the controller's startup window). Both mean nothing is
        # being gated, which is what "off" says.
        return None
    if holders is None:
        return None
    held = {}
    for key, name in inodes.items():
        if key not in holders:
            continue
        try:
            held[int(name.split(".")[-1])] = holders[key]
        except ValueError:
            continue
    return held


def waiting_count(holders):
    """How many jobs are queued for a slot right now.

    A waiting job holds an exclusive flock on $SEM_DIR/waiting/<pid> for
    exactly as long as it waits (QUEUE DEPTH in kx-build-slot.sh). THE LOCK IS
    THE CONTRACT: an unlocked marker is a job that was SIGKILLed mid-wait, and
    counting the file rather than the lock would leave a phantom in the queue
    until some later job happened to inherit its pid.
    """
    if holders is None:
        return 0
    inodes = inode_map(os.path.join(SEM_DIR, "waiting"))
    if not inodes:
        return 0
    return sum(1 for key in inodes if key in holders)


@functools.lru_cache(maxsize=64)
def is_controller(pid):
    """True if pid is the semaphore controller rather than a gated job.

    Classifying by SLOT INDEX instead (index < allowed == a job) is wrong, and
    wrong exactly when it matters most: tightening is non-preemptive, so during
    a tighten jobs legitimately keep slots ABOVE `allowed` until they drain.
    Observed live at 16:35 as allowed=1 with effective=3 -- three jobs running,
    which an index rule would have reported as one. The holder pid is exact.

    lru_cache bounds the memo the same way the old hand-rolled dict did; pid
    reuse can serve one stale answer per recycled pid, which the previous
    cache also accepted -- a wrong colour for one tick is not worth a TTL.
    """
    try:
        with open(f"/proc/{pid}/cmdline", "rb") as f:
            return b"build-semaphore-controller" in f.read()
    except OSError:
        return False


def sem_block():
    # ONE /proc/locks read for both readings below. The queue count is not an
    # extra syscall, which is what makes it affordable on a 5 s bar tick.
    holders = lock_holders()
    held = held_slots(holders)
    waiting = waiting_count(holders)
    # THE MANUAL PAUSE first (header): its flag is the contract in
    # cgroup-lib.sh's kx_pause_paths, and existence is the whole of it.
    if os.path.exists(os.path.join(SEM_DIR, "paused")):
        queue = f" ⧗{waiting}" if waiting else ""
        return block(f"◱ ⏸{queue}", YELLOW, name="buildsem")
    if held is None:
        # Controller not running. Distinct from "idle" on purpose: an absent
        # semaphore means nothing is being gated at all, which is exactly the
        # silent-no-op state worth being able to see at a glance.
        return block("◱ off", DIM, name="buildsem")

    try:
        # DEAD-CONTROLLER CHECK FIRST: slot files and the last-published state
        # line live in tmpfs and outlive the controller, so a crashed (or
        # failed-to-start-after-a-deploy) controller would otherwise render as
        # a healthy "idle" forever -- exactly the silently-doing-nothing state
        # the off/idle split in the header exists to expose. mtime is the
        # heartbeat; a stale file means nobody is publishing.
        allowed_path = os.path.join(SEM_DIR, "allowed")
        if time.time() - os.stat(allowed_path).st_mtime > SEM_STALE_AFTER:
            return block("◱ off", DIM, name="buildsem")
        # Field 0 is `allowed` (the cap the loop is aiming at), field 1 is
        # `effective` (what the controller is not holding back, i.e. what a job
        # could actually take right now). Field 1 is written by every publish,
        # including the two-field one on STOP, so this cannot IndexError against
        # a controller mid-shutdown.
        with open(allowed_path) as f:
            fields = f.read().split()
        allowed = int(fields[0])
        effective = int(fields[1])
        # Field 6 is `resident`: slots held for the LIFETIME of a browser rather
        # than for the duration of a build. Appended last and read defensively,
        # because a controller from before residency existed writes six fields
        # and this block has to survive the window between switch and restart.
        resident = int(fields[6]) if len(fields) > 6 else 0
    except (OSError, ValueError, IndexError):
        return block("◱ off", DIM, name="buildsem")

    # SPLIT THE HOLDERS. A resident browser is a slot holder but not a build,
    # and lumping the two together makes the bar lie in whichever direction the
    # accounting happens to be wrong: before residency it read 1/1 with four
    # browsers up (the tenants were invisible), and counting them as builds
    # would now read 4/5 on an idle box with no build running at all. Neither is
    # what someone glancing at a bar wants to know, which is how much BUILD
    # capacity is left.
    job_holders = sum(1 for pid in held.values() if not is_controller(pid))
    used = max(0, job_holders - resident)
    build_effective = max(0, effective - resident)
    # THE QUEUE IS SHOWN EVEN WHEN NOTHING IS RUNNING, and that is not a
    # contradiction: a resident job waits on the load test rather than on a free
    # slot, so a box with no build at all can legitimately have browsers queued
    # behind an unhealthy pool. An "idle" block with a ⧗ beside it is precisely
    # the state worth being able to see -- capacity free, nobody being let in.
    queue = f" ⧗{waiting}" if waiting else ""
    if used == 0 and resident == 0:
        return block(f"◱ idle{queue}", DIM, name="buildsem")
    if used == 0:
        # Nothing building, but the browsers are still costing capacity and are
        # the reason `allowed` is not what it would otherwise be. Worth seeing.
        return block(f"◱ idle ◐{resident}{queue}", DIM, name="buildsem")

    # THE NUMBER IS AVAILABILITY, THE COLOUR IS THROTTLING, and they are drawn
    # from different denominators on purpose.
    #
    # Showing used/`allowed` made the bar read as though the whole cap were
    # takeable: an 8-wide `allowed` with one job running looked like "seven
    # free" when the controller may be offering two. `effective` is the honest
    # count, so used/effective at saturation means "nothing free right now".
    #
    # But that saturation is the ORDINARY state of a healthy ramp -- the free
    # cap deliberately keeps availability a couple of jobs ahead of occupancy,
    # so the bar would sit at its warning colour permanently. Being at
    # `allowed`, on the other hand, is the real throttle: it means demand has
    # reached the cap and the next job queues on the control loop rather than on
    # the ramp. So the colour keeps `allowed` as its denominator. used > allowed
    # is legitimate mid-tighten (jobs drain rather than being preempted) and
    # correctly shows as saturated red.
    # Residents come out of BOTH denominators, for the same reason they come out
    # of the numerator: the controller raises every bound by the resident count,
    # so `allowed - resident` is the build cap in the sense `allowed` had before
    # residency existed, and the colour keeps meaning what it always meant.
    build_allowed = allowed - resident
    u = used / build_allowed if build_allowed > 0 else 1.0
    color = GREEN if u < 0.5 else (YELLOW if u < 1.0 else RED)
    tail = f" ◐{resident}" if resident else ""
    return block(f"◱ {used}/{build_effective}{tail}{queue}", color,
                 name="buildsem")

prev_usage = None
prev_t = None

def worktree_block():
    global prev_usage, prev_t
    if not os.path.isdir(POOL):
        prev_usage, prev_t = None, None
        return block("⚙ idle", DIM)

    usage = read_usage_usec()
    now = time.monotonic()
    cores = 0.0
    if usage is not None and prev_usage is not None and now > prev_t:
        cores = max(0.0, (usage - prev_usage) / 1e6 / (now - prev_t))
    prev_usage, prev_t = usage, now

    if cores < ACTIVE_CORES:
        return block("⚙ idle", DIM)

    cap = cap_cores()
    mem = mem_in_use()
    memhigh = mem_high()
    nwt = active_buckets()

    cpu_txt = f"{cores:.1f}/{cap:.0f}c" if cap else f"{cores:.1f}c"
    mem_txt = f"{human(mem)}/{human(memhigh)}" if memhigh else human(mem)
    full = f"⚙ {cpu_txt} {mem_txt} {nwt}wt"

    cpu_u = (cores / cap) if cap else 0.0
    mem_u = (mem / memhigh) if (mem and memhigh) else 0.0
    u = max(cpu_u, mem_u)
    color = GREEN if u < 0.5 else (YELLOW if u < 0.8 else RED)
    return block(full, color)

def main():
    proc = subprocess.Popen(
        [I3STATUS, "-c", "@i3statusConf@"],
        stdout=subprocess.PIPE, stdin=subprocess.DEVNULL, text=True, bufsize=1)

    def term(*_):
        try:
            proc.terminate()
        except Exception:
            pass
        sys.exit(0)

    signal.signal(signal.SIGTERM, term)
    signal.signal(signal.SIGINT, term)

    sys.stdout.write('{"version":1}\n[\n')
    sys.stdout.flush()

    first = True
    for raw in proc.stdout:
        s = raw.strip()
        if s.startswith(","):        # i3bar continuation lines: ",[ ... ]"
            s = s[1:].strip()
        # Skip the protocol header and the opening "[".
        if not s or s == "[" or (s.startswith("{") and "version" in s):
            continue
        # i3status is configured for i3bar JSON, so pass its coloured blocks
        # through. Fall back to wrapping a plain-text line as one block.
        if s.startswith("["):
            try:
                status_blocks = json.loads(s)
            except json.JSONDecodeError:
                status_blocks = [{"full_text": s, "markup": "none"}]
        else:
            status_blocks = [{"full_text": raw.rstrip("\n"),
                              "markup": "none", "separator": True}]

        # Escape warning first when present (leftmost = most visible, and it
        # outranks everything else on the bar: while it shows, the ⚙ block's
        # reading is about a pool the fleet is not even in). Then the
        # semaphore, then worktrees, then i3status's own blocks.
        ours = [b for b in (escape_block(), sem_block(), worktree_block()) if b]
        line = json.dumps(ours + status_blocks)
        sys.stdout.write(("" if first else ",") + line + "\n")
        sys.stdout.flush()
        first = False

    term()


# Guarded so the pure block-building functions (sem_block arithmetic above all)
# are importable by scripts/wt-cgroup-i3status.test.py without spawning i3status.
if __name__ == "__main__":
    main()
