# Home Assistant's registries, declared: floors, labels, areas, device names
# and entity IDs. Imported by home-assistant.nix.
#
# Why: rebuilding HA from scratch is the classic pain. Some of HA's state can
# live in configuration.yaml (Nix-owned in home-assistant.nix: automations,
# template/min_max/utility_meter helpers, YAML dashboards). The registries
# cannot: HA dropped YAML for areas, floors, labels, device names and entity IDs,
# and keeps them in /var/lib/hass/.storage. home-assistant-registry.json is the
# record of what they should be.
#
# Three tiers, so a rebuild knows what to expect:
#   YAML (Nix)       automations, helpers, dashboards: rebuilt by a deploy
#   the JSON spec    floors, labels, areas, device names/areas, entity IDs,
#                    and core settings (see "core" below)
#   backup only      long-term statistics, recorder history, integration
#                    pairings/keys (/var/lib/hass is in the restic critical tier).
#                    Long-term readings are ALSO scraped into Prometheus.
#
# The UI is the editor, the repo is the record (decided 2026-12-07):
#   home-assistant-reconcile       after every HA start and every spec change:
#                                  creates what is missing, fills empty fields,
#                                  applies values the spec CHANGED since it last
#                                  ran, and leaves values changed in the UI alone
#                                  (logged as drift). A three-way merge against
#                                  its last-applied copy in StateDirectory.
#   home-assistant-registry-watch  follows HA's registry events; after 10 quiet
#                                  minutes it rewrites the JSON from HA's live
#                                  state and opens or updates ONE PR (branch
#                                  ha-registry-drift). If HA matches main again,
#                                  it closes that PR. It never touches main, and
#                                  it skips its check while main's JSON differs
#                                  from the deployed one (a deploy is pending).
# So: change something in the UI -> a PR appears -> merging it changes nothing
# in HA, it only records it. Closing the PR instead means "unwanted": run the
# reconcile by hand with --enforce to put the spec's values back.
# Removing a floor/label/area from the JSON (by merging a PR) deletes it from HA;
# devices are never deleted. Rename areas in the UI, not in the JSON: an area is
# keyed by its name, so a JSON rename is a delete plus a create.
#
# The JSON must stay in canonical form (sorted keys, 2-space indent, trailing
# newline) so the watcher's rewrites are minimal diffs; the build fails if it
# isn't. Fix with: python3 home-assistant-registry.py fmt <file>.
#
# "core" = Settings -> System -> General: country, currency, elevation,
# external_url, language, time_zone, unit_system. Read with get_config, written with config/core/update,
# watched via the core_config_updated event, same UI-wins three-way merge.
# This only works because home-assistant.nix forces the `homeassistant:` YAML
# block EMPTY: with any core key in YAML, HA marks the config YAML-owned and
# refuses edits (the reconcile then logs a note and skips the section).
# ⚠️ Deliberately NOT tracked: latitude, longitude and the home zone radius.
# This repo is PUBLIC (Forgejo private=false, mirrored to GitHub), so the
# house's coordinates must never be committed; and onboarding asks for the
# location again on a from-scratch rebuild, so nothing is lost. (location_name
# and internal_url aren't tracked either: unset, HA finds its own LAN address,
# and a fixed one would put the house's LAN IP in a public repo.)
#
# Provenance for the values in the JSON (JSON has no comments):
#   core     seeded 2026-12-07 from HA's live values, right after Chris set
#            the elevation in the UI. external_url added with the
#            ha.rosemaryacres.com vhost (same day), not from the UI.
#   floors   ground_level = "the basement", the walk-out level, garage too;
#            main_floor = upstairs.
#   labels   Turbro zone / Costway zone: the rooms each mini split is meant to carry.
#   icons    Living Room, Kitchen, Master Bedroom, Mudroom, Basement and Garage
#            are Chris's own picks from the UI; the rest were set at his request.
#   devices  matched by MAC (Bluetooth address, else network MAC). The master
#            bedroom Govee H5100 is D0:C8:45:06:35:47 (label "3547"), heard by
#            gromit's own adapter. Convention: name each Govee "Thermometer"
#            and prefix `<area>_thermometer`; every entity of a device becomes
#            `<domain>.<entityPrefix>_<key>`, <key> being the govee_ble unique_id
#            suffix (temperature, humidity, battery, signal_strength).
#            A device in the spec that HA has not paired yet is skipped with a
#            log line. The watcher adopts a NEW device only if it belongs to
#            govee_ble, esphome, refoss or bluetooth AND Chris named it or put it
#            in a room in the UI; HA's own service devices are ignored.
#
# From-scratch rebuild (no backup): onboarding in the web UI (creates the owner
# account) -> a new long-lived token (Profile -> Security) -> re-encrypt it into
# secrets/home-assistant-token.yaml -> deploy. Restoring /var/lib/hass from
# backup keeps the old token valid, so a restore needs none of that.
#
# Deploy behaviour: the reconcile unit is Type=exec, so a deploy does not wait
# for HA (which can take minutes to start). It waits up to 10 minutes for HA to
# accept auth. A rejected token or an API error fails the unit (exit 1); HA never
# coming up fails it with exit 2. Drift is NOT a failure.
#
# By hand (as root; the token is the sops path):
#   dry run      <the unit's ExecStart> --dry
#   spec wins    <the unit's ExecStart> --enforce
#   watcher test home-assistant-registry.py watch --spec <json> --token-file <t>
#                  --base <json> --no-push --once
{ config, lib, pkgs, ... }:

