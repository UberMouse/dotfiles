#!/usr/bin/env python3
"""The manual build pause (kx-builds off|on|status) against a synthetic pool.

    python3 scripts/kx-builds.test.py

A pause is a CONTRACT between four parties (kx_pause_paths in cgroup-lib.sh):
kx-builds writes it, and kx-build-slot, the governor and cgroup-thaw-all each
have to honour it. A party that does not is a pause that silently ends -- a
governor deadline, a switch restarting the governor (thaw-all runs as its
ExecStopPost) -- so every party is exercised here against the same fixture,
not just the command. kx-build-slot's half (admission + the paused-time
clock) lives in kx-build-slot.test.py with the rest of the client.

Deterministic and sandbox-safe: KX_POOL and KX_BUILD_SEM_DIR point at tempdirs,
the governor is SOURCED (it stops at its test seam), and the ledger math is
driven with an injected `now`.
"""
import os
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
CMD = HERE.parent / "scriptBins" / "bins" / "kx-builds.sh"
LIB = HERE / "cgroup-lib.sh"
GOV = HERE / "cgroup-governor.sh"
THAW = HERE / "cgroup-thaw-all.sh"
BASH = shutil.which("bash")
BASE = Path(tempfile.mkdtemp(prefix="kx-builds-test."))
POOL = BASE / "pool"
SEM = BASE / "sem"
OUT = BASE / "out"
OUT.mkdir()

sys.path.insert(0, str(HERE))
from testlib import check, summary  # noqa: E402

# `kx-builds on` ends a pause by running cgroup-thaw-all; point it at the
# source-tree script so the REAL thaw runs, not a stand-in.
THAW_WRAPPER = BASE / "thaw-all"
THAW_WRAPPER.write_text(f'#!{BASH}\nexec {BASH} "{THAW}" "$@"\n')
THAW_WRAPPER.chmod(0o755)

ENV = dict(os.environ)
ENV.update(KX_POOL=str(POOL), KX_BUILD_SEM_DIR=str(SEM),
           KX_THAW_ALL=str(THAW_WRAPPER), CGGOV_OUTDIR=str(OUT))
ENV.pop("CGLIB", None)


def cg(path, frozen=False):
    d = POOL / path
    d.mkdir(parents=True, exist_ok=True)
    (d / "cgroup.freeze").write_text("1\n" if frozen else "0\n")
    return d


def frozen(d):
    return (d / "cgroup.freeze").read_text().strip()


def kx(*args):
    # -o nounset: the built writeShellApplication wrapper's bashOptions.
    return subprocess.run([BASH, "-o", "nounset", str(CMD), *args],
                          env=ENV, capture_output=True, text=True)


def lib(body):
    p = subprocess.run([BASH, "-o", "nounset", "-c",
                        f'. "{LIB}" && kx_pause_paths "{SEM}" && {body}'],
                       env=ENV, capture_output=True, text=True)
    return p.stdout.strip()


def gov(body):
    p = subprocess.run([BASH, "-c", f'. "{GOV}" && {body}'],
                       env=ENV, capture_output=True, text=True)
    return p.stdout.strip(), p.returncode


def gov_log():
    try:
        return (OUT / "governor.log").read_text()
    except OSError:
        return ""


# ---------------------------------------------------------------------------
# 1. The ledger (kx_paused_secs): finished pauses plus the running one, as of
#    an injected `now`. Every waiter's timeout clock subtracts this.
SEM.mkdir()
check("no ledger, no flag: nothing paused", lib('kx_paused_secs 500; echo "$PAUSED_SECS"'), "0")
(SEM / "paused-total").write_text("10\n")
check("finished pauses only", lib('kx_paused_secs 500; echo "$PAUSED_SECS"'), "10")
(SEM / "paused").write_text("100\n")
check("plus the running pause up to now",
      lib('kx_paused_secs 130; echo "$PAUSED_SECS"'), "40")
check("a now before the pause began adds nothing",
      lib('kx_paused_secs 90; echo "$PAUSED_SECS"'), "10")
(SEM / "paused-total").write_text("garbage\n")
check("a garbage ledger reads as 0, never aborts",
      lib('kx_paused_secs 130; echo "$PAUSED_SECS"'), "30")
check("kx_paused sees the flag", lib("kx_paused && echo yes"), "yes")
(SEM / "paused").unlink()
(SEM / "paused-total").unlink()
check("kx_paused without it", lib("kx_paused && echo yes || echo no"), "no")
shutil.rmtree(SEM)

# ---------------------------------------------------------------------------
# 2. `off` with no pool yet: the flag still goes down (the next job's placement
#    is what will create the pool), and nothing errors.
r = kx("off")
check("off with no pool exits 0", r.returncode, 0)
check("...and is paused", (SEM / "paused").read_text().strip().isdigit(), True)
(SEM / "paused").unlink()

# ---------------------------------------------------------------------------
# 3. `off` freezes BUILDS and nothing else.
mj = cg("worktrees-alpha.slice/mj-alpha.scope")
wt_transient = cg("worktrees-alpha.slice/transient")
wt_leaf = cg("worktrees-alpha.slice/transient/alpha")
claude = cg("worktrees-alpha.slice/claude-alpha.scope")
fleet = cg("worktrees-agents.slice/fleet")
ag_transient = cg("worktrees-agents.slice/transient")
# A leaf the GOVERNOR froze before the pause (a cap victim). The pause stops
# tracking it (thaw_scope forgets it), so `on` has to thaw it or it hangs.
gov_leaf = cg("worktrees-agents.slice/transient/beta", frozen=True)

