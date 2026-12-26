# Sleep when nobody needs this box, and run Steam only when called for.
#
# WHY. Measured at the closet circuit on 2026-12-13: wallace idling with Steam
# open drew ~153 W more than wallace asleep, about $14 a month for nothing.
# Chris, 2026-12-25: "we need to set steam to not activate unless called for.
# Just a waste of power most of the time."
#
# HOW IT IS CALLED
#   Steam      Super+G on wallace's keyboard, `wallace-power steam on`, or the
#              "Play on Wallace" switch in Home Assistant
#   the box    any key on its keyboard, or gromit: a Nix build, a photo to
#              analyse, a chat (modules/services/wallace-wake.nix over there)
#
# HOW IT STOPS. The same key or switch again closes Steam and puts the box to
# sleep, unless a game is running (quit it first) or a job still needs the box.
# `wallace-power done` does the same. Otherwise: woken by gromit for a job, it suspends 3 minutes after the job
# ends (Chris, 2026-12-25: "if we woke it up to do a particular job we should
# just put it back to sleep afterwards"). After a person (keyboard, Steam, chat,
# terminal, house radio) it waits 30 minutes, and Steam closes. A RUNNING GAME
# keeps it awake however long it sits, so a paused game is never lost.
# wallace_power.py holds the rules; anything it cannot read counts as "in use".
#
# Suspend (S3), not power-off: waking from S3 by magic packet was tested on
# 2026-12-25 (~2 s to wake, 13 s to answer on the network). Waking from a full
# power-off is untested, and a cold start also takes minutes to load the LLM.
{ config, lib, pkgs, ... }:

let
  port = 8791;
  gromitTailnet = "100.82.117.116";

  python = "${pkgs.python3}/bin/python3";

  # The tests run in the build, so a broken rule cannot deploy.
  daemon = pkgs.runCommand "wallace-power" { } ''
    cp ${./wallace_power.py} wallace_power.py
    cp ${./test_wallace_power.py} test_wallace_power.py
    ${python} -m unittest -v test_wallace_power
    install -Dm444 wallace_power.py $out/wallace_power.py
  '';

  cli = pkgs.writeShellApplication {
    name = "wallace-power";
    runtimeInputs = [ pkgs.curl pkgs.jq ];
    text = ''
      call() { curl -sS -m 90 -H 'X-Homelab: 1' "$@"; echo; }
      url=http://127.0.0.1:${toString port}
      case "''${1:-status}" in
        status) call "$url/status" | jq . ;;
        steam)
          case "''${2:-}" in
            on|off) call -X POST "$url/steam/$2" ;;
            *) echo "usage: wallace-power steam on|off" >&2; exit 2 ;;
          esac ;;
        awake)
          case "''${2:-}" in
            ""|*[!0-9]*) echo "usage: wallace-power awake MINUTES" >&2; exit 2 ;;
          esac
          call -X POST "$url/awake/$2" ;;
        done) call -X POST "$url/done" ;;
        sleep) call -X POST "$url/sleep" ;;
        *)
          echo "usage: wallace-power [status | steam on|off | done | awake MINUTES | sleep]" >&2
          exit 2 ;;
      esac
    '';
  };
in
{
  environment.systemPackages = [ cli ];

  systemd.services.wallace-power = {
    description = "Sleep when idle; Steam on call";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" ];
    path = [ pkgs.systemd ];
    environment = {
      POWER_IDLE_MIN = "30";
      # Long enough to bridge back-to-back builds and photo uploads, and for
      # comin to see a new commit. Waking again only costs ~13 s.
      POWER_JOB_GRACE_MIN = "3";
      POWER_PORT = toString port;
      POWER_NIC = "enp42s0";
      POWER_ALLOW = gromitTailnet;
    };
    serviceConfig = {
      # Root: it reads /dev/input and starts and stops system units.
      ExecStart = "${python} -u ${daemon}/wallace_power.py";
      Restart = "always";
      RestartSec = 10;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      NoNewPrivileges = true;
    };
  };

  # Tailnet only, and the daemon itself answers nobody but gromit and localhost.
  networking.firewall.interfaces."tailscale0".allowedTCPPorts = [ port ];

  # ── Steam on call ──────────────────────────────────────────────────────────
  # gaming.nix's session is unchanged; it just no longer starts with the boot.
  systemd.services.greetd = {
    wantedBy = lib.mkForce [ ];
    # The alias has to go too. systemd's own graphical.target wants
    # `display-manager.service`, so with it Steam still started at boot and
    # again on every deploy (seen 2026-12-25 14:32).
    aliases = lib.mkForce [ ];
    # greetd runs `initial_session` (straight into Steam) only when this marker
    # is absent, and leaves it behind until reboot. Without this line, only the
    # first start after each boot would reach Steam and every later one would
    # stop at a login prompt.
    serviceConfig.ExecStartPre = "${pkgs.coreutils}/bin/rm -f /run/greetd.run";
  };

  # ── asleep is not down ─────────────────────────────────────────────────────
  # The watcher on lock3 calls wallace down after three missed heartbeats. This
  # sends a last one that says "sleeping" on the way into ANY suspend, and a
  # normal one on the way out. The timer stops first so an ordinary beat cannot
  # land after the goodbye and overwrite it.
  systemd.services.homelab-heartbeat-sleep = {
    description = "Tell the watcher this host is going to sleep";
    wantedBy = [ "sleep.target" ];
    before = [ "sleep.target" ];
    unitConfig.StopWhenUnneeded = true;
    environment = lib.filterAttrs (n: _: lib.hasPrefix "WATCH_" n) config.systemd.services.homelab-heartbeat.environment // {
      WATCH_SLEEPING = "1";
    };
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      TimeoutStartSec = 15;
      # `-`: a failed goodbye costs one false "down" notice, and must not
      # stop the box from sleeping.
      ExecStart = [
        "-${pkgs.systemd}/bin/systemctl stop homelab-heartbeat.timer homelab-heartbeat.service"
        "-${python} ${../../../modules/services/homelab-heartbeat.py}"
      ];
      ExecStop = "${pkgs.systemd}/bin/systemctl start --no-block homelab-heartbeat.timer";
    };
  };
}
