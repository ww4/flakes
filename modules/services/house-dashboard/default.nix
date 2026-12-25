# house-dashboard: the house's power and temperatures as one good-looking page.
#
# Asked for by Chris 2026-12-24: he likes what Home Assistant's "Power
# (draft)" dashboard shows and wanted it to look slick, HA or not. A 3D
# cutaway of the house lights each room by the watts it is using; dragging
# across the 24 h chart replays the day. Below it: what is running, today by
# appliance in kWh and dollars, temperatures, compressor runs, 30 days of
# utility use against last year.
#
# Read-only, and quiet by design:
#   - Data comes from Prometheus (HA's exporter), owen-usage and roku-api (is
#     the TV playing), all on loopback. It holds no Home Assistant token and cannot control anything.
#   - No timers, no state, no writes. The page asks every 10 s only while it
#     is on screen, so an unattended tab costs nothing overnight. Home
#     Assistant asks for the lights every 30 s (below). And
#     Prometheus lives on the NVMe, so it never wakes a pool drive.
#
# Exposure: the shared house vhost (tailnet + LAN through the global nginx
# source-gate). No login, like the other read-only pages.
#
# Room positions, appliance positions and load groups are in web/scene.js.
# When a clamp moves in home-assistant-power.nix, update DEVICES there too.
{ config, pkgs, ... }:

let
  port = 9211;
  host = "house.rosemaryacres.com";

  npm = path: hash: pkgs.fetchurl { url = "https://cdn.jsdelivr.net/npm/${path}"; inherit hash; };
  web = pkgs.runCommand "house-dashboard-web" { } ''
    mkdir $out
    cp ${./web}/* $out/
    cp ${npm "three@0.160.0/build/three.min.js" "sha256-FwxnifQyF8lrMXD0tC+v4TXef3zUhJekIY+XV+4dSfo="} $out/three.min.js
    cp ${npm "@fontsource-variable/instrument-sans@5.3.1/files/instrument-sans-latin-wdth-normal.woff2" "sha256-i3TpvG5BXVZKX/0yElyS/9ULFjUEPndUPLhx4KPPyvI="} $out/instrument-sans.woff2
  '';
  server = pkgs.writers.writePython3Bin "house-dashboard" {
    flakeIgnore = [ "E501" "W503" "W504" ];
  } (builtins.readFile ./server.py);
in
{
  systemd.services.house-dashboard = {
    description = "house-dashboard: live house power and temperature page";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" ];
    environment = {
      HOUSE_DASHBOARD_PORT = toString port;
      HOUSE_DASHBOARD_WEB = "${web}";
      # All-in Owen Electric rate, $/kWh (same figure as homepage.nix and HA).
      HOUSE_DASHBOARD_RATE = "0.124";
      HOUSE_DASHBOARD_ZONE = config.time.timeZone;
      PYTHONTZPATH = "${pkgs.tzdata}/share/zoneinfo";
    };
    serviceConfig = {
      ExecStart = "${server}/bin/house-dashboard";
      DynamicUser = true;
      Restart = "on-failure";
      RestartSec = 10;
      MemoryMax = "256M";
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      PrivateDevices = true;
      NoNewPrivileges = true;
      ProtectKernelTunables = true;
      ProtectControlGroups = true;
      RestrictAddressFamilies = [ "AF_INET" "AF_INET6" ];
      IPAddressDeny = "any";
      IPAddressAllow = "localhost";
    };
  };

  # Which lights are on, back into Home Assistant as read-only sensors (Chris,
  # 2026-12-24): history, and something for automations to go on. They come from
  # two clamps' watts (LOADS and CANS in server.py), so nothing here can switch a
  # light. Every 30 s, about 0.1 s of work each.
  services.home-assistant.extraComponents = [ "rest" ];
  services.home-assistant.config.rest = [{
    resource = "http://127.0.0.1:${toString port}/api/lights";
    scan_interval = 30;
    timeout = 15;
    binary_sensor = map (l: {
      name = l.name;
      unique_id = "seen_light_${l.key}";
      device_class = l.class or "light";
      value_template = "{{ value_json.${l.key} }}";
      availability = "{{ value_json is defined and value_json.${l.key} is not none }}";
    }) [
      { key = "sink"; name = "Kitchen sink light"; }
      { key = "kitchen"; name = "Kitchen ceiling light"; }
      { key = "bedroom"; name = "Master bedroom light"; }
      { key = "bathroom"; name = "Bathroom lights"; }
      { key = "fan"; name = "Bathroom fan"; class = "running"; }
      { key = "laundry"; name = "Laundry room lights"; }
      { key = "dining"; name = "Dining room lights"; }
      { key = "mudroom"; name = "Mudroom lights"; }
      { key = "hood"; name = "Vent hood light"; }
      { key = "sconces"; name = "Master sconces"; }
      { key = "tree"; name = "Christmas tree"; }          # unavailable out of season
    ];
  }];

  services.nginx.virtualHosts.${host} = import ../../lib/proxy-vhost.nix { inherit port; };
}
