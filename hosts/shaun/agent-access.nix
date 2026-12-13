# Scoped `claude` agent access on SHAUN (the kitchen PC).
#
# Same model as hosts/wallace/agent-access.nix, and for the same reason: the
# agent runs on gromit and only reaches this box over SSH, so it gets an
# unprivileged login plus an exact sudo allowlist. Parity with gromit and wallace
# is Chris's standing rule (2026-10-30: "You should have equivalent permissions
# on both at all times"). Wallace's rules for things this box does not have
# (podman, the Unifying receiver, efibootmgr for a dual boot) are left out.
#
# ⚠️ Equivalent does NOT mean broader. Absent, exactly as on gromit and wallace:
# mount/umount, rsync, rm, dd, mkfs, nixos-rebuild, user/secret changes,
# poweroff/suspend. Applying configuration is comin's job, not the agent's.
{ config, lib, pkgs, ... }:

let
  sw = "/run/current-system/sw/bin";
  nopw = [ "NOPASSWD" ];
in
{
  users.users.claude = {
    isNormalUser = true;
    description = "Claude Code agent (scoped, non-root), remote ops from gromit";
    home = "/home/claude";
    shell = pkgs.bashInteractive;

    # Journal reads without sudo. Deliberately NOT `wheel` (root-equivalent).
    extraGroups = [ "systemd-journal" ];

    # Generated on gromit 2026-11-29 for the kitchen PC (then Windows); the
    # private half lives in the agent's ~/.ssh on gromit. Public key: safe in the
    # world-readable store.
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMGsY1cxXXKDy1XHUduZjQWXspe2Zb6FqOC51XG2lzfh claude@gromit-kitchenpc"
    ];
  };

  security.sudo.extraRules = [
    {
      users = [ "claude" ];
      commands = [
        # --- Read-only inspection of service-owned state ------------------
        { command = "${sw}/systemctl status *";    options = nopw; }
        { command = "${sw}/systemctl is-active *"; options = nopw; }
        { command = "${sw}/systemctl is-failed *"; options = nopw; }

        # --- Routine, reversible ops ---------------------------------------
        { command = "${sw}/systemctl reset-failed *"; options = nopw; }

        # Display manager start/restart and the two targets, as on wallace: a
        # kitchen screen that comes up blank is otherwise a walk to the machine.
        # No `stop`; a restart cannot leave it down.
        { command = "${sw}/systemctl start display-manager.service";   options = nopw; }
        { command = "${sw}/systemctl restart display-manager.service"; options = nopw; }
        { command = "${sw}/systemctl isolate graphical.target";  options = nopw; }
        { command = "${sw}/systemctl isolate multi-user.target"; options = nopw; }

        # `reboot` but NOT poweroff/halt/suspend: a reboot comes back on its own
        # (auto-login, Tailscale); a poweroff needs someone at the machine.
        { command = "${sw}/systemctl reboot"; options = nopw; }

        # Tailscale: read-only status. No `set`, `up`, `down` or `logout`: those
        # change what the box exposes on the tailnet, or cut the agent off.
        { command = "${sw}/tailscale status";   options = nopw; }
        { command = "${sw}/tailscale status *"; options = nopw; }

        # --- Read-only firewall diagnostics --------------------------------
        { command = "${sw}/iptables-save"; options = nopw; }
      ];
    }
  ];

  # Audit: keep a record of what the agent ran as root, as on gromit and wallace.
  security.sudo.extraConfig = ''
    Defaults:claude log_output, logfile="/var/log/sudo-claude.log", !syslog
  '';
}
