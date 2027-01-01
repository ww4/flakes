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
# Exposure: https://ha.rosemaryacres.com (Chris named it 2026-12-07), the
# house proxy vhost like every other service: TLS by ACME DNS-01, tailnet + LAN
# only through the global nginx source-gate (homelab-modules nginx-access).
# NOT behind Authelia/forward-auth: HA has its own login, and the companion
# app, long-lived tokens and the websocket API all break behind forward-auth.
# Direct http://<gromit>:8123 on the LAN and tailnet stays open too (the
# Jellyfin 8096 pattern, networking.nix): it is the way in if nginx or the
# cert is broken, and what the local consumers (Prometheus, the registry
# units) use.
#
# Behind the proxy HA must trust it (use_x_forwarded_for + trusted_proxies),
# or it answers every proxied request 400. Those live in .storage/http now,
# not YAML; the preStart below keeps them set (see hassHttpStore).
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

  # The nixos-26.11 package set HA comes from (see "Package" in the header).
  # Custom components must come from the SAME set, so they are built against
  # HA's own Python.
  hassPkgs = import nixpkgs-hass { inherit (pkgs.stdenv.hostPlatform) system; };

  # HA's web-server settings live in .storage/http since 2026.11 (store v3:
  # {stable, pending, yaml_migration_done}; components/http/config.py). Edit
  # that file before HA starts rather than going through the UI/API: an API
  # change is a 5-minute "pending" trial that auto-reverts unless someone
  # confirms it in the browser, which cannot be deterministic. Runs as hass,
  # so ownership is unchanged; atomic (temp file + rename in the same
  # directory), mode 0600 like HA's own private store; the file is only
  # rewritten when its CONTENT would change (compared as data, not bytes).
  #
  # 1. Port: one-time move of the 8124 HA stored on 2026-12-07 to 8123. Only a
  #    stable or pending server_port of exactly 8124; any other port is left,
  #    so a port Chris later picks in the UI is never overridden.
  # 2. Proxy trust for the ha.rosemaryacres.com vhost: use_x_forwarded_for
  #    true, and 127.0.0.1/32 + ::1/128 ADDED to trusted_proxies (any others
  #    already there are kept). Stored in HA's normalised form (what its
  #    schema's ip_network() writes), because a stored config is NOT re-run
  #    through the schema on load. Applied to stable and, if one is staged, to
  #    pending (a pending config is what the next start tries).
  # 3. Fresh install (no file): seed a VERSION 1 store holding only the two
  #    proxy keys. HA migrates a v1 store through its own schema (the
  #    v1->v2->v3 path in _HTTPStore._async_migrate_func): every other key gets
  #    HA's own default (port 8123 included) and the metadata is added by HA,
  #    so nothing here hand-writes HA's internal format. Writing a v3 store
  #    instead would mean copying every default (ssl_profile enum names,
  #    login threshold, CORS) and breaking when HA changes one.
  hassHttpStore = pkgs.writeShellScript "hass-http-store" ''
    set -euo pipefail
    f="''${1:-${hassDir}/.storage/http}"
    jq=${lib.getExe pkgs.jq}
    if [ ! -f "$f" ]; then
      d=$(dirname "$f")
      [ -d "$d" ] || exit 0  # no .storage at all: HA has never run; it creates it
      tmp=$(mktemp "$f.XXXXXX")
      "$jq" -n '{version: 1, minor_version: 1, key: "http",
                 data: {use_x_forwarded_for: true, trusted_proxies: ["127.0.0.1/32", "::1/128"]}}' > "$tmp"
      chmod 0600 "$tmp"
      mv -f "$tmp" "$f"
      echo "hass-http-store: seeded proxy trust (v1 store; HA migrates it)"
      exit 0
    fi
    tmp=$(mktemp "$f.XXXXXX")
    trap 'rm -f "$tmp"' EXIT
    "$jq" '
      def proxy: .use_x_forwarded_for = true
        | .trusted_proxies = ((.trusted_proxies // []) + (["127.0.0.1/32", "::1/128"] - (.trusted_proxies // [])));
      def port: if .server_port == 8124 then .server_port = 8123 else . end;
      if (.version // 0) >= 2 then
        .data.stable |= (port | proxy)
        | if .data.pending != null then .data.pending |= (port | proxy) else . end
      else
        .data |= (port | proxy)
      end
    ' "$f" > "$tmp"
    # Compare as data, not bytes: HA writes its own JSON layout, so a byte
    # compare would rewrite (and log) on every start.
    if [ "$("$jq" -cS . "$f")" = "$("$jq" -cS . "$tmp")" ]; then exit 0; fi
    chmod 0600 "$tmp"
    mv -f "$tmp" "$f"
    trap - EXIT
    echo "hass-http-store: updated stored http config (port 8124->8123 and/or proxy trust)"
  '';
in
{
  imports = [
    # Floors, labels, areas, device names and entity IDs: declared there and
    # converged through the API (HA keeps them out of YAML).
    ./home-assistant-registry.nix
    # House alerts: rest_commands to the switchboard hook (push, then phone calls).
    ./home-assistant-alerts.nix
    # Circuit power from the Refoss EM16P, and the freezer alerts it feeds.
    ./home-assistant-power.nix
    ./minisplit-defrost.nix
    # Living-room thermostat: trims the mini split from the room thermometer.
    ./home-assistant-thermostat.nix
    # Living-room stereo: standby after 30 min of nothing playing, and overnight.
    ./home-assistant-stereo.nix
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
      package = hassPkgs.home-assistant;
      # Tuya Local (make-all/tuya-local): the living-room Turbro LL12k23 mini
      # split, LOCALLY (its cloud is cut, see modules/services/minisplit.nix).
      # Added 2026-12-14 so HA gets a climate entity. The device itself is added
      # through the UI config flow (IP, device id, local key, protocol 3.5), so
      # the local key lives in HA's .storage, not in this repo.
      # ⚠️ Tuya modules often take ONE local client at a time, and this one
      # holds a persistent connection: the `minisplit` CLI, its DP logger and
      # homelab-mcp's minisplit tools may lose the unit while HA has it.
      customComponents = [ hassPkgs.home-assistant-custom-components.tuya_local ];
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
      ${hassHttpStore}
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

    # https://ha.rosemaryacres.com, see "Exposure" in the header. The shared
    # house vhost (websockets on: the frontend lives on /api/websocket).
    # Buffering off so the event stream and long-polls flow; long read
    # timeout so an idle websocket is not cut at nginx's 60 s default.
    services.nginx.virtualHosts."ha.rosemaryacres.com" =
      import ../lib/proxy-vhost.nix {
        inherit port;
        extraConfig = ''
          proxy_buffering off;
          proxy_read_timeout 1h;
          proxy_send_timeout 1h;
        '';
      };

    services.prometheus.scrapeConfigs = [{
      job_name = "home-assistant";
      metrics_path = "/api/prometheus";
      # 15 s = the Refoss poll rate (home-assistant-power.nix).
      scrape_interval = "15s";
      static_configs = [{ targets = [ "127.0.0.1:${toString port}" ]; }];
    }];
  };
}
