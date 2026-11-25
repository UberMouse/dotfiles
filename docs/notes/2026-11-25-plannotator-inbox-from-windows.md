# Plannotator Inbox from the Windows host

The VM side is `plannotator-lan.nix` (see its header for why it is a plain TCP
pipe rather than a proxy that rewrites headers). This note is the half that
lives on Windows, which no switch can deploy.

## One-time setup (elevated PowerShell on Windows)

```powershell
netsh interface portproxy add v4tov4 `
  listenaddress=127.0.0.1 listenport=43443 `
  connectaddress=<VM LAN IP> connectport=43080
```

Then browse to **http://plannotator.localhost:43443** in Edge or Chrome,
which resolve every `*.localhost` name to loopback. Use that exact name and
port. Origin must match Host, and the Inbox's notification permission is
granted to that origin.

- Finding the VM's address: `ip -4 addr show` on the VM (the bridged NIC
  named by `lanInterface` in `host-facts.nix`). It comes from DHCP, so give
  the VM a DHCP reservation on the router or the portproxy will point at a
  stale address one day. If it does: `netsh interface portproxy delete v4tov4
  listenaddress=127.0.0.1 listenport=43443`, then add it again.
- The portproxy persists across reboots. It needs the `IP Helper`
  (iphlpsvc) service, which runs by default. Inspect it with `netsh interface
  portproxy show all`.
- Firefox does not resolve `*.localhost` by itself. Use
  `http://localhost:43443`, which the Inbox also accepts, but notifications
  then need granting again for that origin.

## When it shows nothing

- Connection reset with the VM up means the Inbox is not running. It is
  started on demand by any agent's Inbox call, or by running `plannotator inbox
  --background` on the VM. The forwarder reads the Inbox's live port from
  `~/.plannotator/inbox/inbox.json` on every connection, so an Inbox restart
  needs nothing here.
- `systemctl --user status plannotator-lan` on the VM checks the forwarder.
