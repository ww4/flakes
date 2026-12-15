{ pkgs, ... }:

# blpost: Chris's command output reaches the thread without a paste.
#
# A copy of the drop box on Broadlinc's agent-vm (broadlinc-nixos,
# hosts/agent-vm/blpost.nix), set up here at Chris's request on 2026-12-15 so
# step-by-step handoffs from gromit sessions can use it too. server.py and
# blpost.py are that host's files, with this host's Tailscale IP.
#
# THE FLOW
#   agent:  blpost new "ct132 step 1: disk check"     -> ticket k7f3q9xm4w
#   Chris:  { ...step's commands... } 2>&1 | tee /dev/stderr \
#             | curl -sS -m 30 --data-binary @- http://100.82.117.116:8796/p/k7f3q9xm4w
#   agent:  `blpost wait k7f3q9xm4w --once` under Monitor wakes on arrival;
#           `blpost show k7f3q9xm4w` reads it.
# Off the tailnet, curl fails, tee already showed him the output, and he
# pastes as before.
#
# SURFACE: tcp/8796 on tailscale0 only, repeated per process by
# IPAddressAllow. Not on the LAN. Behind that, each ticket is a write-only
# capability for ONE step, expiring in hours with a capped post count; see
# blpost/server.py for the trust model.
#
# CONFIDENTIALITY: output stays on this disk (/var/lib/blpost), is never sent
# anywhere, and ages out after 30 days. Obvious secrets are blanked before
# they are written; the handoff still says not to post them.
#
# PRIVILEGE SPLIT: the receiver runs as its own `blpost` user with no home and
# no network egress, not as `claude`, so a bug in a network-facing parser does
# not land in the account that holds the forge tokens. It can read tickets
# (claude writes them) but not mint them; claude reaches the posts through an
# ACL.
#
# Plain HTTP inside the tailnet: WireGuard encrypts it end to end.

let
  agent = "claude";
  port = 8796;
  dir = "/var/lib/blpost";
  tailnetIp = "100.82.117.116";   # gromit on the tailnet; printed in each ticket's curl line
  tailnet4 = "100.64.0.0/10";
  tailnet6 = "fd7a:115c:a1e0::/48";

  blpost = pkgs.writeShellApplication {
    name = "blpost";
    text = ''
      export BLPOST_DIR=${dir} BLPOST_PORT=${toString port} BLPOST_TAILNET_IP=${tailnetIp}
      exec ${pkgs.python3}/bin/python3 -I ${./blpost/blpost.py} "$@"
    '';
  };
in
{
  environment.systemPackages = [ blpost ];

  users.users.blpost = {
    isSystemUser = true;
    group = "blpost";
    description = "blpost step-output receiver";
  };
  users.groups.blpost = { };

  # tickets/: claude writes, the receiver (group blpost) only reads.
  # posts/:   the receiver writes; claude reads and purges through the ACL.
  # Both age out after 30 days.
  systemd.tmpfiles.rules = [
    "d  ${dir}         0755 root    root   -   -"
    "d  ${dir}/tickets 2750 ${agent} blpost 30d -"
    "d  ${dir}/posts   0750 blpost  blpost 30d -"
    "A+ ${dir}/posts   -    -       -      -   u:${agent}:rwx,d:u:${agent}:rwx"
  ];

  networking.firewall.interfaces."tailscale0".allowedTCPPorts = [ port ];

  systemd.services.blpost = {
    description = "blpost: step-output drop box (tailnet only)";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" "systemd-tmpfiles-setup.service" ];
    environment = {
      BLPOST_DIR = dir;
      BLPOST_PORT = toString port;
      BLPOST_BIND = "0.0.0.0";
    };
    serviceConfig = {
      ExecStart = "${pkgs.python3}/bin/python3 -I ${./blpost/server.py}";
      Restart = "always";
      RestartSec = 5;
      User = "blpost";
      Group = "blpost";

      # The kernel-side copy of the firewall, for this process only.
      IPAddressDeny = "any";
      IPAddressAllow = [ "localhost" tailnet4 tailnet6 ];

      NoNewPrivileges = true;
      PrivateTmp = true;
      PrivateDevices = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      ReadWritePaths = [ "${dir}/posts" ];
      ReadOnlyPaths = [ "${dir}/tickets" ];
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectKernelLogs = true;
      ProtectControlGroups = true;
      ProtectClock = true;
      ProtectHostname = true;
      RestrictAddressFamilies = [ "AF_INET" "AF_INET6" ];
      RestrictNamespaces = true;
      RestrictRealtime = true;
      RestrictSUIDSGID = true;
      LockPersonality = true;
      MemoryDenyWriteExecute = true;
      SystemCallArchitectures = "native";
      CapabilityBoundingSet = "";
      UMask = "0027";
      MemoryMax = "256M";
      TasksMax = 64;
    };
  };
}
