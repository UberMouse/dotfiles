{
  config,
  lib,
  pkgs,
  unstable-pkgs,
  self,
  ...
}:

let
  # Desktop/pool memory partition — the numbers and their invariant live in
  # one file shared with cgroups.nix (the pool side).
  memory = import ./memory-policy.nix;
  # Hardware facts (boot disk, core count) and host identity (username) —
  # declared once in host-facts.nix.
  facts = import ./host-facts.nix;
  inherit (facts) user;

  # OOM victim policy, declared ONCE for both killers. nohang gets these
  # substituted into its conf template (nohang/nohang.conf carries the
  # @...Re@ tokens); earlyoom's --avoid derives from the same lists below.
  # The two used to hand-mirror each other and had already diverged in both
  # directions (nohang protected tmux/ssh that earlyoom didn't; earlyoom's
  # session names sat on a different nohang line). Entries are comm names
  # (/proc/[pid]/comm, kernel-truncated to 15 chars) as regex fragments —
  # hence the escaped dot in .claude-wrapped.
  oomProtect = {
    # The user's chosen apps: browser, Slack, Claude Code, shells, ssh.
    apps = [
      "vivaldi-bin"
      "slack"
      "\\.claude-wrapped"
      "zsh"
      "bash"
      "tmux"
      "tmux: server"
      "sshd"
      "ssh"
    ];
    # Core graphical session / system plumbing (safety net).
    session = [
      "Xorg"
      "X"
      "i3"
      "i3bar"
      "i3status"
      "gnome-shell"
      "gdm"
      "gdm-session-wor"
      "dbus-daemon"
      "dbus-broker"
      "pipewire"
      "wireplumber"
      "systemd"
      "systemd-logind"
      "1password"
    ];
  };
  oomRe = names: "^(" + builtins.concatStringsSep "|" names + ")$";
  # nohang's PREFER bonuses as GB-equivalents (THE SCALE in nohang.conf):
  # /proc/<pid>/oom_score = (1000 + per-mille of RAM+swap) * 2/3, so one GB
  # is worth 2000 / (3 * RAM+swap GB) points. RAM+swap here is MemTotal plus
  # the zram device sized from it; the by-uuid disk swap partition has no
  # declared size, so leaving it out makes each point count for slightly more
  # than its nominal GB (a bonus prefers a little harder) -- the direction
  # that keeps disposable work first among equals. Tenths of a GB, rounded.
  nohangSwapG = memory.memTotalG * config.zramSwap.memoryPercent / 100;
  nohangPreferPts =
    tenthsG:
    toString (
      (tenthsG * 2000 + 15 * (memory.memTotalG + nohangSwapG)) / (30 * (memory.memTotalG + nohangSwapG))
    );
  nohangConfText =
    builtins.replaceStrings
      [
        "@protectAppsRe@"
        "@protectSessionRe@"
        "@prefer2G@"
        "@prefer1.5G@"
        "@prefer1G@"
      ]
      [
        (oomRe oomProtect.apps)
        (oomRe oomProtect.session)
        (nohangPreferPts 20)
        (nohangPreferPts 15)
        (nohangPreferPts 10)
      ]
      (builtins.readFile ./nohang/nohang.conf);
  # An unsubstituted token reaches nohang as a non-integer badness_adj; fail
  # the eval instead of the service.
  nohangConf =
    assert lib.assertMsg (
      !(lib.hasInfix "@prefer" nohangConfText)
    ) "nohang.conf carries a @prefer...@ token nixos.nix does not substitute";
    pkgs.writeText "nohang.conf" nohangConfText;
