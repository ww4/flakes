# Home Assistant's registries, declared: floors, labels, areas, device names
# and entity IDs. Imported by home-assistant.nix.
#
# Why: rebuilding HA from scratch is the classic pain. Some of HA's state can
# live in configuration.yaml (Nix-owned in home-assistant.nix: automations,
# template/min_max/utility_meter helpers, YAML dashboards). The registries
# cannot: HA dropped YAML for areas, floors, labels, device names and entity IDs,
# and keeps them in /var/lib/hass/.storage. This file is the record of what they
# should be, and home-assistant-reconcile.py converges HA on it through the
# websocket API after every HA start and every change to the spec below.
#
# Three tiers, so a rebuild knows what to expect:
#   YAML (Nix)       automations, helpers, dashboards: rebuilt by a deploy
#   this spec        floors, labels, areas, device names/areas, entity IDs
#   backup only      long-term statistics, recorder history, integration
#                    pairings/keys (/var/lib/hass is in the restic critical tier).
#                    Long-term readings are ALSO scraped into Prometheus.
#
# From-scratch rebuild (no backup): onboarding in the web UI (creates the owner
# account) -> a new long-lived token (Profile -> Security) -> re-encrypt it into
# secrets/home-assistant-token.yaml -> deploy. Restoring /var/lib/hass from
# backup keeps the old token valid, so a restore needs none of that.
#
# The reconcile ADDS and UPDATES only, never deletes. An area or label made in
# the UI and absent here is reported in the unit's log and left alone; a label
# added in the UI to an area here is kept (labels are unioned). To make
# something permanent, add it here.
#
# Devices are matched by Bluetooth MAC. A device in this spec that HA has not
# paired yet (sensor not installed, or out of radio range) is skipped with a
# log line, not an error; it converges on the first run after it appears.
# Every entity of a device gets `<domain>.<entityPrefix>_<key>`, where <key> is
# the integration's unique_id suffix (govee_ble: temperature, humidity,
# battery, signal_strength). Convention: name each Govee "Thermometer" and
# prefix `<area>_thermometer`.
#
# Deploy behaviour: the unit is Type=exec, so a deploy does not wait for it.
# HA can take minutes to start, and a oneshot blocking on that would turn a
# slow start into a failed comin deploy. The script waits up to 10 minutes for
# HA to accept auth. A rejected token or an API error fails the unit (exit 1);
# HA never coming up fails it with exit 2. Either way it shows as a failed
# unit, it just doesn't hold the deploy hostage.
#
# Run it by hand (dry): see the unit's ExecStart for the exact paths, then add
# --dry --token-file <a readable copy of the token>.
{ config, lib, pkgs, ... }:

let
  spec = {
    floors = {
      ground_level = { name = "Ground Level"; level = 0; }; # "the basement"; walk-out level, garage too
      main_floor = { name = "Main Floor"; level = 1; };      # upstairs
    };

    labels = {
      # The two heating zones: which rooms each mini split is meant to carry.
      "Turbro zone" = { icon = "mdi:hvac"; color = "orange"; };
      "Costway zone" = { icon = "mdi:hvac"; color = "blue"; };
    };

    areas = {
      # icons: Living Room, Kitchen, Master Bedroom, Mudroom, Basement and Garage are
      # Chris's own picks from the UI; the rest were set at his request.
      "Living Room" = { floor = "main_floor"; icon = "mdi:sofa"; labels = [ "Turbro zone" ]; };
      "Kids' Bedroom" = { floor = "main_floor"; icon = "mdi:bunk-bed"; labels = [ "Turbro zone" ]; };
      "Playroom" = { floor = "main_floor"; icon = "mdi:teddy-bear"; labels = [ "Turbro zone" ]; };
      "Master Bedroom" = { floor = "main_floor"; icon = "mdi:bed"; labels = [ "Costway zone" ]; };
      "Bathroom" = { floor = "main_floor"; icon = "mdi:shower"; labels = [ "Costway zone" ]; };
      "Kitchen" = { floor = "main_floor"; icon = "mdi:kettle"; labels = [ "Costway zone" ]; };
      "Dining Room" = { floor = "main_floor"; icon = "mdi:silverware-fork-knife"; labels = [ "Costway zone" ]; };
      "Laundry" = { floor = "main_floor"; icon = "mdi:washing-machine"; };
      "Mudroom" = { floor = "main_floor"; icon = "mdi:archive"; };
      "Basement" = { floor = "ground_level"; icon = "mdi:home-floor-b"; };
      "Garage" = { floor = "ground_level"; icon = "mdi:garage"; };
      "Outdoors" = { floor = null; icon = "mdi:pine-tree"; };
    };

    devices = {
      # Govee H5100 thermo-hygrometers (govee_ble, passive Bluetooth).
      master-bedroom-thermometer = {
        mac = "D0:C8:45:06:35:47"; # label "3547"; heard by gromit's own adapter
        name = "Thermometer";
        area = "Master Bedroom";
        entityPrefix = "master_bedroom_thermometer";
      };
    };
  };

  specFile = pkgs.writeText "home-assistant-registry.json" (builtins.toJSON spec);
  python = pkgs.python3.withPackages (p: [ p.aiohttp ]);
in
{
  sops.secrets."home-assistant-token" = {
    sopsFile = ../../secrets/home-assistant-token.yaml;
    key = "home-assistant-token";
    # Read by systemd (root) for LoadCredential; the unit runs as a DynamicUser
    # and only sees its private copy. Owner-level HA token ("claude-agent").
  };

  systemd.services.home-assistant-reconcile = {
    description = "Converge Home Assistant floors/labels/areas/devices on the Nix spec";
    after = [ "home-assistant.service" ];
    wants = [ "home-assistant.service" ];
    # Re-run whenever HA (re)starts, and on boot.
    partOf = [ "home-assistant.service" ];
    wantedBy = [ "home-assistant.service" "multi-user.target" ];
    serviceConfig = {
      Type = "exec";
      RemainAfterExit = true; # stays active, so a changed spec (new ExecStart) restarts it on deploy
      ExecStart = lib.escapeShellArgs [
        "${python}/bin/python3" "-I" "${./home-assistant-reconcile.py}"
        "--spec" "${specFile}"
        "--token-file" "%d/token"
        "--url" "ws://127.0.0.1:${toString config.services.home-assistant.config.http.server_port}/api/websocket"
        "--wait" "600"
      ];
      LoadCredential = [ "token:${config.sops.secrets."home-assistant-token".path}" ];
      DynamicUser = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      PrivateDevices = true;
      NoNewPrivileges = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
      IPAddressDeny = "any";
      IPAddressAllow = "localhost";
      RestrictNamespaces = true;
      LockPersonality = true;
      SystemCallArchitectures = "native";
      CapabilityBoundingSet = "";
    };
  };
}
