# Resource-pool policy for Claude Code worktree builds and the agents fleet:
# the worktrees.slice pool, its agents subslice, the claude-ui slice, and the
# three services that govern them (pressure monitor, governor, semaphore
# controller). Split out of home.nix 2026-08-07 — this is a self-contained
# subsystem, and it was 55% of that file. The MEMORY NUMBERS live in
# ./memory-policy.nix, shared with the desktop floor in nixos.nix.
{
  pkgs,
  lib,
  unstable-pkgs,
  ...
}:
let
  memory = import ./memory-policy.nix;
  # Hardware facts (root disk, core count): one declaration site, see the
  # file's header for why these must never be restated inline.
  facts = import ./host-facts.nix;

  # The CPU partition: the top `desktopCores` CPUs are kept free of the pool
  # (worktrees.slice AllowedCPUs), and the pool's quota is the rest. One
  # number, so the quota and the cpuset cannot disagree about the split.
  desktopCores = 4;
  poolCores = facts.cpuCores - desktopCores;

  # Append-forever logs in the forensic state dir get size-capped at service
  # start (Restart=always means this runs on every reboot/deploy): 10 MiB,
  # then one rotated generation, which the tmpfiles age rule below eventually
  # reaps. Rotation-at-start is deliberately crude -- these grow ~10 MB/month,
  # and the state dir's whole value is being readable during an incident,
  # which a multi-year log defeats.
  rotateLog =
    name:
    "${pkgs.bash}/bin/bash -c '"
    + "f=%h/.local/state/cgroup-pressure/${name}; "
    + "[ -f \"$f\" ] && [ \"$(${pkgs.coreutils}/bin/stat -c%%s \"$f\")\" -gt 10485760 ] "
    + "&& ${pkgs.coreutils}/bin/mv -f \"$f\" \"$f.1\" || true'";
