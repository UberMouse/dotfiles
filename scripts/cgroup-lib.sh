# shellcheck shell=bash
# cgroup-lib -- the helpers cgroup-governor.sh and cgroup-pressure-monitor.sh
# used to carry as byte-identical copies. SOURCED, never executed (hence no
# shebang; the directive above tells shellcheck the dialect). kx-build-slot
# sources it too, for wt_key and the pool path (CGLIB pinned by
# scriptBins/default.nix, same reason as below).
#
# The consumers are systemd units whose ExecStart interpolates a SINGLE FILE
# into the store (`${pkgs.bash}/bin/bash ${./scripts/x.sh}`), so `dirname
# "$0"` does not land next to this file in production -- cgroups.nix passes
# CGLIB=<store path of this file> in each unit's Environment, and the
# consumers fall back to the sibling path for local runs and the test suites:
#
#   . "${CGLIB:-$(dirname "$0")/cgroup-lib.sh}" || exit 1
#
# Everything here obeys the governor's FORK BUDGET (see its header): no
# command substitution, no external tools on the detection path; helpers set
# GLOBALS instead of echoing.
#
# The duplication this file removes was real risk, not tidiness -- the PSI
# parser encodes the 10# octal trap, and the governor test suite used to run
# BOTH copies through the same fixtures purely to detect a one-sided fix.
# shellcheck disable=SC2034  # the globals are consumed by the sourcing scripts

# Uid-derived cgroup paths, as globals. One construction site for the pool
# path PER LANGUAGE, not repo-wide: wt-cgroup-status.sh, claude-agents-reattach.sh,
# cgroup-thaw-all.sh and wt-cgroup-i3status.py each build the same default path
# themselves, every one beside its own KX_POOL override -- which is what the
# lint tripwire actually enforces. A slice rename is therefore a mechanical
# sweep over the KX_POOL sites the tripwire pins, not an edit in this one file.
kx_cgroup_paths() {
  U=$(id -u)
  UNAME=$(id -un)
  USERSLICE="/sys/fs/cgroup/user.slice/user-$U.slice"
  USERAT="$USERSLICE/user@$U.service"
  POOL="${KX_POOL:-$USERAT/worktrees.slice}"
}