r = kx("off")
check("off exits 0", r.returncode, 0)
check("off says PAUSED", "PAUSED" in r.stdout, True)
check("the flag holds the pause's start second",
      abs(int((SEM / "paused").read_text()) - time.time()) < 60, True)
check("mj scope frozen", frozen(mj), "1")
check("a worktree slice's transient parent frozen", frozen(wt_transient), "1")
check("the agents' transient parent frozen", frozen(ag_transient), "1")
check("a leaf is held by its PARENT, not written itself", frozen(wt_leaf), "0")
check("claude-*.scope (a live agent) NOT frozen", frozen(claude), "0")
check("fleet (the agents) NOT frozen", frozen(fleet), "0")

r = kx("off")
check("a second off is a re-assert, not an error",
      (r.returncode, "already paused" in r.stdout), (0, True))

r = kx("status")
check("status reports the pause", "PAUSED" in r.stdout, True)
check("status counts the frozen targets", "3/3" in r.stdout, True)

# ---------------------------------------------------------------------------
# 4. cgroup-thaw-all REFUSES while paused. It is the governor's ExecStopPost,
#    so without this every governor restart -- every switch -- ends the pause.
r = subprocess.run([BASH, str(THAW)], env=ENV, capture_output=True, text=True)
check("thaw-all exits 0 while paused", r.returncode, 0)
check("thaw-all says it is leaving them", "PAUSED" in r.stdout, True)
check("thaw-all thawed nothing", (frozen(mj), frozen(ag_transient), frozen(gov_leaf)),
      ("1", "1", "1"))

# ---------------------------------------------------------------------------
# 5. The governor honours it: thaw_scope refuses (and forgets the scope, so no
#    deadline retries it every tick), thaw_all -- its startup sweep and EXIT
#    trap -- leaves everything, and pause_tick holds a target that appeared
#    after the pause began.
out, rc = gov(f'frozen_since["{mj}"]=1; thaw_scope "{mj}" "deadline"; '
              f'echo "${{#frozen_since[@]}}"')
check("governor thaw_scope refuses while paused", frozen(mj), "1")
check("...and drops the scope from frozen_since", out, "0")
check("...and says why", "THAW|HELD mj-alpha.scope - builds paused" in gov_log(), True)

gov('thaw_all "startup sweep"')
check("governor thaw_all (startup sweep / EXIT trap) thaws nothing",
      (frozen(mj), frozen(ag_transient), frozen(gov_leaf)), ("1", "1", "1"))

late = cg("worktrees-gamma.slice/mj-gamma.scope")
late_tr = cg("worktrees-gamma.slice/transient")
out, rc = gov('frozen_since[x]=1; pause_tick; echo "${#frozen_since[@]}"')
check("pause_tick freezes an mj scope that appeared mid-pause", frozen(late), "1")
check("pause_tick freezes a transient that appeared mid-pause", frozen(late_tr), "1")
check("pause_tick logs it", "PAUSE|froze worktrees-gamma.slice/mj-gamma.scope" in gov_log(),
      True)
check("pause_tick hands every scope to the pause", out, "0")
check("pause_tick never touches the fleet or a claude scope",
      (frozen(fleet), frozen(claude)), ("0", "0"))

# The loop wiring, which the seam cannot run: the pause branch must come
# before the duties, and must skip them.
src = GOV.read_text()
pause_at = src.find("  if kx_paused; then\n    if [ \"$paused_seen\" = 0 ]")
duties_at = src.find('  case "$state" in\n    NORMAL)')
check("the loop's pause branch exists and precedes the duties",
      0 < pause_at < duties_at, True)
check("...and skips them", "maybe_sweep\n    pause_tick\n    brake_prune\n    sleep \"$INTERVAL\"; continue"
      in src, True)

# ---------------------------------------------------------------------------
# 6. `on`: ledger first, flag second, then the FULL thaw -- the governor's own
#    pre-pause leaf included. Backdate the pause so the ledger arithmetic is
#    visible: 50 s of this pause on top of 7 s of earlier ones.
(SEM / "paused").write_text(f"{int(time.time()) - 50}\n")
(SEM / "paused-total").write_text("7\n")
r = kx("on")
check("on exits 0", r.returncode, 0)
check("on clears the flag", (SEM / "paused").exists(), False)
total = int((SEM / "paused-total").read_text())
check("on adds this pause to the ledger", 57 <= total <= 60, True)
check("on thaws mj scopes", (frozen(mj), frozen(late)), ("0", "0"))
check("on thaws transient parents", (frozen(wt_transient), frozen(ag_transient)),
      ("0", "0"))
check("on thaws the governor's pre-pause leaf too", frozen(gov_leaf), "0")
check("fleet still untouched", frozen(fleet), "0")

r = kx("on")
check("on when not paused is a no-op", (r.returncode, "not paused" in r.stdout),
      (0, True))
r = kx("status")
check("status after resume", "builds running" in r.stdout, True)

# ---------------------------------------------------------------------------
# 7. A refused freeze is LOUD and fails the command: a pause that silently
#    missed a build is a build eating the CPU the user just asked for.
(mj / "cgroup.freeze").chmod(0o444)
r = kx("off")
check("a refused freeze exits non-zero", r.returncode, 1)
check("...naming the cgroup still running",
      "FAILED" in r.stderr and "mj-alpha.scope" in r.stderr, True)
(mj / "cgroup.freeze").chmod(0o644)
kx("on")

check("usage error on an unknown verb", kx("sideways").returncode, 2)


def dump():
    print("last stdout:", r.stdout)
    print("last stderr:", r.stderr)
    print("governor log:", gov_log())


summary(cleanup_dir=BASE, extra_on_fail=dump)