in
{
  # Bootloader identity (device, hostname) lives in work-vm.nix with the rest
  # of the hardware config -- this module stays host-generic, as the flake
  # promises.

  networking.extraHosts = ''
    127.0.0.1 my.dev.kx.gd
    127.0.0.1 wp.dev.kx.gd
  '';

  nix.settings.experimental-features = [
    "nix-command"
    "flakes"
  ];
  nix.settings.download-buffer-size = 134217728; # 128 MB (default is 64 MB)

  # Record the flake rev the system was built from (readable via
  # `nixos-version --configuration-revision`).
  system.configurationRevision = self.rev or self.dirtyRev or null;

  networking.networkmanager.enable = true;

  # Set your time zone.
  time.timeZone = "Pacific/Auckland";

  # Select internationalisation properties.
  i18n.defaultLocale = "en_NZ.UTF-8";

  i18n.extraLocaleSettings = {
    LC_ADDRESS = "en_NZ.UTF-8";
    LC_IDENTIFICATION = "en_NZ.UTF-8";
    LC_MEASUREMENT = "en_NZ.UTF-8";
    LC_MONETARY = "en_NZ.UTF-8";
    LC_NAME = "en_NZ.UTF-8";
    LC_NUMERIC = "en_NZ.UTF-8";
    LC_PAPER = "en_NZ.UTF-8";
    LC_TELEPHONE = "en_NZ.UTF-8";
    LC_TIME = "en_NZ.UTF-8";
  };

  # Enable the X11 windowing system.
  services.xserver = {
    enable = true;
    windowManager.i3 = {
      enable = true;
      extraPackages = with pkgs; [
        i3lock
      ];
    };

    # Start authentication agent for i3
    displayManager.sessionCommands = ''
      ${pkgs.polkit_gnome}/libexec/polkit-gnome-authentication-agent-1 &
    '';
  };

  services.displayManager = {
    defaultSession = "none+i3";
  };

  # Screen locker
  programs.xss-lock = {
    enable = true;
    lockerCommand = "${pkgs.i3lock}/bin/i3lock -c 000000";
  };

  # Fixes #!/bin/bash -> #!/usr/bin/env bash
  services.envfs.enable = true;

  # Enable the GNOME Desktop Environment.
  services.displayManager.gdm.enable = true;
  # services.xserver.desktopManager.gnome.enable = true; # Disabled - using i3 only

  # A switch must NEVER take the desktop with it. Without this, restarting
  # display-manager.service tears down Xorg, and with it i3 and every open
  # window: measured 2026-08-25 16:02:51, a switch logged the session out
  # ("Server terminated successfully (0)", then gdm-autologin closing taylorl's
  # session) and dropped the machine to a greeter with a browser and a chat
  # client's worth of state gone.
  #
  # The trigger is not the switch that carries a gdm change -- it is ANY switch
  # once the booted generation has fallen behind the flake, because the whole
  # backlog lands at once. That day's booted system was nixpkgs 20260814 against
  # a tree at 20260823: nine days of accumulated changes, including an X update,
  # applied by a switch whose actual subject was a cgroup memory floor.
  #
  # THE COST, deliberately accepted: gdm now keeps running its old store path
  # until something restarts it, so a gdm or X update does not take effect at
  # switch time. That is the right trade here -- the greeter is not where this
  # machine's work lives, and a reboot (or an explicit `systemctl restart
  # display-manager`) picks it up at a moment of the user's choosing rather than
  # in the middle of a background agent's rebuild. It also means the desktop's
  # memory.min chain survives a switch intact: desktop-memory-protect asserts
  # that against a LIVE session scope, and a session that dies mid-switch takes
  # the assertion's target with it.
  systemd.services.display-manager.restartIfChanged = false;

  # Configure keymap in X11
  services.xserver.xkb = {
    layout = "nz";
    variant = "";
  };

  # Setup Staff VPN
  services.openvpn.servers.staffVPN.config = "config /root/nixos/openvpn/staff.conf";

  # Enable CUPS to print documents.
  services.printing.enable = true;

  # Enable sound with pipewire.
  services.pulseaudio.enable = false;
  security.rtkit.enable = true;
  services.pipewire = {
    enable = true;
    alsa.enable = true;
    alsa.support32Bit = true;
    pulse.enable = true;
  };

  # Enable gnome keyring for secure storage (needed by 1Password and other apps)
  services.gnome.gnome-keyring.enable = true;
  security.pam.services.gdm.enableGnomeKeyring = true;

  # Enable polkit for authentication dialogs
  security.polkit.enable = true;

  # Passwordless sudo via 1Password SSH agent (like passwordless SSH)
  security.pam.rssh = {
    enable = true;
    settings = {
      auth_key_file = "/etc/sudo-keys/$user";
      ssh_agent_addr = "/home/$user/.1password/agent.sock";
    };
  };
  security.pam.services.sudo.rssh = true;

  # Define a user account. Don't forget to set a password with ‘passwd’.
  users.users.${user} = {
    isNormalUser = true;
    description = "Taylor Lodge";
    extraGroups = [
      "networkmanager"
      "wheel"
      # WhatPulse counts keys/clicks by reading /dev/input/event*, which
      # NixOS's udev rules already make group-readable by `input` -- so this
      # replaces upstream's setup-input-permissions script (a udev rule +
      # chmod) outright. It grants EVERY process of this user raw keyboard
      # read access, not just WhatPulse -- deliberately kept (2026-09-28): on
      # this X11 session any X client already reads every keystroke via
      # XInput2, so the group adds only non-X input (TTYs). A WhatPulse-only
      # alternative needs a custom env-scrubbing setgid wrapper (the stock
      # security.wrappers loses the gid at the bash FHS launcher), i.e. new
      # privileged code for ~no gain. Revisit if the desktop moves to Wayland.
      "input"
    ];
    shell = pkgs.zsh;
    # home-manager manages zsh so this check doesn't work
    ignoreShellProgramCheck = true;
  };

  # WhatPulse's network stats. The AppImage can't capture packets itself, so
  # this companion captures and forwards stats to the client over TCP on
  # localhost:3499 (its default; it reconnects whenever the client is up).
  # Upstream ships it as a root unit; the package patches out its root check
  # so it runs as a throwaway DynamicUser holding only the two capabilities
  # upstream's own unit grants -- a network sniffer is exactly the process
  # that shouldn't be full root.
  systemd.services.whatpulse-pcap-service = {
    description = "WhatPulse PCap Service (network stats for the WhatPulse client)";
    after = [ "network.target" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      # Empty --log-file: it always logs to stdout/stderr too, so the journal
      # is the log, instead of its default /var/log file.
      ExecStart = "${unstable-pkgs.whatpulse-pcap-service}/bin/whatpulse-pcap-service --log-file ''";
      Restart = "always";
      RestartSec = 5;
      DynamicUser = true;
      AmbientCapabilities = [
        "CAP_NET_RAW"
        "CAP_NET_ADMIN"
      ];
      CapabilityBoundingSet = [
        "CAP_NET_RAW"
        "CAP_NET_ADMIN"
      ];
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      RestrictRealtime = true;
      RestrictNamespaces = true;
    };
  };

  fonts.packages = with pkgs; [
    # The p10k-patched Meslo, family name "MesloLGS NF" -- the name alacritty,
    # dunst and p10k.zsh all reference. NOT nerd-fonts.meslo-lg, which installs
    # different family names ("MesloLG* Nerd Font") nothing here uses; having
    # both installed (system + home) risked silent glyph drift between two
    # derivations of the "same" font.
    meslo-lgs-nf
  ];

  programs = {
    nix-ld.enable = true;

    _1password.enable = true;
    _1password-gui = {
      enable = true;
      polkitPolicyOwners = [ user ];
    };
  };

  # Enable automatic login for the user.
  services.displayManager.autoLogin.enable = true;
  services.displayManager.autoLogin.user = user;

  services.tailscale.enable = true;

  # === Out-of-memory protection ============================================
  # Primary: nohang (PSI-driven). Acts on memory *pressure* while RAM still
  # has headroom, so the worst hog is SIGTERMed BEFORE the box thrashes into
  # swap (load >60, <2 GB free). Thresholds + victim rules (protect Vivaldi/
  # Slack/Claude/shells, prefer jest workers & headless Playwright Chromium)
  # live in ./nohang/nohang.conf.
  # nohang landed in nixpkgs stable in 26.05, so use the upstream services.nohang
  # module — its systemd hardening is exactly what we mirrored by hand before.
  # configPath points at our tuned config, generated from the template by
  # substituting the shared oomProtect lists (see the let-binding above); the
  # package defaults to the stable pkgs.nohang (0.3.0), which matches the
  # config keys in ./nohang/nohang.conf.
  services.nohang = {
    enable = true;
    configPath = nohangConf;
  };

  # Backstop: earlyoom. Free-memory based (no PSI), so it can only fire once
  # memory AND swap are both nearly gone. With nohang doing the early work this
  # is now a pure last resort (e.g. if nohang itself ever dies).
  #
  # --avoid DERIVES from the shared oomProtect lists (one declaration, both
  # killers). --prefer stays a PARTIAL hand-mirror of nohang's prefer rules
  # and cannot be more: earlyoom matches comm only (15 chars), while nohang
  # matches full cmdlines -- the build-tool prefer set
  # (heft/eslint/vitest/esbuild/tsc) is unmirrorable here (all comm `node`).
  services.earlyoom = {
    enable = true;
    freeMemThreshold = 3;
    freeSwapThreshold = 3;
    enableNotifications = true;
    extraArgs = [
      "--avoid"
      (oomRe (oomProtect.apps ++ oomProtect.session))
      "--prefer"
      "^(jest-worker|headless_shell|chrome)$"
    ];
  };

  # === Swap / memory-pressure tuning =======================================
  # Compressed RAM swap (zstd) as the PRIMARY swap, ahead of the slow encrypted
  # disk swap partition (priority -2). Absorbs memory bursts fast with no disk
  # IO or dm-crypt overhead, which is what was driving system load into the 60s.
  zramSwap = {
    enable = true;
    algorithm = "zstd";
    memoryPercent = 50; # zram capacity = half of RAM, uncompressed
    priority = 100; # used before the disk swap fallback
  };

  boot.kernel.sysctl = {
    # zram is fast and random-access, so favour it over evicting file cache and
    # disable swap read-ahead (the standard zram tuning).
    "vm.swappiness" = 180;
    "vm.page-cluster" = 0;
    # Reclaim earlier/more aggressively so kswapd keeps ahead of allocation
    # spikes instead of dropping into slow direct reclaim (the load spikes).
    #
    # 125 -> 300 (2026-07-21): six desktop stalls between 07-17 and 07-20 all
    # showed the SAME signature in ~/.local/state/cgroup-pressure -- on-disk swap
    # 0 B and desktop memory.current BELOW its 8G memory.min (so its pages were
    # never evicted: memory.min held), but global free RAM collapsed to
    # 172-244 MiB and the desktop stalled in *direct* reclaim on every new page
    # fault. memory.min guarantees the pages you already hold; it cannot
    # manufacture free ones. At wsf=125 on a 27 GiB box kswapd only aims to keep
    # ~750 MiB free, which a parallel build fleet outruns in seconds. 300 raises
    # that target to ~2 GiB, so reclaim happens in kswapd's background thread
    # BEFORE an allocating task has to do it inline. Preferred over lowering the
    # pool's MemoryHigh because that knob seesaws between whole-machine freeze
    # (20G) and perpetual reclaim-throttle crawl (12G) -- see cgroups.nix -- whereas
    # a bigger free buffer costs nothing at idle and no build throughput.
    "vm.watermark_boost_factor" = 0;
    "vm.watermark_scale_factor" = 300;
    # Headroom for atomic/order-N allocations under the same storms. 66 MiB is
    # the kernel's auto-sized default for this box and is thin once the free
    # buffer above is being actively worked.
    "vm.min_free_kbytes" = 262144; # 256 MiB (was auto: 67584 = 66 MiB)

    # Writeback smoothing. write() only dirties page cache and returns; the disk
    # write happens later, and these two numbers decide when. The ratio defaults
    # (10%/20% of *dirtyable* memory -- free + reclaimable cache, so multiple GB
    # on this box) let a build pile up gigabytes of dirty pages before writeback
    # even STARTS, then dump them in one burst that owns the virtual disk queue;
    # the desktop's next mmap fault (font, .so, browser cache) waits behind it.
    # That is the 2026-07-21 09:55 stall: a worktree wrote 2.35 GB and the
    # desktop hit io.pressure full avg10 29.5% while the pool's own 200 MB/s
    # io.max never bit. io.max throttles WRITEBACK, but dirty pages accumulate in
    # RAM regardless of it, and ext4's jbd2 journal traffic is charged to the
    # root cgroup, not the writer's -- so neither escape route is the pool's to
    # cap. Absolute *_bytes (not ratios) bound the burst regardless of RAM: worst
    # case ~5 s of queue drain instead of ~25 s.
    #
    # TRADEOFF: a shorter window also means fewer writes get coalesced, and
    # short-lived temp files that used to be created+deleted while still dirty
    # (zero disk I/O) now actually hit the platter -- and /tmp here is on the
    # root ext4, not tmpfs. If builds slow measurably, raise the BACKGROUND
    # threshold to 512M-1G and keep dirty_bytes at 1G: the hard ceiling is what
    # protects the desktop, the background one is what costs throughput.
    "vm.dirty_background_bytes" = 268435456; # 256 MiB: start flushing early
    "vm.dirty_bytes" = 1073741824; # 1 GiB: hard ceiling on dirty pages
  };
  # =========================================================================

  # Workaround for GNOME autologin: https://github.com/NixOS/nixpkgs/issues/103746#issuecomment-945091229
  systemd.services."getty@tty1".enable = false;
  systemd.services."autovt@tty1".enable = false;

  # Allow unfree packages
  nixpkgs.config.allowUnfree = true;

  environment.systemPackages = with pkgs; [
    vim
    curl
    git
  ];

  environment.etc = {
    "1password/custom_allowed_browsers" = {
      # Only browsers actually installed by this flake: every name here is a
      # binary 1Password will trust, so a stale entry is standing attack
      # surface (any process named it could talk to the agent).
      text = ''
        vivaldi-bin
      '';
      mode = "0755";
    };
    "sudo-keys/${user}" = {
      text = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIA1L9W0vC2KwMVNQpxMo+iS0xg8W/8XVVS2x6RZHIJwT";
      mode = "0644";
    };
  };

  # Preserve SSH_AUTH_SOCK through sudo for 1Password SSH agent auth
  security.sudo.extraConfig = ''
    Defaults env_keep += "SSH_AUTH_SOCK"
  '';

  # === Store reclamation ===================================================
  # Three mechanisms, and they are not interchangeable. On 2026-08-10 the
  # root filesystem hit 100% with `nix.gc.automatic` working perfectly: the
  # 03:15 timer had run that morning and freed 244.9 MiB, and its next run
  # was 13 hours away.
  #
  # min-free/max-free is the only one of the three that reacts to FREE SPACE
  # rather than to the clock. When a build drops free space below min-free
  # the daemon garbage-collects mid-build until max-free is free, then
  # carries on -- so a build burst between two timer firings can no longer
  # run the disk to zero. This is the safety net; nix.gc below is tidiness.
  # It can only ever free what is unreachable, so it is not a substitute for
  # keeping GC roots under control (see wt-reap).
  nix.settings.min-free = 20 * 1024 * 1024 * 1024;
  nix.settings.max-free = 80 * 1024 * 1024 * 1024;

  nix.gc.automatic = true;
  # 7d, not the previous 21d: with near-daily rebuilds plus the weekly-update
  # cadence, three weeks of generations is a great deal of closure held
  # against a rollback that would never reach back that far.
  nix.gc.options = "--delete-older-than 7d";

  # Periodic hardlink deduplication. NOT `auto-optimise-store`, which dedups
  # inline and taxes every single build and substitution; this does the same
  # work on its own timer, off the critical path.
  nix.optimise.automatic = true;

  # 8003: claude-voice-assistant wrapper daemon (Windows host orchestrator -> VM).
  networking.firewall.allowedTCPPorts = [ 8003 ];

  # === Keep the desktop responsive under heavy worktree build load =========
  # The cgroup pool (worktrees.slice, in home-manager) caps CPU and soft-caps
  # memory, but a ~14G build fleet + browser on 27G is memory-OVERSUBSCRIBED:
  # when RAM runs low the kernel's GLOBAL reclaim can swap out Xorg/i3, freezing
  # the whole machine on the next input (measured: system 'memory full' PSI ~=
  # 25-90%, cpu full ~= 0). Fix: GUARANTEE the graphical session's RAM with
  # memory.min so it is never reclaimed -- all the memory pain then falls on the
  # pool, which swaps its own cold node heaps to fast zram instead of the desktop.
  #
  # memory.min is only effective if the WHOLE ancestor chain grants it (a child's
  # protection is capped by its parent's), so set it on user.slice and every
  # user-<uid>.slice. The pool (worktrees.slice) keeps memory.min=0, so it claims
  # none of the guarantee and stays the reclaim target; the session scope claims
  # it (below). Pairs with earlyoom (avoids Xorg/i3, prefers build workers) as the
  # last resort. The floor value itself lives in memory-policy.nix; the history
  # below explains the 2026-07-17 6G->8G raise.
  #
  # Raised from 6G: the first desktop-gated pressure event (2026-07-17 14:31)
  # showed the pool bloating to 15G/16G-high let global reclaim brush the desktop's
  # pages ABOVE its 6G floor -- desktop mem PSI touched 15.87% (mild; no disk swap,
  # desktop stayed at 6.6G). The desktop resident set is ~6.6G, so a 6G floor left
  # ~0.6G exposed to reclaim scanning. An 8G floor puts the WHOLE desktop working
  # set under the untouchable band -> global reclaim can't reach it, the pool eats
  # all reclaim to zram. Surgical: does NOT throttle pool builds (memory.high stays
  # 16G); costs the pool ~2G of box headroom before it becomes the sole reclaim
  # target. Tune further from the next (harder) desktop event.
  #
  # These two grant desktopMin PLUS the control plane's reservation
  # (memory.userSliceMin), not desktopMin alone. The session scope below still
  # claims only desktopMin; the extra exists so the governor and the semaphore
  # controller -- which live under user@<uid>.service, a SIBLING of the session
  # scope -- can claim a floor of their own without scaling the desktop's down.
  # Granting only desktopMin here would make those two claims sum to more than
  # the parent grants, and the kernel would divide the shortfall across both:
  # the desktop would quietly pay for the watchdogs. See memory-policy.nix.
  systemd.slices.user.sliceConfig = {
    MemoryAccounting = true;
    MemoryMin = memory.userSliceMin;
  };
  systemd.slices."user-".sliceConfig = {
    MemoryAccounting = true;
    MemoryMin = memory.userSliceMin;
  };

  # The third link in the control plane's chain. user@<uid>.service deliberately
  # claimed memory.min=0 so the whole user.slice guarantee flowed to the session
  # scope -- correct while nothing under it needed protecting, and the reason a
  # MemoryMin set on cgroup-governor.service alone was worth exactly nothing
  # (measured 2026-08-25: min=0 at this link, so the leaf's floor never bound).
  # It now claims the control-plane reservation and no more. worktrees.slice
  # still claims 0 beneath it, so the pool remains the reclaim target as
  # designed; only app.slice's watchdogs draw on this.
  systemd.services."user@".serviceConfig = {
    MemoryAccounting = true;
    MemoryMin = memory.controlPlaneMin;
    # Add `cpuset` to the user manager's delegation (upstream default: pids
    # memory cpu) so worktrees.slice's AllowedCPUs in cgroups.nix -- the core
    # reservation that keeps the build pool off the desktop's CPUs -- can take
    # effect at all. Without it the user manager has no cpuset controller and
    # ignores AllowedCPUs without a word.
    Delegate = "pids memory cpu cpuset";
  };

  # The graphical session lives in a TRANSIENT session-<N>.scope (system-owned,
  # so home-manager/user units can't touch it and the number changes per login).
  # Reassert memory.min on taylorl's x11/wayland session scope at boot and every
  # 5 min. --runtime avoids piling persistent drop-ins per session number.
  systemd.services.desktop-memory-protect = {
    description = "Guarantee the graphical session's RAM (memory.min), CPU priority (cpu.weight) + disk I/O priority (io.latency) vs heavy background load";
    serviceConfig.Type = "oneshot";
    path = [
      pkgs.systemd
      pkgs.gawk
    ];
    script = ''
      set -u
      # memory.min only bites if the WHOLE ancestor chain grants it. user.slice
      # is set statically, but the per-uid user-<uid>.slice is a TEMPLATE INSTANCE
      # whose drop-in only applies on (re)instantiation -- daemon-reload does NOT
      # push it onto the already-running slice -- and the session scope is
      # transient. Assert both live here so the chain is never silently broken.
      loginctl list-sessions --no-legend | awk '{print $1}' | while read -r s; do
        [ -n "$s" ] || continue
        u=$(loginctl show-session "$s" -p Name --value 2>/dev/null)
        t=$(loginctl show-session "$s" -p Type --value 2>/dev/null)
        uid=$(loginctl show-session "$s" -p User --value 2>/dev/null)
        [ "$u" = "${user}" ] || continue
        case "$t" in x11|wayland) ;; *) continue ;; esac
        # MemoryMin: desktop RAM is never reclaimed (whole ancestor chain).
        # The policy floor (memory-policy.nix; 6G->8G 2026-07-17) keeps the
        # whole desktop working set under the untouchable band so global
        # reclaim from a bloated pool can't brush it.
        #
        # TWO DIFFERENT NUMBERS, deliberately. The SLICE grants userSliceMin --
        # the desktop floor PLUS the control plane's reservation -- because the
        # session scope is not its only child that claims protection:
        # user@<uid>.service claims controlPlaneMin beneath it for the governor
        # and the semaphore controller. The SCOPE still claims desktopMin and no
        # more. Granting desktopMin at both levels (as this did until
        # 2026-08-25) makes the children's claims sum to more than the parent
        # grants, and the kernel then scales BOTH down proportionally -- so the
        # desktop quietly stops getting the whole floor this line exists to give
        # it. This --runtime assignment also OVERRIDES the static
        # systemd.slices."user-" config above, so fixing that alone was not
        # enough: verified live, the slice still read 8G until this line changed.
        [ -n "$uid" ] && systemctl set-property --runtime "user-$uid.slice" MemoryMin=${memory.userSliceMin} 2>/dev/null || true
        systemctl set-property --runtime "session-$s.scope" MemoryMin=${memory.desktopMin} 2>/dev/null || true
        # CPUWeight: the desktop's CPU edge over the build pool. It has to be
        # set HERE, on the scope: the scope's CPU sibling is the whole of
        # user@<uid>.service (pool, fleet, claude-ui, app.slice), so the pool's
        # own CPUWeight=30 in cgroups.nix ranks it only against app.slice and
        # never against Xorg/i3/the browser. 300 restores the ~3:1 edge that
        # change meant to give. Work-conserving, so an idle desktop still hands
        # the pool its whole quota. Tried live 2026-11-24 at equal pool load
        # (7-9.5 cores): desktop cpu full stall went from ~6% to ~3% of 10 s
        # windows.
        systemctl set-property --runtime "session-$s.scope" CPUWeight=300 2>/dev/null || true
        # io.latency: Xorg's disk I/O jumps the queue -- when the session's I/O
        # latency exceeds 50ms the kernel throttles the competing build pool, so a
        # parallel-build storm (mq-deadline shares one queue) can't stall the
        # desktop. systemd 260 has NO runtime IOLatencyTargetSec property
        # ("Unknown assignment"), so write the cgroup file directly (we are root;
        # the io controller is enabled on the session scope). The major:minor is
        # read from sysfs at runtime -- it used to be a hand-copied "8:0" that a
        # second host on NVMe would have silently no-opped. 50000us=50ms.
        rootdev="$(cat /sys/class/block/${facts.rootDiskName}/dev 2>/dev/null)" || rootdev=""
        scope="/sys/fs/cgroup/user.slice/user-$uid.slice/session-$s.scope"
        [ -n "$rootdev" ] && [ -w "$scope/io.latency" ] && echo "$rootdev target=50000" > "$scope/io.latency" 2>/dev/null || true
      done
    '';
  };
  systemd.timers.desktop-memory-protect = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "45s";
      OnUnitActiveSec = "5min";
    };
  };

  system.stateVersion = "24.05"; # Did you read the comment?

}
