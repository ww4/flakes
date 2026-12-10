# OpenFumes — gas prices along a route, reported by drivers (private test copy).
#
# Three parts: strfry, a Nostr relay that stores the signed reports; a scorer
# that reads them, works out each station's price and serves the HTTP API; and a
# static web app. nginx puts all three on one name, which the app relies on.
#
# The CODE IS NOT IN THIS REPO. ww4/openfumes is private, and comin evaluates
# this flake without credentials, so it cannot be an input (see the
# flakes-private-breaks-comin note). Instead the agent builds a merged commit
# and places it with `infra/release.sh` from that repo:
#
#   /var/lib/openfumes/current          link to the release in use
#   /var/lib/openfumes/stations.ndjson  US station list from OpenStreetMap
#   /var/lib/openfumes/released         rewritten last; restarts the services
#
# So app changes are reviewed in ww4/openfumes and need no PR here. Everything
# that runs from that folder runs as an unprivileged user with no access to
# /home. Before the first release the scorer is skipped and the site is a 404.
#
# Reachability follows the house posture: nginx + ACME on the rosemaryacres
# domain, Tailscale/LAN only. TLS is not cosmetic: browsers give a page the
# phone's location and offline storage only over HTTPS.
{ config, lib, pkgs, ... }:

let
  domain = "openfumes.rosemaryacres.com";
  scorerPort = 4180;
  relayPort = 7777;

  root = "/var/lib/openfumes";
  current = "${root}/current";
  node = lib.getExe pkgs.nodejs_22;
  # What the relay runs with; its module does not expose the file.
  relayConfig = (pkgs.formats.json { }).generate "strfry.json" config.services.strfry.settings;

  # Public half of SCORER_SECRET_KEY in secrets/openfumes-env.yaml. The relay
  # takes price and points events from this key only. Change both together.
  scorerPubkey = "c0048aa0150541e41fbd32492a1334d90b1fbb5ec8d435ac3722a52e8c2ba31e";
