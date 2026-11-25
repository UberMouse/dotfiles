# kx-builds -- pause and resume every build in the worktrees pool, by hand.
#
#   kx-builds off      stop admitting gated jobs and FREEZE every running build
#                      (CPU drops to zero; memory stays where it is)
#   kx-builds on       resume: thaw them and let the queue back in
#   kx-builds status   paused or not, since when, and what is frozen
#
# For "I need the CPU for something else for a while". A pause lasts until
# `kx-builds on`: there is no deadline, by design, and nothing else thaws it.
# The i3 bar shows ⏸ for as long as it lasts.
#
# WHAT IS FROZEN: each worktree slice's mj-*.scope build daemons and its whole
# `transient` parent (agent-spawned typechecks, jest, browsers). NOT the agents
# themselves (worktrees-agents.slice/fleet, claude-*.scope): they stay
# responsive. The cost of that: an agent's command still running in the fleet
# (not yet swept into transient) keeps its CPU, and an agent whose tool call
# sits on a frozen build sees that call time out if the pause outlasts it.
#
# WHO HONOURS IT (contract: kx_pause_paths in scripts/cgroup-lib.sh):
#   kx-build-slot    admits nothing, and excludes paused time from its timeout
#   cgroup-governor  re-freezes targets that appear mid-pause; thaws nothing
#   cgroup-thaw-all  refuses while paused (it runs on every governor restart)
#
# `on` adds this pause to the ledger BEFORE removing the flag (the order is
# load-bearing; see the lib), then runs cgroup-thaw-all, which thaws the full
# freeze-target set -- including any leaf the governor had frozen itself before
# the pause and stopped tracking during it.
#
# Env: KX_POOL (pool cgroup), KX_BUILD_SEM_DIR (semaphore dir), and
# KX_THAW_ALL (the thaw command, default cgroup-thaw-all) -- test seams.

# shellcheck disable=SC1090,SC1091  # path is env-supplied in production
. "${CGLIB:-$(dirname "${BASH_SOURCE[0]}")/../../scripts/cgroup-lib.sh}" || {
  echo "kx-builds: cannot source cgroup-lib.sh (CGLIB='${CGLIB:-}')" >&2
  exit 1
}
kx_cgroup_paths
SEM_DIR="${KX_BUILD_SEM_DIR:-${XDG_RUNTIME_DIR:-/run/user/$U}/kx-build-sem}"
kx_pause_paths "$SEM_DIR"
LOCK="$SEM_DIR/pause.lock"

pretty() { local p="${1#"$POOL"/}"; printf '%s' "${p//\\x2d/-}"; }

ago() {  # seconds -> "1h05m" / "4m12s" / "9s"
  local s="$1"
  if [ "$s" -ge 3600 ]; then printf '%dh%02dm' $((s / 3600)) $((s % 3600 / 60))
  elif [ "$s" -ge 60 ]; then printf '%dm%02ds' $((s / 60)) $((s % 60))
  else printf '%ds' "$s"; fi
}

# Every pause target and its state, for status and the post-freeze report.
count_targets() {  # -> N_FROZEN N_TOTAL RUNNING (array of unfrozen targets)
  local sl sc f
  N_FROZEN=0; N_TOTAL=0; RUNNING=()
  shopt -s nullglob
  for sl in "$POOL"/worktrees-*.slice; do
    for sc in "$sl"/mj-*.scope "$sl/transient"; do
      [ -e "$sc/cgroup.freeze" ] || continue
      N_TOTAL=$((N_TOTAL + 1))
      f=""
      { read -r f || [ -n "$f" ]; } 2>/dev/null < "$sc/cgroup.freeze" || f=""
      if [ "$f" = 1 ]; then N_FROZEN=$((N_FROZEN + 1)); else RUNNING+=("$sc"); fi
    done
  done
  shopt -u nullglob
}

