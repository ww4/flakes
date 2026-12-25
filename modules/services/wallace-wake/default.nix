# Wake wallace when something here needs it.
#
# wallace suspends 30 minutes after a person, 3 after a job (hosts/wallace/power). Its callers on
# gromit keep working because each one now goes through something that sends the
# magic packet and waits, about 13 s (measured 2026-12-25):
#
#   Nix builds     an ssh ProxyCommand for the builder login (below)
#   Immich ML      a loopback gate; homelab-values.nix points mlUrl at it
#   Open WebUI     opening the page or asking a question goes through a gate;
#                  everything else goes direct, see open-webui-proxy.nix
#   Steam          two Home Assistant buttons (below)
#
# NOT woken, on purpose: the switchboard's and the radio DJ's voices, and the
# library profiler. They already fall back to gromit's own copies, and a DJ
# break every few songs would keep wallace up all day.
{ config, lib, pkgs, ... }:

let
  wallace = "100.66.171.120";
  gates = { immich = 3013; chat = 3014; };
  controlPort = 3015;
  control = "http://127.0.0.1:${toString controlPort}";

  python = "${pkgs.python3}/bin/python3";

  # The tests run in the build, so a broken gate cannot deploy.
  daemon = pkgs.runCommand "wallace-wake" { } ''
    cp ${./wallace_wake.py} wallace_wake.py
    cp ${./test_wallace_wake.py} test_wallace_wake.py
    ${python} -m unittest -v test_wallace_wake
    install -Dm444 wallace_wake.py $out/wallace_wake.py
  '';

  # A failed wake exits, so Nix builds locally instead of waiting out a dead
  # connection. No answer from the daemon at all (curl 7) is not wallace's
  # fault: connect anyway.
  sshProxy = pkgs.writeShellScript "wallace-ssh-proxy" ''
    ${pkgs.curl}/bin/curl -sf -o /dev/null -m 90 -X POST ${control}/wake
    rc=$?
    [ "$rc" -eq 0 ] || [ "$rc" -eq 7 ] || { echo "wallace did not wake" >&2; exit 1; }
    exec ${pkgs.netcat}/bin/nc "$1" "$2"
  '';

  steam = path: {
    url = "${control}/steam/${path}";
    method = "post";
    timeout = 180;   # a wake, then Steam starting
  };
  # Not a press restored when HA starts (from_state is None then).
  realPress = {
    condition = "template";
    value_template = "{{ trigger.from_state is not none and trigger.from_state.state != 'unavailable' }}";
  };
  button = way: alias: {
    id = "wallace_steam_${way}";
    inherit alias;
    mode = "single";
    triggers = [ { trigger = "state"; entity_id = "input_button.wallace_steam_${way}"; } ];
    conditions = [ realPress ];
    actions = [ { action = "rest_command.wallace_steam_${way}"; } ];
  };
in
{
  systemd.services.wallace-wake = {
    description = "Wake wallace for its callers on this box";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" ];
    environment = {
      WAKE_HOST = wallace;
      WAKE_MAC = "d8:bb:c1:0d:19:c7";      # enp42s0; hosts/wallace/wake-on-lan.nix
      WAKE_BROADCAST = "192.168.1.255";
      WAKE_POWER_PORT = "8791";            # hosts/wallace/power
      WAKE_CONTROL_PORT = toString controlPort;
      WAKE_GATES = "${toString gates.immich}:3003:ping,${toString gates.chat}:3000:person";
    };
    serviceConfig = {
      ExecStart = "${python} -u ${daemon}/wallace_wake.py";
      Restart = "always";
      RestartSec = 5;
      DynamicUser = true;
      CapabilityBoundingSet = [ "" ];
      NoNewPrivileges = true;
      PrivateDevices = true;
      ProtectHome = true;
      ProtectSystem = "strict";
      RestrictAddressFamilies = [ "AF_INET" ];
    };
  };

  # Only Nix's builder login. An admin's own `ssh wallace` is left alone.
  programs.ssh.extraConfig = ''
    Match originalhost ${wallace} user nixremote
      ProxyCommand ${sshProxy} %h %p
  '';

  services.home-assistant.config = lib.mkIf config.services.home-assistant.enable {
    rest_command = {
      wallace_steam_on = steam "on";
      wallace_steam_off = steam "off";
    };
    input_button = {
      wallace_steam_on = { name = "Play Steam on Wallace"; icon = "mdi:steam"; };
      wallace_steam_off = { name = "Close Steam on Wallace"; icon = "mdi:power"; };
    };
    "automation wallace" = [
      (button "on" "Wallace: play Steam")
      (button "off" "Wallace: close Steam")
    ];
  };
}
