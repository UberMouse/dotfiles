# The Plannotator Inbox, reachable from the Windows host outside the VM.
#
# The Inbox ALWAYS binds 127.0.0.1 (no env var changes that), refuses any Host
# that is not one of its own names (DNS-rebinding guard), and refuses a POST
# whose Origin differs from its Host (CSRF guard). So instead of a
# header-rewriting proxy -- which would have to launder Origin and switch the
# CSRF guard off -- this is a dumb TCP pipe, and the Windows side forwards its
# OWN loopback to it:
#
#   Windows browser -> http://plannotator.localhost:43443   (*.localhost = loopback)
#     -> netsh portproxy 127.0.0.1:43443 -> <vm>:<lanPort>  (one-time, on Windows)
#     -> socat here -> 127.0.0.1:<the Inbox's port right now>
#
# The browser genuinely sends Host/Origin `plannotator.localhost:43443`, so both
# guards pass unmodified, and the page is still a secure context (localhost),
# so notifications keep working. The Windows-side commands are in
# docs/notes/2026-11-25-plannotator-inbox-from-windows.md.
#
# NO AUTHENTICATION: the Inbox has none of its own, so anything on the home
# LAN that can reach <vm>:<lanPort> can read threads and answer agents
# (taylorl's explicit choice over tailscale serve / an SSH tunnel). The port is
# opened on the bridged LAN interface only, never the work VPN.
#
# The Inbox's port is not ours to pin (PLANNOTATOR_PORT would apply to every
# plannotator server, not just the Inbox), so it is read from the Inbox's own
# registry on EVERY connection: a restart onto a different port needs nothing
# here.
#
# STARTING THE INBOX AT BOOT is Plannotator's own unit, not ours: turning on
# Scheduled threads (`inboxScheduledThreads` in ~/.plannotator/config.json)
# makes it write and enable ~/.config/systemd/user/plannotator-inbox.service,
# and EVERY Inbox start re-syncs that file -- rewriting it (atomic rename) while
# the switch is on, deleting it while off. So home-manager must never own that
# path: a symlink there is replaced or removed on the Inbox's next start. What
# we own is a DROP-IN, a path Plannotator never touches, fixing the unit's one
# defect: ExecStart names the exact store path of whichever plannotator wrote
# it, so after a bump the boot start runs the old version until a GC deletes it
# and the start fails. The drop-in points it at this flake's plannotator
# instead. With Scheduled threads off the unit is gone and the drop-in is inert
# -- the Inbox then starts only on demand (any agent's Inbox call).
{ pkgs, unstable-pkgs, ... }:
let
  facts = import ./host-facts.nix;
  # Not 43443: the Inbox itself usually holds 127.0.0.1:43443, and a wildcard
  # bind on a port with a loopback listener fails EADDRINUSE.
  lanPort = 43080;
  connect = pkgs.writeShellApplication {
    name = "plannotator-lan-connect";
    runtimeInputs = [
      pkgs.jq
      pkgs.socat
    ];
    # inbox.json also holds the Inbox's token; read the port and nothing else.
    text = ''
      port=$(jq -er '.port' "$HOME/.plannotator/inbox/inbox.json")
      exec socat STDIO "TCP:127.0.0.1:$port"
    '';
  };
in
{
  networking.firewall.interfaces.${facts.lanInterface}.allowedTCPPorts = [ lanPort ];

  home-manager.users.${facts.user} = {
    # The same derivation home.nix installs, so the boot start runs the version
    # on PATH. Environment= (the data dir) is left to the base unit.
    xdg.configFile."systemd/user/plannotator-inbox.service.d/nix.conf".text = ''
      [Service]
      ExecStart=
      ExecStart=${unstable-pkgs.plannotator}/bin/plannotator inbox --no-open
      Restart=on-failure
      RestartSec=5
    '';

    systemd.user.services.plannotator-lan = {
      Unit.Description = "Plannotator Inbox forwarder for the Windows host (LAN :${toString lanPort})";
      Service = {
        ExecStart = "${pkgs.socat}/bin/socat TCP-LISTEN:${toString lanPort},fork,reuseaddr EXEC:${connect}/bin/plannotator-lan-connect";
        Restart = "always";
        RestartSec = 5;
      };
      Install.WantedBy = [ "default.target" ];
    };
  };
}
