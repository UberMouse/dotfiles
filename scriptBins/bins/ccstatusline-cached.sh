# ccstatusline-cached: Claude Code's statusLine command, serving each
# session's rendered line from a short per-session cache.
#
# WHY. Claude Code re-runs the statusLine command on every update in EVERY
# session -- background agent sessions nobody is watching included -- and
# ccstatusline is a Node program whose context-length widget re-reads the whole
# session transcript each render. Measured 2026-11-27: ~0.2 s CPU per render on
# a 1.4 MB transcript, 1.6-2 s on a 272 MB agent transcript, plus ~0.5 s of
# kernel time for git-changes inside a kawaka worktree. A 120 s bpftrace of the
# agents fleet logged 18 renders at ~0.87 s CPU each. Nothing on the line needs
# to be fresher than this TTL (taylorl's call: 30 s), so a hit costs a stat and
# a cat instead of a Node cold start.
#
# CONTRACT. stdin is Claude Code's status JSON; stdout is the line. The cache is
# keyed on its session_id and holds ccstatusline's exact output bytes. A failed
# or empty render is NEVER cached (its output and exit code pass straight
# through), so a transient failure cannot pin a blank or broken line for a whole
# TTL. Input without a usable session_id bypasses the cache entirely.
#
# Overrides (the test suite uses all three): CCSL_BIN, CCSL_CACHE_DIR,
# CCSL_CACHE_TTL (seconds). Cache files live on the runtime tmpfs, so they are
# a few hundred bytes each and gone at logout; nothing prunes them sooner.

ttl=${CCSL_CACHE_TTL:-30}
dir=${CCSL_CACHE_DIR:-${XDG_RUNTIME_DIR:-/tmp}/ccstatusline-cache}
bin=${CCSL_BIN:-ccstatusline}

input=$(cat)

# A regex rather than jq: this runs on every refresh, and the point of the
# wrapper is to start nothing on a hit. The character class doubles as the
# path-safety check for the cache filename.
key=
if [[ $input =~ \"session_id\"[[:space:]]*:[[:space:]]*\"([A-Za-z0-9._-]+)\" ]]; then
  key=${BASH_REMATCH[1]}
fi
if [[ -z $key || $key == . || $key == .. ]]; then
  exec "$bin" < <(printf '%s' "$input")
fi

file=$dir/$key
if [[ -f $file ]]; then
  printf -v now '%(%s)T' -1
  mtime=$(stat -c %Y -- "$file" 2>/dev/null) || mtime=0
  if ((now - mtime < ttl)); then
    cat -- "$file"
    exit 0
  fi
fi

# No -m: the parent is the private (0700) runtime dir.
mkdir -p -- "$dir"
tmp=$(mktemp -- "$dir/.$key.XXXXXX")
# A cold render can take seconds (see WHY), long enough for Claude Code to
# abandon and kill this command mid-render; without the trap every such kill
# leaves a temp file behind. After the mv below the rm is a no-op.
trap 'rm -f -- "$tmp"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
printf '%s' "$input" | "$bin" >"$tmp"
rc=$?
if ((rc == 0)) && [[ -s $tmp ]]; then
  # Rename is atomic, so a concurrent render of the same session never reads a
  # half-written line; the last writer simply wins.
  mv -f -- "$tmp" "$file"
  cat -- "$file"
  exit 0
fi
cat -- "$tmp"
rm -f -- "$tmp"
exit "$rc"
