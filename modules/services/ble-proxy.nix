# A Bluetooth LE proxy for Home Assistant on a Linux PC (pkgs/ble-proxy).
#
# HA adopts it through the ESPHome integration as if it were an ESP32 running
# `bluetooth_proxy`, so every BLE integration (govee_ble, ...) gets this PC as
# one more receiver and HA uses whichever one hears each device best.
#
# Scanning goes through bluetoothd over D-Bus, so the desktop's Bluetooth keeps
# working. The API is plaintext (no ESPHome encryption), so two fences: the
# program drops any client not in `allowFrom`, and the port is opened only on
# `firewallInterfaces`.
{ config, lib, pkgs, ... }:

let
  cfg = config.services.ble-proxy;
  ble-proxy = pkgs.callPackage ../../pkgs/ble-proxy { };
in
{
  options.services.ble-proxy = {
    enable = lib.mkEnableOption "a Home Assistant Bluetooth proxy (ESPHome API) on this host";
    name = lib.mkOption {
      type = lib.types.str;
      default = config.networking.hostName;
      description = "device name shown in Home Assistant";
    };
    adapter = lib.mkOption { type = lib.types.str; default = "hci0"; };
    mac = lib.mkOption {
      type = lib.types.str;
      description = "the adapter's MAC (`bluetoothctl show`); HA uses it as the proxy's unique ID";
    };
    port = lib.mkOption { type = lib.types.port; default = 6053; };
    allowFrom = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      description = "IP addresses allowed to connect (the Home Assistant host)";
    };
    firewallInterfaces = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "tailscale0" ];
      description = "interfaces the port is opened on";
    };
  };

  config = lib.mkIf cfg.enable {
    hardware.bluetooth.enable = true;

    networking.firewall.interfaces = lib.genAttrs cfg.firewallInterfaces
      (_: { allowedTCPPorts = [ cfg.port ]; });

    systemd.services.ble-proxy = {
      description = "Home Assistant Bluetooth proxy (ESPHome API) on ${cfg.adapter}";
      after = [ "bluetooth.service" "network-online.target" ];
      wants = [ "network-online.target" ];
      requires = [ "bluetooth.service" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        ExecStart = lib.escapeShellArgs ([
          "${ble-proxy}/bin/ble-proxy"
          "--name" cfg.name
          "--adapter" cfg.adapter
          "--mac" cfg.mac
          "--port" (toString cfg.port)
        ] ++ lib.concatMap (ip: [ "--allow" ip ]) cfg.allowFrom);
        # BlueZ's D-Bus policy lets any user talk to org.bluez, so no root.
        DynamicUser = true;
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
        Restart = "always";
        RestartSec = 10;
      };
    };
  };
}