in
{
  # EIA_API_KEY and SCORER_SECRET_KEY. Read by systemd as root.
  sops.secrets."openfumes-env" = {
    sopsFile = ../../secrets/openfumes-env.yaml;
    restartUnits = [ "openfumes-scorer.service" ];
  };

  systemd.tmpfiles.rules = [
    "d ${root} 0755 claude users -"
    "d ${root}/releases 0755 claude users -"
  ];

  # --- relay --------------------------------------------------------------
  services.strfry = {
    enable = true;
    settings = {
      # The default reserves 10 TB of address space for the database.
      dbParams.mapsize = 10737418240; # 10 GB
      relay = {
        port = relayPort;
        nofiles = 65536;
        info = {
          name = "OpenFumes";
          description = "Fuel price reports. Private test copy.";
        };
        # --jitless because the unit forbids writable executable memory.
        writePolicy.plugin = "SCORER_PUBKEY=${scorerPubkey} ${node} --jitless ${current}/infra/write-policy.mjs";
      };
    };
  };

  # strfry starts its write policy with `sh`, looked up on PATH, which a NixOS
  # unit does not have. Without it every event is refused as an internal error.
  systemd.services.strfry.path = [ pkgs.bash ];

  # --- scorer -------------------------------------------------------------
  systemd.services.openfumes-scorer = {
    description = "OpenFumes — scores price reports and serves the API";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" "strfry.service" ];

    unitConfig.ConditionPathExists = [ "${current}/apps/scorer/src/main.ts" "${root}/stations.ndjson" ];

    environment = {
      RELAY_URLS = "ws://127.0.0.1:${toString relayPort}";
      HOST = "127.0.0.1";
      PORT = toString scorerPort;
      DB_PATH = "/var/lib/openfumes-scorer/scorer.sqlite";
      STATIONS_PATH = "${root}/stations.ndjson";
      # OSRM's public demo server. Fine for one household trying the app; a
      # public launch needs its own router.
      ROUTER_URL = "https://router.project-osrm.org";
    };

    serviceConfig = {
      EnvironmentFile = config.sops.secrets."openfumes-env".path;
      WorkingDirectory = "${current}/apps/scorer";
      ExecStart = "${node} --import tsx src/main.ts";
      Restart = "on-failure";
      RestartSec = "10s";

      DynamicUser = true;
      StateDirectory = "openfumes-scorer";
      MemoryMax = "1G";

      # No MemoryDenyWriteExecute: node compiles JavaScript at run time.
      CapabilityBoundingSet = "";
      LockPersonality = true;
      NoNewPrivileges = true;
      PrivateDevices = true;
      ProtectClock = true;
      ProtectControlGroups = true;
      ProtectHome = true;
      ProtectHostname = true;
      ProtectKernelLogs = true;
      ProtectKernelModules = true;
      ProtectKernelTunables = true;
      ProtectProc = "invisible";
      RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
      RestrictNamespaces = true;
      RestrictRealtime = true;
      SystemCallArchitectures = "native";
      SystemCallFilter = [ "@system-service" "~@privileged" ];
    };
  };

  # --- backup -------------------------------------------------------------
  # Copies that are safe to restore from, for restic to pick up at 02:30
  # (homelab.backup.paths). A plain copy of the live databases could catch them
  # half written. The signed events cannot be recreated: without them every
  # price, point and unpaid pledge is gone. Restoring: docs/runbook.md in
  # ww4/openfumes.
  systemd.services.openfumes-backup = {
    description = "OpenFumes — copy the relay and scorer databases";
    startAt = "02:10";
    path = [ pkgs.sqlite config.services.strfry.package ];
    serviceConfig = {
      Type = "oneshot";
      UMask = "0077";
      StateDirectory = "openfumes-backup";
      StateDirectoryMode = "0700";
    };
    script = ''
      set -euo pipefail
      cd /var/lib/openfumes-backup
      db=/var/lib/private/openfumes-scorer/scorer.sqlite
      [ -f "$db" ] || { echo "no scorer database at $db" >&2; exit 1; }
      rm -f scorer.sqlite.tmp
      sqlite3 "$db" ".timeout 10000" ".backup scorer.sqlite.tmp"
      [ "$(sqlite3 scorer.sqlite.tmp 'PRAGMA integrity_check')" = ok ]
      mv scorer.sqlite.tmp scorer.sqlite

      strfry --config=${relayConfig} export > events.jsonl.tmp
      [ -s events.jsonl.tmp ] || { echo "the relay exported nothing" >&2; exit 1; }
      mv events.jsonl.tmp events.jsonl
      echo "$(wc -l < events.jsonl) events, $(stat -c %s scorer.sqlite) byte scorer database"
    '';
  };

  # A new release restarts both users of it, so the agent needs no sudo.
  systemd.paths.openfumes-released = {
    description = "OpenFumes — watch for a new release";
    wantedBy = [ "multi-user.target" ];
    pathConfig.PathChanged = "${root}/released";
  };
  systemd.services.openfumes-released = {
    description = "OpenFumes — restart on a new release";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${config.systemd.package}/bin/systemctl restart strfry.service openfumes-scorer.service";
    };
  };

  # --- publication --------------------------------------------------------
  services.nginx.virtualHosts.${domain} = {
    forceSSL = true;
    enableACME = true;
    acmeRoot = null;
    root = "${current}/apps/web/dist";

    locations."/" = {
      tryFiles = "$uri $uri/ =404";
      # Ask again on every visit, so a new release reaches the phone at once.
      # The service worker keeps its own copy for offline use.
      extraConfig = ''
        add_header Cache-Control "no-cache";
      '';
    };
    # File names here contain a hash of their contents.
    locations."/assets/".extraConfig = ''
      add_header Cache-Control "public, max-age=31536000, immutable";
    '';
    locations."/v1/" = {
      proxyPass = "http://127.0.0.1:${toString scorerPort}";
      extraConfig = ''
        proxy_set_header Host $host;
      '';
    };
    locations."= /relay" = {
      proxyPass = "http://127.0.0.1:${toString relayPort}/";
      proxyWebsockets = true;
      extraConfig = ''
        proxy_set_header Host $host;
        proxy_read_timeout 1h;
      '';
    };
  };
}