cmd_off() {
  local now since
  mkdir -p "$SEM_DIR"
  exec {lk}>"$LOCK"; flock "$lk"
  now=$(date +%s)
  if kx_paused; then
    read -r since 2>/dev/null < "$PAUSE_FLAG" || since="$now"
    echo "kx-builds: already paused ($(ago $((now - since))) ago); re-asserting the freeze"
  else
    # Atomic: a reader must never see the flag without its start time.
    printf '%s\n' "$now" > "$PAUSE_FLAG.tmp.$$" && mv -f "$PAUSE_FLAG.tmp.$$" "$PAUSE_FLAG"
  fi
  # The flag is down BEFORE the freeze, so no job is admitted in between.
  [ -d "$POOL" ] || { echo "kx-builds: paused (no pool yet, nothing running to freeze)"; return 0; }
  kx_pause_freeze_all "$POOL"
  local sc
  # shellcheck disable=SC2153  # PF_* are kx_pause_freeze_all's results (cgroup-lib.sh)
  for sc in "${PF_FROZEN[@]}"; do echo "  froze   $(pretty "$sc")"; done
  for sc in "${PF_FAILED[@]}"; do echo "  FAILED  $(pretty "$sc") - write to cgroup.freeze refused, still RUNNING" >&2; done
  count_targets
  echo "kx-builds: builds PAUSED - ${N_FROZEN}/${N_TOTAL} build cgroup(s) frozen. 'kx-builds on' resumes."
  [ "${#PF_FAILED[@]}" -eq 0 ] || return 1
}

cmd_on() {
  local now since total
  if ! kx_paused; then
    echo "kx-builds: not paused; nothing to resume"
    return 0
  fi
  exec {lk}>"$LOCK"; flock "$lk"
  now=$(date +%s)
  read -r since 2>/dev/null < "$PAUSE_FLAG" || since="$now"
  case "$since" in '' | *[!0-9]*) since="$now" ;; esac
  read -r total 2>/dev/null < "$PAUSE_TOTAL" || total=0
  case "$total" in '' | *[!0-9]*) total=0 ;; esac
  # LEDGER FIRST, FLAG SECOND (kx_pause_paths): the window between the two
  # over-counts paused time, which only ever makes a waiter wait longer.
  printf '%s\n' $((total + now - since)) > "$PAUSE_TOTAL.tmp.$$" \
    && mv -f "$PAUSE_TOTAL.tmp.$$" "$PAUSE_TOTAL"
  rm -f "$PAUSE_FLAG"
  echo "kx-builds: resuming after $(ago $((now - since)))"
  "${KX_THAW_ALL:-cgroup-thaw-all}"
}

cmd_status() {
  local now since
  now=$(date +%s)
  count_targets
  if kx_paused; then
    read -r since 2>/dev/null < "$PAUSE_FLAG" || since="$now"
    echo "builds PAUSED for $(ago $((now - since))) - ${N_FROZEN}/${N_TOTAL} build cgroup(s) frozen"
    local sc
    # A target the pause has not caught: the governor re-asserts within a tick,
    # so one that STAYS here means the governor is not running.
    for sc in "${RUNNING[@]}"; do echo "  still running: $(pretty "$sc") (governor re-freezes within a tick; if it persists, run 'kx-builds off' again)"; done
  else
    echo "builds running - ${N_FROZEN}/${N_TOTAL} build cgroup(s) frozen (by the governor, if any)"
  fi
}

case "${1:-status}" in
  off | pause | stop) cmd_off ;;
  on | resume | start) cmd_on ;;
  status) cmd_status ;;
  -h | --help)
    while IFS= read -r line; do
      case "$line" in '# kx-builds'*) hdr=1 ;; esac
      [ -n "${hdr:-}" ] || continue
      case "$line" in '#'*) line="${line#\#}"; printf '%s\n' "${line# }" ;; *) break ;; esac
    done < "$0"
    ;;
  *) echo "usage: kx-builds off|on|status" >&2; exit 2 ;;
esac
