# Early flood outlook for the Kentucky River at Lockport, days 1 to 7.
#
# NWS river forecasts here normally count only the next 48 hours of rain. This
# adds the day 3 to 7 rain forecast from four weather models. In five of six
# past floods it pointed to 36 ft or more 2.5 to 4 days before NWS did. It
# missed April 2015, and it can be 10 ft off, so it only ever PUSHES. The phone
# call stays with RiverFloodGo in ../riverwatch.nix.
#
# Dry run:  systemctl cat flood-outlook   (then run its ExecStart with --dry-run)
{ config, lib, pkgs, ... }:

let
  dashboard = "https://grafana.rosemaryacres.com/d/riverwatch";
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
      DASHBOARD_URL = dashboard;
      METRICS_FILE = "${metricsDir}/flood_outlook.prom";
    };
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${outlook}/bin/flood-outlook";
      # A failed feed usually comes back within the hour.
      Restart = "on-failure";
      RestartSec = "30min";
      StateDirectory = "flood-outlook";
      ReadWritePaths = [ metricsDir ];
      ProtectSystem = "strict";
      ProtectHome = true;
      NoNewPrivileges = true;
      PrivateTmp = true;
    };
    startLimitIntervalSec = 6 * 3600;
    startLimitBurst = 6;
  };

  # After quiet hours end at 07:00, and after the overnight weather model runs.
  systemd.timers.flood-outlook = {
    description = "Run the early flood outlook every morning";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 07:05:00";
      Persistent = true;
    };
  };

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
            url = dashboard;
          };
        }];
      }];
    }))
  ];
}