in
{
  # Claude Code worktree build-daemon resource pool (monorepo-jobs).
  #
  # Global resource pool shared by every worktree's build work. The
  # worktree-setup hook places each worktree's `mj watch` daemon -- and adopts
  # the whole Claude session (claude-<name>.scope) via cgroup ancestry -- into
  # that worktree's OWN slice (worktrees-<name>.slice), a child of this pool, so
  # EVERYTHING the session spawns (Grep tool, MCP, subagents, builds) is budgeted.
  # cgroup v2 hierarchy enforces:
  #   * this pool's caps are a hard ceiling on the WHOLE subtree (all worktrees
  #     combined) -> the OS always keeps headroom;
  #   * each worktree slice's equal weight shares this pool fairly (one busy
  #     worktree gets it all; several busy split it evenly; idle ones cost
  #     nothing), and a worktree's daemon + ad-hoc runs share its single share.
  #
  # Machine-specific policy (core count from host-facts.nix, memory numbers
  # from memory-policy.nix). To re-budget, change those files. The committed
  # hook hardcodes no numbers of its own and no-ops entirely if this slice is
  # absent.
  systemd.user.slices.worktrees = {
    Unit = {
      Description = "Claude Code worktree build-daemon resource pool (monorepo-jobs)";
      Documentation = "file:.claude/hooks/worktree-setup.sh";
    };
    Slice = {
      # Hard CPU ceiling on the whole subtree: all but `desktopCores`, derived
      # from host-facts.nix. This is a BANDWIDTH cap (cpu.max), and on its own
      # it reserves no core for anybody: the pool may run on every CPU until
      # the period's quota is spent, so a saturated pool still has 3-4
      # runnable threads queued on the very core Xorg wakes up on.
      CPUAccounting = true;
      CPUQuota = "${toString (poolCores * 100)}%";

      # ...so the RESERVATION is a cpuset: the pool may only be scheduled on
      # the low `poolCores` CPUs, and the top `desktopCores` never carry a
      # build or agent thread. Nothing else is pinned -- the desktop, nix-daemon
      # and the control plane keep all CPUs, and since every vCPU shares one
      # L3 the wakeup path finds the idle reserved cores on its own. Measured
      # 2026-11-27, alternating 20 s windows at equal pool load (pool at its
      # quota, machine 75-85% busy): Xorg/i3 run-queue wait per wakeup
      # 2701 -> 148, 3429 -> 325 and 293 -> 38 us (8-20x), session scope cpu
      # PSI full 23.2% -> 1.4% in the worst round, for ~1-2 cores of pool
      # throughput. The weights below (and the session scope's in nixos.nix)
      # had already been tuned and left the desktop at 7 ms per wakeup: weight
      # decides who gets THROUGHPUT, not who gets the core NOW. Needs `cpuset`
      # delegated to user@.service (nixos.nix), or systemd drops this silently.
      # CPUQuota stays alongside: on exactly poolCores CPUs it can no longer
      # bind, but build-semaphore-controller's CpuMeter reads the pool's CPU
      # budget from cpu.max.
      AllowedCPUs = "0-${toString (poolCores - 1)}";

      # ...and below the quota, YIELD to everything outside the pool. The quota
      # is a fixed ceiling: it reserves cores whether or not anything wants
      # them, and gives nothing extra when the desktop wants MORE than the
      # reserve. A low weight covers that gap without a control loop -- it is
      # work-conserving (an idle desktop still hands the pool its whole quota)
      # and acts at scheduler granularity, not on a governor tick. At par
      # (100, the default, until 2026-11-17) a saturated pool split contended
      # cores evenly with app.slice; at 30 the outside sibling wins ~3:1. 30
      # matches systemd's own background.slice -- builds are background work.
      # Three limits on what this buys:
      #   * it ranks the pool only against its SIBLINGS in user@.service
      #     (app/session/claude/background slices). nix-daemon (system.slice)
      #     and machine.slice compete at the root against user.slice as a
      #     whole, so a nix build is not out-ranked by this.
      #   * THE DESKTOP IS NOT ONE OF THOSE SIBLINGS. Xorg, i3, Slack and
      #     nearly every browser process live in the logind session-<N>.scope,
      #     which sits beside the WHOLE of user@<uid>.service under
      #     user-<uid>.slice; only a browser's first launcher process lands in
      #     app.slice. So against the desktop this weight did nothing: measured
      #     2026-11-24, a week after it shipped, the session scope ran cpu
      #     full avg300=22% while claude-ui (weighted) sat at 3%. The desktop's
      #     edge is therefore granted on the SCOPE, by desktop-memory-protect
      #     in nixos.nix (CPUWeight there), not by anything in this file.
      #   * the agents fleet lives INSIDE the pool, so under desktop load the
      #     interactive agent sessions yield along with the builds. That is the
      #     intended order (desktop > agents), not a side effect.
      # The dynamic-quota alternative (shrink cpu.max as outside load rises)
      # was weighed the same day and held back: try this first.
      CPUWeight = 30;

      # Soft memory throttle. This 27 GiB host is memory-OVERSUBSCRIBED when a
      # browser + N parallel worktree builds run (fleet working set ~14 GiB), so
      # this one number seesaws between two failure modes and neither fully wins:
      #   * too HIGH (16G): a peak exhausts global RAM, the kernel reclaims and
      #     swaps out Xorg -> brief whole-machine FREEZE (memory PSI full ~25%,
      #     cpu PSI full 0% -- CPU is never the problem);
      #   * too LOW (12G): the pool sits at its ceiling in perpetual reclaim-
      #     throttle, every allocation gets a penalty delay -> everything CRAWLS
      #     (memory PSI full ~32%, high breached 1700+ times).
      # 20G/22G was tried 2026-07-17..07-21 as a THROUGHPUT bet (let the pool hold
      # more resident now that memory.min=8G stops Xorg being the reclaim victim).
      # REVERTED to 16G/18G 2026-07-21 on decisive evidence: at a 20G ceiling the
      # pool's `memory.events high` counter read **0** in every single forensic
      # snapshot -- the throttle NEVER fired, not once. On a 27 GiB box that also
      # owes the desktop an 8 GiB floor, the machine runs out of RAM at ~19G pool
      # usage, i.e. BEFORE the pool can reach its own limit. A ceiling above what
      # the box can physically deliver is not a limit at all, so global reclaim
      # won the race every time and the desktop paid for it in allocation latency
      # (7 stalls, desktop memory PSI full 13-40%, free RAM 172-525 MiB). At 16G
      # that same counter logged 16000-24000 events per incident -- that is the
      # pool absorbing its own pressure, which is the entire point.
      #
      # 18G/20G FROM 2026-08-06, and the margin is the whole argument. The run-out
      # point is (MemTotal - the desktop's 8G floor): on the 27 GiB figure above
      # that is ~19G, which is why a 20G ceiling could never fire. This host
      # actually reports MemTotal 29.19 GiB (the "27 GiB" above was always
      # approximate), so run-out sits at ~21.2G and an 18G ceiling keeps ~3.2 GiB
      # of margin beneath it -- the throttle can still engage before global
      # reclaim does, which is exactly what 20G lost. It is a smaller margin than
      # 16G bought, so this is the loosest setting the box can take, not a step on
      # the way to a looser one. The 20G/22G revert above stands as the warning.
      #
      # HONESTY ABOUT WHY IT WAS SET: this was applied in anticipation of a VM RAM
      # increase that had NOT yet landed. MemTotal was still 29.19 GiB at the time
      # (unchanged, no offline memory blocks, vmw_balloon loaded but delivering
      # nothing -- VMware needs a power-off, not a reboot). So the margin arithmetic
      # above is for the SMALL box, deliberately: it has to hold on 29.19 GiB, and
      # it gets roomier, not tighter, once the extra RAM appears.
      #
      # THE TEST IS UNCHANGED and it is the one this comment has always specified:
      # watch `memory.events high`. Non-zero after a build storm means the pool is
      # absorbing its own pressure. A reading of 0 means the ceiling has gone loose
      # again and this change should be reverted to 16G/18G, exactly as 20G was.
      #
      # MemoryMax MOVES WITH IT, and must. At MemoryHigh=MemoryMax there is no
      # throttle band at all: the pool would step from unthrottled straight to an
      # OOM kill with no reclaim zone between them, deleting the very mechanism the
      # paragraphs above credit for keeping stalls in-pool. 20G preserves the same
      # 2 GiB backstop gap that 16G/18G had.
      #
      # The "16G freezes / 12G crawls" seesaw recorded above is now stale on BOTH
      # ends: the 16G freeze predates memory.min=8G (2026-07-17), and the 12G crawl
      # was a live set-property trial (never committed -- git only ever had 16G or
      # 20G) that predates both memory.min AND the kswapd headroom added 07-21
      # (watermark_scale_factor 125->300, see nixos.nix). Both of those change what
      # happens when the pool throttles: it now reclaims into zram against a box
      # with a real free-page buffer, instead of against one already at the wall.
      # 16 + 8 = 24 on 27 GiB leaves genuine headroom for kernel + page cache.
      #
      # MemoryMax=20G is the runaway backstop: a pathological fleet gets one
      # OOM-killed build (contained in-pool; earlyoom already prefers build
      # workers) rather than the whole box swapping to death.
      # cgroup-pressure-monitor.service captures forensics + auto-diagnoses each
      # remaining stall so we keep tuning from data. Watch `memory.events high`:
      # if it is 0 after a build storm, the ceiling is too loose again.
      #
      # 2026-09-04 -- READ THE NUMBERS ABOVE AS HISTORY, NOT AS CONFIG. Every
      # figure in the narrative above is hand-copied, and it had already rotted
      # before this note: the prose argues for "18G/20G" while the values had
      # since moved to 16G/18G. THE VALUES LIVE IN memory-policy.nix, which is
      # why the two lines below interpolate rather than restate -- do not
      # re-copy a cap into this comment, and when the narrative and the policy
      # file disagree, the policy file is right.
      #
      # On 2026-09-04 they dropped to 15G/17G. Not because the ceiling went loose -- `memory.events
      # high` ran to 39205 in a day, the opposite failure -- but because the
      # MARGIN term beneath it was undersized: measured 2026-09-04 at p90 3.2G
      # net of reclaimable slab against a 3G budget, so the partition balanced
      # at exact equality while over-subscribing the box in ~30% of samples.
      # The gigabyte came from here because it was the only term with slack, and
      # it cost no build slots (KX_SEM_CEIL stayed at 8; see below). The VM's
      # growth to ~34G on 2026-10-20 gave two gigabytes back (memory-policy.nix).
      # MemoryMax follows, keeping the 2 GiB backstop gap the argument above
      # depends on. See docs/notes/2026-09-04-desktop-memory-stalls.md.
      #
      # 2026-09-17 -- MemoryHigh is the ceiling with NO balloon held. The
      # governor lowers the live memory.high by the hypervisor balloon, down to
      # poolHighFloorG, and raises it back once the balloon has stayed smaller
      # (cgroup-governor.sh, ceiling_target). Read `memory.high` below this
      # value as that mechanism, logged `CGGOV|CEILING|`, not as drift.
      MemoryAccounting = true;
      MemoryHigh = memory.poolHigh;
      MemoryMax = memory.poolMax;

      # Hard write cap on the pool's disk I/O. This host's I/O scheduler is
      # mq-deadline, which IGNORES io.weight (only BFQ honours it) -- so an
      # ABSOLUTE io.max is the only thing that actually bounds a parallel-build
      # I/O storm (an io PSI full ~42% stall was traced to exactly this: builds
      # saturating the virtual-disk queue while Xorg waits behind them). Validated
      # live that this throttles BUFFERED writes too (ext4 cgroup-writeback),
      # which is what builds do -- unlike io.weight. 200 MB/s leaves virtual-disk
      # queue headroom; io.latency=50ms on the graphical session scope (nixos.nix)
      # gives Xorg's I/O priority on top. The root disk (host-facts.nix) is
      # SSD-backed on the host (the VM misreports rotational=1). Tune from
      # cgroup-pressure-monitor snapshots.
      IOAccounting = true;
      IOWriteBandwidthMax = "${facts.rootDisk} 200M";
    };
  };

  # Container slice for the Claude background-agent fleet, a child of the pool
  # above. NOT a throttle: it carries no MemoryHigh of its own, so the fleet is
  # governed only by the pool's own high (and the desktop's memory.min floor).
  # It exists to (a) give the fleet a distinct, observable bucket under the pool
  # -- the "agents" line in wt-cgroup-status -- and (b) be the placement target
  # for claude-agents-reattach, which re-homes the cc-daemon and every worker it
  # forks into worktrees-agents.slice/fleet.
  #
  # WHY NO CAP (history). A 4G MemoryHigh lived here 2026-07-21..07-24 to page
  # out idle `claude bg-spare` standby heaps (~1.8 GB of a dozen cold spares)
  # without costing build speed -- back when this slice held ONLY agent standby.
  # It was removed 2026-07-24 once the design changed to run the *active* fleet
  # here: the cc-daemon + live agents + their MCP servers + agent-spawned
  # monorepo-jobs build daemons, all re-homed by claude-agents-reattach. Against
  # that ~7-8 GB active working set the 4G soft cap pinned the slice at its
  # ceiling -- memory PSI full ~60%, 38k high-breach events, 2.3 GB forced into
  # swap -- so the fleet crawled while the pool above it sat at only 4 of 16 GB.
  # A sub-cap below the pool is the wrong tool once agents ARE the pool's primary
  # tenant: the pool's own high is the single agent+build budget, and its
  # MemoryMax still backstops a runaway subtree with one contained OOM.
  #
  # The `claude agents` UI is deliberately kept OUT of this slice (and the whole
  # pool) so it stays responsive under memory pressure; only the daemon and the
  # work it invokes live here. Fork inheritance means that split cannot be
  # inherited from an out-of-pool UI, so claude-agents.sh pulls the daemon in
  # once at launch via claude-agents-reattach. See both scripts for the details.
  #
  # CPU. The fleet is the pool's INTERACTIVE tenant, and until 2026-09-11 it
  # competed at par with twelve-worker typechecks -- the same bug the claude-ui
  # slice below documents, one level down and worse, because there were TWO
  # distinct faults:
  #
  #   * `cpu` was never DELEGATED into the pool. The pool declares CPUAccounting
  #     + CPUQuota, which enables `cpu` in its PARENT's subtree_control, but no
  #     pool CHILD declared any cpu property -- so worktrees.slice's own
  #     subtree_control read "memory pids" and NO worktree slice had a cpu.weight
  #     file at all. The pool's comment above promises "each worktree slice's
  #     equal weight shares this pool fairly"; with the controller off that
  #     promise was VOID -- CFS saw one FLAT group of ~630 tasks and shared by
  #     THREAD COUNT, so a build spawning a worker per core outranked an
  #     interactive agent session 12:1 and one busy worktree could starve
  #     another. Declaring a cpu property on a CHILD is what makes systemd
  #     enable the controller in every ancestor, which is why this stanza --
  #     not the pool's -- is what repairs the pool's own promise. Asserted by
  #     scripts/lint-tripwires.py, the only thing standing between that promise
  #     and a silent revert to one flat group: nothing about a missing
  #     subtree_control entry is observable from the pool's own declaration,
  #     which is exactly how it went unnoticed. The suites cannot cover it --
  #     the script-tests sandbox copies only scripts/ and scriptBins/bins/, so
  #     no *.test.py can read this file.
  #   * even once delegated, weight 100 is par with a build. Measured
  #     2026-09-11: the fleet averaged 2.70 of the pool's 12 cores (46% of all
  #     pool CPU, 447 of 629 pids) while the pool paid 3.17 CORE-HOURS of
  #     CPUQuota hard-stops in 3.97h of uptime (nr_throttled 16777/138599
  #     periods). A quota stop freezes the WHOLE subtree until the next quota
  #     period boundary -- systemd's default, NOT pinned here, so don't restate
  #     its length; it was observed changing under us on the very switch that
  #     landed this stanza -- so every interactive agent session froze alongside
  #     the builds, which is what "the box is crawling while top shows 60%
  #     idle" was.
  #
  # 300 = three build worktrees' worth. Against the 7 sibling worktree slices
  # live that day it floors the fleet at 300 of their combined 1000, i.e. 30% of
  # the quota -- above its measured 2.70 cores, so it can never be starved --
  # while builds keep the majority. Deliberately NOT claude-ui's 5000: that
  # slice holds one ~200 MB TUI whose demand is negligible, so a 50:1 edge
  # there costs builds nothing, whereas a 447-pid fleet at 5000 would squeeze
  # build admission to near zero on a burst. CPUWeight remains the right
  # instrument for the reason spelled out below -- work-conserving, so an idle
  # fleet still hands the builds the whole pool.
  systemd.user.slices."worktrees-agents" = {
    Unit = {
      Description = "Claude agents fleet (worktrees pool child)";
      Documentation = "file:scriptBins/bins/claude-agents-reattach.sh";
    };
    Slice = {
      MemoryAccounting = true;
      CPUAccounting = true;
      CPUWeight = 300;
    };
  };

  # Home for the `claude agents` FleetView TUI itself. Keeping it OUT of the pool
  # (above) stops it being memory-throttled, but exemption is not priority, and
  # 2026-07-31 showed the difference matters: with the pool's memory stalls fixed
  # and the desktop flat at 0.00% memory PSI, the UI was still visibly laggy. Its
  # own scope told the story -- cpu.pressure full avg10 climbing 1.7 -> 6.0% with
  # memory AND io pressure both a flat 0.00 in every window. It was stalling on
  # CPU alone, an axis nothing in the pressure/governor work touches.
  #
  # The cause was that a bare `tmux-spawn-*.scope` grants nothing. The desktop
  # session has memory.min=8G + io.latency=50ms; the pool has its own budget and
  # io.max; the UI had memory.min=0, no io.latency, and cpu.weight=100 -- the
  # SAME weight as a slice running twelve cores of typechecks. It was the least
  # protected interactive thing on the box, competing at par with the fleet while
  # the kernel burned ~68% of the machine in reclaim/zram.
  #
  # CPUWeight is the right instrument rather than a quota: it is work-conserving,
  # so the pool still gets the whole box when the UI is idle, and the UI only
  # wins the scheduler when it actually has work -- which for a TUI is exactly
  # the redraw it is currently losing.
  #
  # MemoryHigh EXISTS TO CONTAIN A FORK LEAK, not to bound the TUI (which runs
  # ~200 MB). The cc-daemon is forked BY the UI and so inherits this slice until
  # claude-agents-reattach re-homes it into worktrees-agents.slice. That window
  # is normally seconds, but if the reattach ever fails the whole agent fleet
  # would inherit CPUWeight=5000 and outrank the desktop 50:1 -- strictly worse
  # than the bug this slice fixes. Today the same leak lands in a NEUTRAL tmux
  # scope and is merely unbudgeted; landing it in a PRIVILEGED one is a new
  # hazard, so cap it: a leaked fleet hits this ceiling almost immediately and
  # throttles loudly instead of silently starving the desktop. 2G is 10x the
  # TUI's real footprint, so it can never bind in normal operation.
  systemd.user.slices."claude-ui" = {
    Unit = {
      Description = "Claude agents FleetView UI (interactive, out of pool)";
      Documentation = "file:scriptBins/bins/claude-agents.sh";
    };
    Slice = {
      CPUWeight = 5000;
      MemoryAccounting = true;
      MemoryMin = "512M";
      MemoryHigh = "2G";
      IOAccounting = true;
    };
  };

  # The fourth link in the control plane's memory.min chain (user.slice ->
  # user-<uid>.slice -> user@<uid>.service -> HERE -> the two services below).
  # app.slice is where systemd puts user services by default, so it has to pass
  # the reservation through; a floor granted at the leaf but broken anywhere
  # above it is silently zero. The value is the whole control-plane budget, not
  # a share of it: siblings that claim nothing cost nothing, and the two
  # claimants below are bounded by their own MemoryHigh anyway.
  systemd.user.slices.app = {
    Unit.Description = "User application slice (carries the control-plane memory.min)";
    Slice = {
      MemoryAccounting = true;
      MemoryMin = memory.controlPlaneMin;
    };
  };

  # Memory/IO pressure monitor. Watches system PSI and, whenever the machine
  # actually stalls (full-avg10 >= 20%), captures a forensic snapshot (per-cgroup
  # memory, top procs by RSS, pool stats, swap) + a desktop alert so a transient
  # freeze/slowdown can be investigated after the fact -- a `ps` run after the
  # event shows nothing. Runs in the user session (NOT worktrees.slice) so it can
  # always capture even while the pool is throttled. Because the machine is
  # memory-oversubscribed this is how we tune MemoryHigh from data, not guesses.
  #
  # CGPM_INVESTIGATE=1 makes each stall also spawn a headless, DIAGNOSE-ONLY
  # `claude -p` (Opus) that reads the snapshot (inlined, no tools) and writes a
  # root-cause analysis + notifies -- "ping Claude on hang". It never touches the
  # system. Snapshots, analyses + events.log land in ~/.local/state/cgroup-pressure/.
  systemd.user.services.cgroup-pressure-monitor = {
    Unit.Description = "cgroup v2 memory/IO pressure monitor (forensic snapshots + claude diagnosis on stall)";
    Install.WantedBy = [ "default.target" ];
    Service = {
      # User services get a bare PATH; give the script the tools it shells out to
      # (incl. claude + git for the auto-diagnosis). systemd supplies loginctl:
      # without it resolve_desktop (cgroup-lib.sh) silently skipped its
      # authoritative Type=x11/wayland query and ran forever on the
      # most-pids-wins heuristic that is documented as the fallback.
      Environment = [
        "PATH=${
          lib.makeBinPath [
            pkgs.coreutils
            pkgs.procps
            pkgs.gawk
            pkgs.gnused
            pkgs.util-linux
            pkgs.findutils
            pkgs.systemd
            pkgs.libnotify
            pkgs.git
            pkgs.python313
            unstable-pkgs.claude-code
          ]
        }"
        "CGPM_INVESTIGATE=1"
        "CGPM_CLAUDE=${unstable-pkgs.claude-code}/bin/claude"
        "CGPM_MODEL=opus"
        "CGPM_INVESTIGATE_COOLDOWN=1800"
        # Shared shell helpers. ExecStart interpolates the script as a single
        # store file, so `dirname $0` has no siblings -- the lib's path must
        # travel separately.
        "CGLIB=${./scripts/cgroup-lib.sh}"
        # THE net-of-cache definition, shared with the semaphore controller and
        # the i3 bar rather than reimplemented here -- same single-file store
        # path reasoning as CGLIB above. Without it the snapshot still captures,
        # but every memory figure in it is the RAW charge, and the inlined
        # diagnosis prompt is told to reason only from the snapshot.
        "KX_CGROUP_MEM_LIB=${./scripts/cgroup-mem.py}"
        # The CONFIGURED pool ceiling and its balloon floor, so the diagnosis
        # prompt can tell a governor-lowered memory.high from a retune.
        "KX_POLICY_POOL_HIGH_G=${toString memory.poolHighG}"
        "KX_POLICY_POOL_HIGH_FLOOR_G=${toString memory.poolHighFloorG}"
      ];
      ExecStartPre = rotateLog "events.log";
      ExecStart = "${pkgs.bash}/bin/bash ${./scripts/cgroup-pressure-monitor.sh}";
      Restart = "always";
      RestartSec = 10;
      Nice = 10;
      # Self-bound: a leak in a watchdog service would compete with the very
      # desktop it protects, and Restart=always only covers exits. 2G, not
      # 256M like its two siblings, because CGPM_INVESTIGATE spawns a whole
      # `claude -p` diagnosis under this unit.
      MemoryAccounting = true;
      MemoryHigh = "2G";
    };
  };

  # The ACTUATOR half of the pressure system -- the monitor above only observes.
  #
  # WHY. Between 2026-07-17 and 07-28 the monitor accumulated 129 snapshots and
  # ~40 Claude analyses, and changed nothing: each one is a report ABOUT a freeze
  # already endured. Meanwhile the supply-side knobs are exhausted. Every stall
  # on record shows io_full_avg10 = 0.00 and cpu full = 0.00 -- it is memory,
  # every time -- with the desktop sitting BELOW its 8G memory.min (so memory.min
  # held; its pages were never evicted) and stalling anyway in *direct reclaim*
  # because global free RAM collapsed to 200-500 MiB. memory.min guarantees the
  # pages you already hold; it cannot manufacture free ones. Committed_AS runs
  # ~126% of CommitLimit (45.8 / 36.3 GiB, 07-28): the box is not mis-partitioned,
  # it is oversubscribed, and nothing bounds DEMAND. This service is the first
  # thing here that acts on the demand side.
  #
  # Three duties, cheapest first, each escalating only if the last failed:
  #   A. reclaim the fleet's COLD pages (idle `claude bg-spare` standby heaps --
  #      ~2.9 GB of 16 spares measured 07-28) via memory.reclaim. Measured live:
  #      512 MB freed in 0.18 s with no zram growth, i.e. the pages were clean
  #      and simply dropped. The point is not that RAM appears from nowhere --
  #      MemAvailable already counted them -- but that the reclaim happens HERE,
  #      proactively, instead of inline in the desktop's page-fault path, which
  #      is exactly the direct-reclaim stall being eliminated. memory.high was
  #      tried on this slice 07-21..07-24 and reverted (it pinned the ACTIVE
  #      fleet at its ceiling); memory.reclaim is one-shot with no standing
  #      allocation penalty, so it does not repeat that mistake.
  #   B. cap concurrent BUILD scopes while memory is tight, freezing the excess
  #      so N run at full speed instead of six thrashing together and all
  #      crawling. Victims rotate so none starves; the cap disengages the moment
  #      pressure clears. True spawn-time admission control belongs in
  #      ~/code/kawaka/.claude/hooks/worktree-setup.sh (a different repo), so
  #      this gates EXECUTION instead -- which also covers already-running work.
  #   C. if the desktop stalls anyway: reclaim, re-measure, and only then brake
  #      the single largest build scope for a few seconds.
  #
  # Only mj-<name>.scope (the monorepo-jobs build daemon) is ever frozen. The
  # worktree slice ABOVE it also adopts the interactive Claude session, so
  # freezing the slice would pause a session the user may be mid-conversation
  # with; freezing the mj-* scope inside it pauses only the build. The agents
  # fleet and the desktop session scope are never frozen -- the fleet is
  # reclaimed from, never paused.
  #
  # DUTIES B AND C WERE DEAD CODE 2026-07-28..07-31 and this is worth knowing
  # before trusting any conclusion drawn in that window. list_build_scopes()
  # skipped empty leaves with `[ -s cgroup.procs ]`, but cgroup.procs is a kernfs
  # seq_file that always stats as size 0 -- so the test was unconditionally false,
  # the candidate list was ALWAYS empty, and the governor silently ran only its
  # two cheap duties (reclaim + sweep). `grep -c 'CGGOV|FREEZE' governor.log` read
  # 0 across the entire file. 07-31 was the worst day on record (42 stall events
  # vs a prior peak of 28) and 184 of its 188 stall detections logged "no build
  # scope to brake (pressure is not from builds)" while 21 freezable scopes --
  # including one at 5.0 GB -- sat right there in the pool. That message was the
  # bug reporting itself as a finding, and it is why 07-28's "act on stalls"
  # change did not move the trend: the actuator never actuated. Fixed 07-31 by
  # reading a pid instead of stat'ing the file.
  #
  # Consequence for tuning: every stall analysis in ~/.local/state/cgroup-pressure
  # from 07-28 to 07-31 describes a machine with NO working demand-side control,
  # so their unanimous "lower MemoryHigh to 11-12G" recommendation was reasoning
  # about a system that does not exist any more. Re-measure before acting on it.
  #
  # Set CGGOV_DRYRUN=1 to log every decision while touching nothing.
  # Log lines are tagged CGGOV| -- the verb roster lives in the script's own
  # header (this comment used to restate it, drifted, and was missing LAG,
  # the one the script calls "the one to watch first").
  systemd.user.services.cgroup-governor = {
    Unit.Description = "cgroup v2 memory governor (proactive reclaim + build concurrency cap + stall brake)";
    Install.WantedBy = [ "default.target" ];
    Service = {
      Environment = [
        # systemd for loginctl -- see the monitor's PATH note.
        "PATH=${
          lib.makeBinPath [
            pkgs.coreutils
            pkgs.procps
            pkgs.gawk
            pkgs.gnused
            pkgs.util-linux
            pkgs.findutils
            pkgs.systemd
          ]
        }"
        # Shared shell helpers (see the monitor's CGLIB note).
        "CGLIB=${./scripts/cgroup-lib.sh}"
        # The one hand-copied machine fact in memory-policy.nix, handed over
        # so the governor can cross-check it against the real /proc/meminfo
        # at startup and log MEMTOTAL-DRIFT loudly if the VM's RAM moved.
        "KX_POLICY_MEMTOTAL_G=${toString memory.memTotalG}"
        # The pool ceiling the governor lowers by the hypervisor balloon, and
        # the floor it stops at (see poolHighFloorG in memory-policy.nix). So
        # the pool's live memory.high sits BELOW MemoryHigh whenever a balloon
        # is held -- that is this mechanism, not drift.
        "KX_POLICY_POOL_HIGH_G=${toString memory.poolHighG}"
        "KX_POLICY_POOL_HIGH_FLOOR_G=${toString memory.poolHighFloorG}"
      ];
      ExecStartPre = rotateLog "governor.log";
      ExecStart = "${pkgs.bash}/bin/bash ${./scripts/cgroup-governor.sh}";
      # The governor guarantees thaw three ways internally (per-freeze deadline,
      # EXIT trap, startup sweep) but none survive SIGKILL. ExecStopPost is the
      # fourth and runs however the service dies, so a build can never be left
      # frozen -- the one failure mode here that would not self-correct.
      ExecStopPost = "${pkgs.bash}/bin/bash ${./scripts/cgroup-thaw-all.sh}";
      Restart = "always";
      RestartSec = 10;
      # Must stay responsive under exactly the pressure it exists to relieve, so
      # it runs at a better nice than the monitor (Nice=10, which only has to
      # write files). 0 is as good as it gets: this user's RLIMIT_NICE is 0, so a
      # NEGATIVE nice is refused outright and would fail the unit at startup.
      Nice = 0;
      # Self-bound (see the monitor's note); the governor is a bash loop that
      # should never hold more than a few MB.
      MemoryAccounting = true;
      MemoryHigh = "256M";
      # ...and floored, which is the other half and was missing until
      # 2026-08-25. MemoryHigh only ever bounded this loop from ABOVE; nothing
      # stopped the kernel swapping its 2.5M working set to zram under the very
      # pressure it exists to relieve, and then charging it a decompression
      # refault on every tick. That is what a LAG line is: 117 of them on
      # record, 87% within 120s of a desktop stall -- and while the tick
      # overran, detection was blind AND the stall brake's thaw deadline (
      # enforced once per tick) could not be enforced, so a frozen 4-6G build
      # scope stayed frozen 15-17s against a 3s deadline. Nice=0 above buys CPU
      # priority and could never fix a memory stall. Effective only because the
      # whole ancestor chain grants it too -- see memory-policy.nix.
      MemoryMin = memory.controlPlaneMin;
    };
  };

  # Machine-global build admission semaphore -- the DEMAND-side half.
  #
  # The governor above gates EXECUTION (freeze the Nth build once it is already
  # running and already holding its memory). This gates ADMISSION (do not let the
  # Nth build start). The governor's own header explains why it settled for the
  # weaker lever -- "true admission control gates at spawn, but the spawn point
  # is [...] a different repo" -- and this service is that lever, reached by
  # publishing a semaphore any repo can take a slot from instead of trying to
  # reach into the spawn site itself.
  #
  # WHY BOTH STILL EXIST. Freezing cannot shrink a peak, because a frozen cgroup
  # keeps every anon page resident -- that is why governor.log shows a ~20 s
  # FREEZE/THAW "cap rotation" that never converges. Admission control cannot
  # shrink a peak that has ALREADY formed either, since it only governs what
  # starts next. They cover different halves of the timeline: this service stops
  # the storm assembling, the governor brakes one that assembled anyway (from
  # work that predates the semaphore, or from tenants that never take slots at
  # all -- the agents fleet, MCP servers, browsers). Once the semaphore has a
  # measured track record the governor's freeze duty is the natural thing to
  # retire; it should NOT be retired before then, on the evidence that duties B
  # and C were silently dead for three days in July and the trend got worse.
  #
  # Sizing, from 429 samples of worktrees.slice at 10 s (2026-08-03, 80 min):
  # p50 12.57G / p90 15.08G / max 16.00G against a 16G MemoryHigh, mean 11.93G
  # (73% -- healthy), memory PSI p50 0.0% / p90 16.6% / max 81.1%. Median
  # pressure is ZERO: this box is not short of RAM on average, only during the
  # ~10% of the time when independent worktrees burst together. Defaults are
  # tuned to that shape and all overridable by env; see the script header.
  #
  # Log lines are tagged BUILDSEM| -- the verb roster lives in the
  # controller's own header/Reason enum (a restated list here would drift,
  # exactly as the CGGOV one above did).
  systemd.user.services.build-semaphore-controller = {
    Unit.Description = "Build admission semaphore controller (pressure-adaptive slot count)";
    Install.WantedBy = [ "default.target" ];
    Service = {
      # THE CEILING FOLLOWS THE POLICY. The controller's in-file default was
      # sized by hand against a 16G pool and silently stayed 8 when the pool
      # moved to 18G -- the exact hand-copied-machine-fact rot CLAUDE.md
      # bans. Derive it here from the single source of truth instead:
      #
      #   ceil = (poolHigh - untracked tenants) / job_bytes
      #        = (poolHighG - 3G of slot-less fleet/MCP) / 1.5G per heft
      #
      # (the *2/3 below IS /1.5 in integer arithmetic). The 3G and 1.5G are
      # the controller's own sizing constants (see its ceil/job_bytes
      # comments); if either is re-measured, update this derivation with it.
      Environment = [
        "KX_SEM_CEIL=${toString ((memory.poolHighG - 3) * 2 / 3)}"
        # THE page-cache correction, shared with the i3 bar (which gets the
        # same file via a @memlib@ substitution in scriptBins/default.nix).
        # Passed as a store path for the same reason CGLIB is above: the
        # controller ships as a lone file, so there is no sibling to import.
        "KX_CGROUP_MEM_LIB=${./scripts/cgroup-mem.py}"
      ];
      ExecStartPre = rotateLog "build-semaphore.log";
      ExecStart = "${pkgs.python313}/bin/python3 ${./scripts/build-semaphore-controller.py}";
      Restart = "always";
      RestartSec = 10;
      # Same reasoning as the governor: it has to keep making decisions during
      # the pressure it exists to relieve.
      Nice = 0;
      # Self-bound (see the monitor's note); a long-lived Python loop.
      MemoryAccounting = true;
      MemoryHigh = "256M";
      # Floored for the same reason as the governor above: it has to keep
      # publishing `allowed` during the pressure it exists to relieve, and a
      # controller whose pages went to zram publishes late. Readers treat an
      # `allowed` file older than KX_SEM_STALE_AFTER as controller-dead and fail
      # OPEN -- so a stalled controller does not merely decide slowly, it hands
      # the whole fleet an unthrottled semaphore at the worst possible moment.
      MemoryMin = memory.controlPlaneMin;
      # No ExecStopPost cleanup is needed, and that is a property of the design
      # rather than an omission: the controller restricts capacity by HOLDING
      # flocks, and the kernel drops every flock when the process dies. However
      # this unit exits -- clean stop, crash, SIGKILL, OOM -- capacity returns to
      # maximum on its own. The failure mode is "no throttling", never "stuck
      # throttled", which is the correct direction for a build system to fail in.
    };
  };

  # Reap aged forensic state: snapshots/analyses accumulate forever otherwise
  # (129 snapshots in the monitor's first 11 days), and the rotated .1 log
  # generations from rotateLog above need an eventual grave. 'e' cleans by
  # mtime age, so the live append-target logs (fresh mtime) are never touched.
  systemd.user.tmpfiles.rules = [
    "e %h/.local/state/cgroup-pressure - - - 30d"
  ];
}
