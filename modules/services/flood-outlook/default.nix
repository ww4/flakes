# Early flood outlook for the Kentucky River at Lockport, days 1 to 7.
#
# NWS river forecasts here normally count only the next 48 hours of rain. This
# adds the day 3 to 7 rain forecast from four weather models. In five of six
# past floods it pointed to 36 ft or more 2.5 to 4 days before NWS did. It
# missed April 2015, and it can be 10 ft off, so it only ever PUSHES. The phone
# call stays with RiverFloodGo in ../riverwatch.nix.
#
# It also feeds the flood watch page, https://flood.rosemaryacres.com, which
# shows every model next to the official forecast and recent river levels.
#
# Dry run, sends and saves nothing:  flood-outlook --dry-run
{ config, lib, pkgs, ... }:

let
  host = "flood.${config.homelab.domain}";
  page = "https://${host}";
  stateDir = "/var/lib/flood-outlook";
  metricsDir = "/var/lib/node-exporter-textfile";
  python = pkgs.python3.withPackages (ps: [ ps.httpx ps.numpy ]);

  outlook = pkgs.runCommand "flood-outlook" { nativeBuildInputs = [ python ]; } ''
    mkdir -p $out/lib $out/bin
    cp ${./flood_outlook.py} $out/lib/flood_outlook.py
    cp ${./test_flood_outlook.py} $out/lib/test_flood_outlook.py
    cp ${./model.json} $out/lib/model.json
    (cd $out/lib && PYTHONDONTWRITEBYTECODE=1 python -m unittest -v test_flood_outlook)
    cat > $out/bin/flood-outlook <<EOF
    #!${pkgs.runtimeShell}
    export FLOOD_OUTLOOK_MODEL=$out/lib/model.json
    exec ${python}/bin/python $out/lib/flood_outlook.py "\$@"
    EOF
    chmod +x $out/bin/flood-outlook
  '';

  hardening = {
    Type = "oneshot";
    StateDirectory = "flood-outlook";
    StateDirectoryMode = "0755"; # nginx reads the web folder
    ProtectSystem = "strict";
    ProtectHome = true;
    NoNewPrivileges = true;
    PrivateTmp = true;
  };
in
{
  environment.systemPackages = [ outlook ];

  systemd.services.flood-outlook = {
    description = "Early flood outlook for the Kentucky River at Lockport";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    environment = {
      THRESHOLD_FT = "36";
      MODELS_AGREE = "2";
      NTFY_SERVER = "http://127.0.0.1:8090";
      NTFY_TOPIC = "riverwatch";
      BAD_FT = "51"; # adds the "this could be bad" tag
      PAGE_URL = page;
      METRICS_FILE = "${metricsDir}/flood_outlook.prom";
    };
    serviceConfig = hardening // {
      ExecStart = "${outlook}/bin/flood-outlook outlook";
      # A failed feed usually comes back within the hour.
      Restart = "on-failure";
      RestartSec = "30min";
      ReadWritePaths = [ metricsDir ];
    };
    startLimitIntervalSec = 6 * 3600;
    startLimitBurst = 6;
  };

  # Every six hours for the page. Only the 07:05 run can push: it is after quiet
  # hours, after the overnight weather models, and the schedule that was tested.
  systemd.timers.flood-outlook = {
    description = "Run the early flood outlook every six hours";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 01,07,13,19:05:00";
      Persistent = true;
    };
  };

  systemd.services.flood-watch-refresh = {
    description = "Refresh river levels and official forecasts on the flood watch page";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = hardening // {
      ExecStart = "${outlook}/bin/flood-outlook refresh";
    };
  };

  systemd.timers.flood-watch-refresh = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "2min";
      OnUnitActiveSec = "15min";
    };
  };

  # Read-only and no login, like the other house pages: tailnet and LAN only,
  # through the global nginx source gate. no-cache matters, because files from
  # the Nix store carry a 1970 date and browsers would keep them for years.
  services.nginx.virtualHosts.${host} = {
    forceSSL = true;
    enableACME = true;
    acmeRoot = null;
    root = ./web;
    locations."/".extraConfig = ''
      add_header Cache-Control "no-cache";
    '';
    locations."~ ^/(data|summary)\\.json$" = {
      root = "${stateDir}/web";
      extraConfig = ''
        add_header Cache-Control "no-store";
      '';
    };
  };

  # Written every six hours, not every few minutes: one missed run plus slack.
  homelab.monitoring.textfileMaxAgeMinutes."flood_outlook.prom" = 13 * 60;

  # Silence must not look like "no flood coming".
  services.prometheus.ruleFiles = [
    (pkgs.writeText "flood-outlook-rules.json" (builtins.toJSON {
      groups = [{
        name = "flood-outlook";
        rules = [{
          alert = "FloodOutlookNotRunning";
          expr = "(time() - flood_outlook_last_success_seconds > 180000) or absent(flood_outlook_last_success_seconds)";
          for = "26h";
          labels.severity = "warning";
          annotations = {
            summary = "Early flood outlook has stopped working";
            description = "No successful run in over two days, so there is no early flood warning. The phone call from the official forecast still works. Check: journalctl -u flood-outlook";
            url = page;
          };
        }];
      }];
    }))
  ];
}
