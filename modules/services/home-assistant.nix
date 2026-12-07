# Home Assistant: the house's device hub (power, HVAC, humidity, water).
#
# Decided 2026-11-29 (Chris): HA runs NATIVELY on gromit through the NixOS
# module, not as HA OS, not in a VM, not on Wallace (dual-boots Windows for
# games) and not on a separate HA Green. Measured headroom at the time: 4
# cores at ~34 % average / 45 % p95, >= 14.7 GB RAM always free, 201 GB free on
# the root NVMe. HA at this scale wants ~0.5-1 GB and a few % of one core.
# Plan of record: nixos-homelab-improvements docs/home-assistant-plan-2026-11.md.
#
# This is the FOUNDATION only. Devices are added later, mostly through the UI
# (config entries live in /var/lib/hass/.storage, not in this file):
#   refoss     Refoss EM16P energy monitor (ordered 2026-11-29), local API
#   esphome    the ESPHome devices: Bluetooth proxies, meter camera, sensors.
#              HA connects OUT to them on their native API (tcp/6053), so no
#              inbound firewall rule is needed for that.
#   bluetooth  gromit's own USB adapter (TP-Link UB500, Realtek RTL8761BU,
#              plugged in 2026-12-06) through BlueZ, plus any ESPHome
#              Bluetooth proxies relaying over Wi-Fi for rooms it can't reach
#   govee_ble  the Govee thermo-hygrometers, heard passively (no pairing)
#   (midea     the two Midea dehumidifiers: NOT available in this nixpkgs' HA;
#              later, via the midea_ac_lan custom component)
#   prometheus HA states -> the existing Prometheus/Grafana for long history
#
# ⚠️ NOT here on purpose: any Tuya / tuya-local integration. The Turbro mini
# split is owned by modules/services/minisplit.nix (CLI, homelab-mcp tools,
# dp logger). Tuya units allow few local sessions, so a second owner would
# fight the first. Moving it under HA is its own later PR.
#
# Exposure: no public hostname, no nginx vhost, no DNS record yet. Chris names
# services; until he does, HA is reachable directly on the LAN and tailnet at
# http://<gromit>:8123, the same way Jellyfin's 8096 is (networking.nix).
#
# Port: HA's standard 8123, set NOWHERE in HA's config. Since HA 2026.11 the
# web server (`http:`) is configured in the UI (Settings > System > Network)
# and kept in /var/lib/hass/.storage/http; a YAML `http:` block raises a
# repair that breaks in 2027.2. A from-scratch HA with no stored config binds
# its built-in default, 8123, so leaving the port unset is what makes a
# rebuild land on the right port. History: until 2026-12-07 HA ran on 8124
# because newsdesk's grading endpoint held 127.0.0.1:8123 (HA binds every
# address, so they collided). Newsdesk moved to 8131 in the same change, and
# the preStart below moves the port HA had already stored (8124) to 8123.
#
# Recorder: HA's default SQLite in /var/lib/hass (10 days of detail). Long-term
# history goes to Prometheus. Deliberately NOT PostgreSQL: gromit's PG14 is EOL
# 2026-11-12 and due for its own migration.
#
# First run: Chris creates the owner account in the web UI (onboarding). That
# step also sets the home location, time zone and units. So the `homeassistant:`
# block is forced EMPTY below: HA locks the whole General settings page in the
# UI as soon as any of those keys appears in YAML, and the NixOS module would
# otherwise inject `time_zone` from time.timeZone (seen in the 2026-11-29
# build). Onboarding's location step needs that page editable.
#
# Package: HA comes from the nixpkgs-hass input (nixos-26.11, HA 2026.11), NOT
# the main 26.05 pin (HA 2026.5). Since early Dec 2026 CARTO watermarks every
# keyless tile "API KEY REQUIRED", and 2026.5's map drew CARTO tiles with no
# place to enter a key. HA 2026.9 added map_tiles (pulled in by `frontend`):
# HA proxies OpenStreetMap tiles itself, no key.
#
# The NixOS MODULE comes from 26.11 too (disabledModules + import below). The
# 26.05 module always rendered an `http:` block (server_host and server_port
# were options with defaults), which HA 2026.11 flags as deprecated YAML; the
# 26.11 module dropped those options (and `openFirewall`, unused here). It
# applies extraComponents by overriding the package below. Drop the input,
# the module swap and the package line together when the main pin moves to
# 26.11.
{ config, lib, pkgs, nixpkgs-hass, ... }:

let
  # HA's built-in default. NOT passed to HA (see the header); only our own
  # consumers use it: the firewall, the Prometheus scrape, and the registry
  # units (through homelab.home-assistant.port).
  port = 8123;
  hassDir = config.services.home-assistant.configDir;

  # One-time move of the port HA already stored. HA 2026.11 migrated our old
  # `http: server_port: 8124` into .storage/http on 2026-12-07 and ignores
  # YAML from then on, so dropping the YAML alone would leave HA on 8124.
  # Edit the store before HA starts rather than going through the UI/API: an
  # API change is a 5-minute "pending" trial that auto-reverts unless someone
  # confirms it in the browser, which cannot be deterministic.
  # Rewrites only a stable or pending server_port of exactly 8124; everything
  # else in the file is left as it is. No store (fresh install) or any other
  # port: no-op, so a port Chris later picks in the UI is never overridden.
  # Atomic (temp file + rename in the same directory), mode 0600 like HA's own
  # private store; runs as hass, so ownership is unchanged. Safe to delete
  # once deployed and confirmed on 8123.
  migrateHttpPort = pkgs.writeShellScript "hass-http-port-8124-to-8123" ''
    set -euo pipefail
    f="''${1:-${hassDir}/.storage/http}"
    [ -f "$f" ] || exit 0
    jq=${lib.getExe pkgs.jq}
    if "$jq" -e '.data.stable.server_port == 8124 or (.data.pending // {}).server_port == 8124' "$f" >/dev/null; then
      tmp=$(mktemp "$f.XXXXXX")
      "$jq" '
        if .data.stable.server_port == 8124 then .data.stable.server_port = 8123 else . end
        | if (.data.pending // {}).server_port == 8124 then .data.pending.server_port = 8123 else . end
      ' "$f" > "$tmp"
      chmod 0600 "$tmp"
      mv -f "$tmp" "$f"
      echo "hass-http-port: stored server_port 8124 -> 8123"
    fi
  '';
in
{
  imports = [
    # Floors, labels, areas, device names and entity IDs: declared there and
    # converged through the API (HA keeps them out of YAML).
    ./home-assistant-registry.nix
    "${nixpkgs-hass}/nixos/modules/services/home-automation/home-assistant.nix"
  ];
  disabledModules = [ "services/home-automation/home-assistant.nix" ];

  options.homelab.home-assistant.port = lib.mkOption {
    type = lib.types.port;
    default = port;
    readOnly = true;
    internal = true;
    description = "The port HA listens on (its built-in default), for our own consumers.";
  };

  config = {
    services.home-assistant = {
      enable = true;
      package = (import nixpkgs-hass {
        inherit (pkgs.stdenv.hostPlatform) system;
      }).home-assistant;
      extraComponents = [
        # what onboarding and the default UI need (nixpkgs' recommended set)
        "default_config"
        "met"
        "isal"
        # planned devices (see the header)
        "esphome"
        "bluetooth"
        "govee_ble"
        "refoss"
        # "midea" is NOT in this nixpkgs' HA (2026-11-29 build: not a valid
        # component). The dehumidifiers come later via the midea_ac_lan custom
        # component, in its own PR.
        "prometheus"
      ];
      config = {
        default_config = { };
        homeassistant.time_zone = lib.mkForce null; # nulls are dropped when the YAML is rendered
        # No `http:` here on purpose: see "Port" in the header.
        # /api/prometheus without a token. The scrape below runs on the same box,
        # and the port is only open to the LAN and the tailnet. The exposed data is
        # sensor states (watts, temperatures, humidity), nothing that controls a
        # device. The alternative, a long-lived token, cannot exist until Chris
        # has finished onboarding, which would leave the scrape broken until then.
        prometheus = {
          requires_auth = false;
        };
        # Let the UI's automation, scene and script editors save. The files are
        # created empty below; configuration.yaml itself stays Nix-owned and
        # read-only.
        "automation ui" = "!include automations.yaml";
        "scene ui" = "!include scenes.yaml";
        "script ui" = "!include scripts.yaml";
      };
    };

    systemd.services.home-assistant.preStart = lib.mkBefore ''
      ${migrateHttpPort}
    '';

    systemd.tmpfiles.rules = [
      "f ${hassDir}/automations.yaml 0644 hass hass"
      "f ${hassDir}/scenes.yaml 0644 hass hass"
      "f ${hassDir}/scripts.yaml 0644 hass hass"
    ];

    # BlueZ for the USB Bluetooth adapter. HA's bluetooth integration talks to
    # bluetoothd over D-Bus; without it the adapter sits DOWN (hci0 was found
    # and its rtl8761bu firmware loaded, but nothing brought it up).
    hardware.bluetooth = {
      enable = true;
      powerOnBoot = true;
    };

    # LAN + tailnet only, the Jellyfin pattern (modules/networking.nix).
    # mDNS (udp/5353) for ESPHome/Govee discovery is already open: avahi's
    # openFirewall in modules/desktop.nix.
    networking.firewall.interfaces."enp3s0".allowedTCPPorts = [ port ];
    networking.firewall.interfaces."tailscale0".allowedTCPPorts = [ port ];

    services.prometheus.scrapeConfigs = [{
      job_name = "home-assistant";
      metrics_path = "/api/prometheus";
      scrape_interval = "60s";
      static_configs = [{ targets = [ "127.0.0.1:${toString port}" ]; }];
    }];
  };
}