let
  python = pkgs.python3.withPackages (p: [ p.aiohttp ]);
  script = ./home-assistant-registry.py;
  haPort = toString config.homelab.home-assistant.port;
  forgePort = toString config.services.forgejo.settings.server.HTTP_PORT;

  # The spec, refusing to build unless it is in canonical form.
  specFile = pkgs.runCommand "home-assistant-registry.json" { } ''
    ${python}/bin/python3 -I ${script} fmt --check ${./home-assistant-registry.json}
    cp ${./home-assistant-registry.json} $out
  '';

  hardening = {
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
    # HA and Forgejo both live on this box (Forgejo on 127.0.0.1:HTTP_PORT),
    # so neither unit needs anything but loopback.
    IPAddressDeny = "any";
    IPAddressAllow = "localhost";
    RestrictNamespaces = true;
    LockPersonality = true;
    SystemCallArchitectures = "native";
    CapabilityBoundingSet = "";
  };
in
{
  sops.secrets."home-assistant-token" = {
    sopsFile = ../../secrets/home-assistant-token.yaml;
    key = "home-assistant-token";
    # Read by systemd (root) for LoadCredential; the units run as DynamicUsers
    # and only see their private copy. Owner-level HA token ("claude-agent").
  };

  # The ww4-bot Forgejo token, for the watcher's drift PRs. NOTE: Forgejo
  # tokens belong to a USER, not a repo: this one can do anything ww4-bot can
  # (it is the same token the agent uses for its own PRs). The watcher only
  # ever writes branch ha-registry-drift and its one PR in ww4/flakes.
  sops.secrets."ha-registry-forgejo-token" = {
    sopsFile = ../../secrets/ha-registry-forgejo-token.yaml;
    key = "ha-registry-forgejo-token";
  };

  systemd.services.home-assistant-reconcile = {
    description = "Converge Home Assistant floors/labels/areas/devices on the spec";
    after = [ "home-assistant.service" ];
    wants = [ "home-assistant.service" ];
    # Re-run whenever HA (re)starts, and on boot.
    partOf = [ "home-assistant.service" ];
    wantedBy = [ "home-assistant.service" "multi-user.target" ];
    serviceConfig = hardening // {
      Type = "exec";
      RemainAfterExit = true; # stays active, so a changed spec (new ExecStart) restarts it on deploy
      StateDirectory = "home-assistant-registry"; # last-applied.json, for the three-way merge
      ExecStart = lib.escapeShellArgs [
        "${python}/bin/python3" "-I" "${script}" "reconcile"
        "--spec" "${specFile}"
        "--token-file" "%d/token"
        "--url" "ws://127.0.0.1:${haPort}/api/websocket"
        "--state" "%S/home-assistant-registry/last-applied.json"
        "--wait" "600"
      ];
      LoadCredential = [ "token:${config.sops.secrets."home-assistant-token".path}" ];
    };
  };

  systemd.services.home-assistant-registry-watch = {
    description = "Turn Home Assistant registry changes made in the UI into a flakes PR";
    after = [ "home-assistant.service" "forgejo.service" ];
    wantedBy = [ "multi-user.target" ];
    # It reconnects by itself when HA restarts. It exits only on a rejected HA
    # token (exit 1): then retry slowly rather than hammer HA's auth.
    startLimitIntervalSec = 0;
    serviceConfig = hardening // {
      Type = "exec";
      Restart = "on-failure";
      RestartSec = "15min";
      ExecStart = lib.escapeShellArgs [
        "${python}/bin/python3" "-I" "${script}" "watch"
        "--spec" "${specFile}"
        "--token-file" "%d/token"
        "--url" "ws://127.0.0.1:${haPort}/api/websocket"
        "--forge-api" "http://127.0.0.1:${forgePort}/api/v1"
        "--forge-token-file" "%d/forge"
        "--repo" "ww4/flakes"
        "--debounce" "600"
      ];
      LoadCredential = [
        "token:${config.sops.secrets."home-assistant-token".path}"
        "forge:${config.sops.secrets."ha-registry-forgejo-token".path}"
      ];
    };
  };
}