# The freeze-target leaves of ONE worktrees-*.slice, into a global array.
# Exactly two shapes, and only these two: the mj-<name>.scope build daemons,
# and the `transient` leaf the governor migrates agent-spawned test/browser
# workers into (sweep_transient). Never `fleet`, never claude-*.scope -- live
# agents are reclaimed from, not paused.
#
# The governor (list_build_scopes) and cgroup-thaw-all (the ExecStopPost
# sweep that survives SIGKILL) used to hand-duplicate this glob pair. That
# duplication was a standing hazard, not tidiness: the moment the governor
# grows a new freezable shape that thaw-all's copy lacks, a SIGKILLed
# governor leaves that scope frozen FOREVER -- a hung build with no
# self-correction, the one failure the whole freeze-safety design exists to
# rule out. One definition, both consumers.
#
# `transient` is a PARENT since 2026-09-23: one child leaf per worktree
# (transient/<worktree>), so the concurrency cap can hold one agent's test run
# while another's proceeds -- as a single leaf it could only freeze every
# agent job or none. The parent stays in the list for two reasons: the stall
# brake freezes it WHOLE (every agent job at once), and a pre-split governor
# left workers directly in it. Listing both levels is safe for thaw-all
# (thawing is idempotent); list_build_scopes only counts a cgroup holding
# pids DIRECTLY, so the parent never double-counts its children there.
#
# Globs expand HERE, at call time, so callers that want empty matches elided
# set nullglob first (both consumers do). "$1"/transient has no glob
# character and always survives expansion; the callers' existing
# `[ -e .../cgroup.freeze ]` guard drops a slice that has no such leaf.
# `transient/*/` matches directories only (the parent's cgroup.* files are
# not children); the trailing slash is stripped so paths compare equal to the
# ones sweep_transient writes.
#
# DEV-SERVER LEAF (2026-11-27). A `kx-build-slot --resident-self` job -- a dev
# server, which serves rather than returns -- lives in
# transient/<worktree>.server, a SIBLING of that worktree's build leaf: cgroup
# v2's no-internal-process rule forbids a child under a leaf holding pids, and
# the server needs a leaf of its own to carry its own memory.high (DEV-SERVER
# CAP in kx-build-slot). `transient/*/` above already covers it, so the manual
# pause and thaw-all treat it like any leaf, and the stall brake still takes it
# with the whole parent. The one consumer that must tell it apart is the
# governor's duty B (heavy_filter): rotating a server through the concurrency
# cap buys nothing, since it never finishes, and freezes it under the very
# tests talking to it. wt_key's charset admits dots, so a worktree literally
# named `<x>.server` would share the shape -- accepted, none exists.
KX_SERVER_LEAF_SUFFIX=".server"
FREEZE_TARGETS=()
kx_freeze_targets() {
  FREEZE_TARGETS=( "$1"/mj-*.scope "$1"/transient "$1"/transient/*/ )
  FREEZE_TARGETS=( "${FREEZE_TARGETS[@]%/}" )
  return 0
}

# THE MANUAL PAUSE (`kx-builds off` / `kx-builds on`). One definition of its
# on-disk contract, read by every party that must honour it:
#
#   $SEM_DIR/paused        exists = builds are paused; content = the epoch
#                          second the pause began.
#   $SEM_DIR/paused-total  cumulative seconds of every FINISHED pause (one
#                          integer). Only grows; kx-builds on adds each pause
#                          to it BEFORE removing the flag.
#
# kx-builds is the only writer. Readers:
#   - kx-build-slot    admits nothing while paused, and subtracts paused time
#                      from its timeout clock (kx_paused_secs). It must: it
#                      sits in a transient leaf while it waits (ACCOUNTING
#                      HOME), so it is FROZEN with the builds, and on thaw its
#                      wall clock reads the whole pause as waiting -- every
#                      queued job would hit its timeout at once and run
#                      UNGATED, the exact stampede the pause was meant to
#                      prevent.
#   - cgroup-governor  re-freezes targets that appear mid-pause
#                      (kx_pause_freeze_all) and never thaws while paused.
#   - cgroup-thaw-all  refuses while paused (a governor restart during a switch
#                      runs it as ExecStopPost).
#   - the i3 bar and wt-cgroup-status (existence only).
#
# The ledger's one race (kx-builds on has added this pause to the total but not
# yet removed the flag) OVER-counts paused time, which makes a waiter wait
# longer, never fail open sooner. The order of those two writes is what makes
# that true; do not swap it.
#
# $1 = the semaphore directory; default is the one kx-build-slot uses. Needs
# $U from kx_cgroup_paths for the fallback, which keeps this fork-free.
PAUSE_FLAG=""
PAUSE_TOTAL=""
kx_pause_paths() {
  local dir="${1:-${KX_BUILD_SEM_DIR:-${XDG_RUNTIME_DIR:-/run/user/${U:-$(id -u)}}/kx-build-sem}}"
  PAUSE_FLAG="$dir/paused"
  PAUSE_TOTAL="$dir/paused-total"
}

kx_paused() { [ -n "$PAUSE_FLAG" ] && [ -e "$PAUSE_FLAG" ]; }

# Total seconds builds have spent paused, as of $1 (epoch seconds): every
# finished pause plus the running one. A client takes it once when it starts
# waiting and again each pass; the difference is the paused time to exclude.
# Fork-free (`read` builtins). Garbage reads as 0 -- for the running pause that
# under-counts, but a flag with no readable start can only come from a writer
# killed between create and write, and kx-builds writes it atomically.
PAUSED_SECS=0
kx_paused_secs() {  # now -> PAUSED_SECS
  local total="" since=""
  read -r total 2>/dev/null < "$PAUSE_TOTAL" || total=0
  case "$total" in '' | *[!0-9]*) total=0 ;; esac
  PAUSED_SECS=$total
  if kx_paused; then
    read -r since 2>/dev/null < "$PAUSE_FLAG" || since=""
    case "$since" in
      '' | *[!0-9]*) ;;
      *) [ "$1" -gt "$since" ] && PAUSED_SECS=$(( total + $1 - since )) ;;
    esac
  fi
  return 0
}

# What a pause freezes: each slice's mj-*.scope build daemons and its WHOLE
# `transient` parent -- the stall brake's pair (list_brake_targets). The parent,
# not its per-worktree children: a cgroup is frozen while ANY ancestor is, so one
# write holds every leaf in it, including leaves created during the pause (a
# kx-build-slot job placing itself, a governor sweep migrating a worker). Never
# `fleet`, never claude-*.scope: a pause stops BUILDS, not agents.
#
# Freezes every target not already frozen, empty ones included -- an empty
# `transient` is exactly where the next job will be placed. Results in
# PF_FROZEN (paths newly frozen) and PF_FAILED (paths whose write was refused).
# Fork-free: the governor calls it every tick while paused.
PF_FROZEN=()
PF_FAILED=()
kx_pause_freeze_all() {  # pool
  local sl sc f
  PF_FROZEN=(); PF_FAILED=()
  shopt -s nullglob
  for sl in "$1"/worktrees-*.slice; do
    for sc in "$sl"/mj-*.scope "$sl/transient"; do
      [ -e "$sc/cgroup.freeze" ] || continue
      f=""
      # `|| [ -n "$f" ]`: a value with no trailing newline (anything a script
      # wrote with printf, as every writer here does) makes read fail at EOF
      # while still filling $f.
      { read -r f || [ -n "$f" ]; } 2>/dev/null < "$sc/cgroup.freeze" || continue
      [ "$f" = 1 ] && continue
      if printf '1' > "$sc/cgroup.freeze" 2>/dev/null; then
        PF_FROZEN+=("$sc")
      else
        PF_FAILED+=("$sc")
      fi
    done
  done
  shopt -u nullglob
  return 0
}

# Which worktree a worker belongs to, as a cgroup-safe leaf name: the key of
# its transient/<worktree> leaf. The cwd is asked first (a jest worker's cwd
# is the package dir INSIDE its worktree), then the argv (node's script path
# usually names the worktree too); the last `.claude/worktrees/<name>`
# component wins, because worktrees nest and the innermost one is the job's
# own. Anything unkeyable shares `misc`.
#
# TWO CONSUMERS, ONE KEY: the governor's sweep_transient (migrating workers it
# finds) and kx-build-slot (placing its own job there before it allocates --
# see ACCOUNTING HOME in its header). A job keyed differently by the two would
# be split across two leaves, and the per-worktree cap would count it twice.
#
# FORK-FREE, like the rest of the sweep: bash has no readlink builtin, so the
# cwd is resolved with a builtin `cd -P` into /proc/<pid>/cwd and back. A cwd
# that has been deleted, or a pid that has exited, fails the cd and falls
# through to the argv. The name charset is pinned (and may not start with a
# dot) so no worktree name can ever spell a cgroup control file. The `cd /`
# fallback makes this UNSAFE to call in a shell whose cwd matters -- a caller
# like that runs it in a subshell, as kx-build-slot does.
WT_KEY=""
wt_key() {  # pid cmdline -> WT_KEY
  local re='/\.claude/worktrees/([A-Za-z0-9_][A-Za-z0-9._-]*)' here="$PWD"
  WT_KEY=""
  if cd -P -- "/proc/$1/cwd" 2>/dev/null; then
    [[ "$PWD/" =~ .*$re/ ]] && WT_KEY="${BASH_REMATCH[1]}"
    cd -- "$here" 2>/dev/null || cd /
  fi
  if [ -z "$WT_KEY" ] && [[ "$2" =~ .*$re ]]; then
    WT_KEY="${BASH_REMATCH[1]}"
  fi
  : "${WT_KEY:=misc}"
  return 0
}

# Reads "full ... avg10=NN.NN ..." from a PSI file into two globals:
#   PSI_TEXT  -- the value exactly as the kernel printed it, for log lines
#   PSI_CENTI -- the same number in integer hundredths, for comparisons
# Sets globals rather than echoing because `x=$(fn)` forks a subshell even
# for a builtin, and this runs two or three times per tick on the detection
# path of both consumers.
#
# The GLOBALS FAIL OPEN: an unreadable file leaves 0/0, i.e. "no pressure".
# That is deliberate and correct for the pool -- a pool cgroup that does not
# exist has no tasks in it, so there is nothing to brake -- and the callers'
# thresholds are all ">=", so 0 never trips one.
#
# The RETURN CODE does not fail open: 1 means "could not read", which the
# globals alone cannot distinguish from a genuinely calm cgroup. Callers that
# want to say so out loud (the governor's pool_blind warn-once) need that
# difference; callers that just want a number can keep ignoring it.
#
# Measured 2026-08-17: the pool slice is absent until the first worktree job
# lands, and for the 16 minutes after boot the governor logged this read
# failing every 5 s -- 190 lines saying nothing, because the `2>/dev/null`
# below used to sit AFTER the `< "$1"`. Bash applies redirections left to
# right, so the input redirect failed and printed its error before stderr had
# been redirected anywhere. Order matters here; do not swap them back.
PSI_TEXT=0
PSI_CENTI=0
psi_full_avg10() {
  local line tok i f
  PSI_TEXT=0; PSI_CENTI=0
  # `[ -r ]` is a builtin, so this costs no fork on the detection path (see
  # THE FORK BUDGET in cgroup-governor.sh). The `2>/dev/null` on the loop is
  # still load-bearing: the file can vanish between this test and the open.
  [ -r "$1" ] || return 1
  while read -r line; do
    case "$line" in full\ *) ;; *) continue ;; esac
    for tok in $line; do
      case "$tok" in
        avg10=*)
          PSI_TEXT="${tok#avg10=}"
          i="${PSI_TEXT%%.*}"; [ -n "$i" ] || i=0
          f="${PSI_TEXT#*.}"; [ "$f" = "$PSI_TEXT" ] && f=00
          f="${f}00"; f="${f:0:2}"
          # 10# forces base 10: PSI prints "08" and "09", which are invalid octal.
          PSI_CENTI=$(( 10#$i * 100 + 10#$f ))
          return 0
          ;;
      esac
    done
  done 2>/dev/null < "$1"
  return 0
}

# Resolve the DESKTOP graphical session scope (x11/wayland) for this user,
# into $DESKTOP. The desktop lives OUTSIDE the pool; its OWN PSI is the "is
# the user stalling" signal. Cached in $DESKTOP; re-resolves if the cached
# scope disappears (the session can change across logout/login).
#
# $1 is the readability probe file, because the two consumers genuinely
# differ there: the governor reads the desktop's memory.pressure, the
# monitor its io.pressure, and each should require exactly the file it will
# go on to read.
#
# Called every tick, but the cached fast path on the first line is two
# builtin tests -- fork-free -- so it costs the per-tick budget nothing. The
# forking loginctl/awk walk below runs only while the cache is cold
# (startup, logout/login), which is why it keeps its plain style.
DESKTOP=""
resolve_desktop() {
  local probe="${1:-memory.pressure}"
  [ -n "$DESKTOP" ] && [ -r "$DESKTOP/$probe" ] && return 0
  DESKTOP=""
  local sid ty sc
  if command -v loginctl >/dev/null 2>&1; then
    while read -r sid; do
      [ -n "$sid" ] || continue
      ty=$(loginctl show-session "$sid" -p Type --value 2>/dev/null)
      case "$ty" in x11|wayland) ;; *) continue ;; esac
      sc="$USERSLICE/session-$sid.scope"
      [ -r "$sc/$probe" ] && { DESKTOP="$sc"; return 0; }
    done < <(loginctl list-sessions --no-legend 2>/dev/null | awk -v u="$UNAME" '$3==u{print $1}')
  fi
  # Fallback (no loginctl): the session-*.scope with the most PIDs is the
  # graphical one (browser + tabs dwarf a headless login shell).
  local d n best="" bestn=0
  for d in "$USERSLICE"/session-*.scope; do
    [ -r "$d/cgroup.procs" ] || continue
    n=$(wc -l < "$d/cgroup.procs" 2>/dev/null); n=${n:-0}
    if [ "$n" -gt "$bestn" ] 2>/dev/null; then bestn=$n; best="$d"; fi
  done
  [ -n "$best" ] && { DESKTOP="$best"; return 0; }
  return 1
}
