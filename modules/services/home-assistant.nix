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
# http://<gromit>:8124, the same way Jellyfin's 8096 is (networking.nix).
#
# Port 8124, NOT HA's usual 8123: 127.0.0.1:8123 is already the newsdesk
# grading endpoint (modules/services/newsdesk, gradePort). HA's default
# server_host is every address, so 8123 would collide.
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
# HA proxies OpenStreetMap tiles itself, no key. The NixOS module is still the
# 26.05 one; it applies extraComponents by overriding this package. Drop the
# input and this line when the main pin moves to 26.11.
{ config, lib, pkgs, nixpkgs-hass, ... }:

let
  port = 8124;
in
{
  # Floors, labels, areas, device names and entity IDs: declared there and
  # converged through the API (HA keeps them out of YAML).
  imports = [ ./home-assistant-registry.nix ];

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
      http = {
        server_port = port;
      };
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

  systemd.tmpfiles.rules = [
    "f ${config.services.home-assistant.configDir}/automations.yaml 0644 hass hass"
    "f ${config.services.home-assistant.configDir}/scenes.yaml 0644 hass hass"
    "f ${config.services.home-assistant.configDir}/scripts.yaml 0644 hass hass"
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
}
