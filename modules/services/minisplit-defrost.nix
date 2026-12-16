# Defrost cycles of the living-room mini split (Turbro LL12k23, clamp C4),
# logged for an end-of-season evaluation (Chris, 2026-12-15: "I want to know
# when the defrost cycles and how many ... not necessarily on a dashboard").
#
# The signature, from one Chris heard at 20:20-20:27 that night (31.6 F out):
#   heating >500 W -> a short dip to ~130-170 W (the valve reversing)
#   -> a ramp to ~1 kW within 3 min (running in reverse, melting the coil)
#   -> another ~130 W dip, all within 10 min -> heating resumes.
# A normal stop (setpoint reached) drops to ~16-100 W and stays there, and
# a restart keeps running instead of dipping again, so neither matches.
# Over 12-13..12-15 the rule found 3: 12-15 10:37 (8 min, 36 F), 18:36
# (3 min, 34 F) and 20:20 (6 min, the one Chris heard); a full shutoff at
# 12-14 12:15 (dip to 16 W) is correctly NOT counted.
#
# Hourly, it reads the circuit's 15 s power from Prometheus (kept without
# a time limit), finds new cycles, and appends them to
# /var/lib/minisplit-defrost/events.csv (start, minutes, outdoor C). It
# also exports minisplit_defrost_events_total and the last event's time to
# node_exporter. Prometheus keeps the raw power too, so the count can always
# be re-derived from it.
{ pkgs, ... }:

let
  prom = "http://127.0.0.1:9090/api/v1";
  power = ''max(homeassistant_sensor_power_w{entity="sensor.living_room_minisplit_power"})'';
  outdoor = ''max({__name__=~"homeassistant_sensor_temperature.*",entity="sensor.outdoors_thermometer_temperature"})'';
  # The first full day with the Turbro on C4 (moved there 12-13 12:27).
  since = "1797267600"; # 2026-12-13 13:00 EST
  textfile = "/var/lib/node-exporter-textfile/minisplit_defrost.prom";

  livePower = "sensor.living_room_minisplit_power";
  liveVars = "{% set w = states('${livePower}') | float(0) %}{% set t = now().timestamp() %}"
    + "{% set on = this.state == 'on' %}"
    + "{% set high = this.attributes.last_high | default(0) | float(0) %}"
    + "{% set dip = this.attributes.dip_at | default(0) | float(0) %}"
    + "{% set started = this.attributes.started | default(0) | float(0) %}";

  detect = pkgs.writeText "defrost.awk" ''
    { t = $1; v = $2 }
    st == 0 { if (v > 500) { if (!hs) hs = t } else hs = 0; if (hs && t - hs >= 60) st = 1; next }
    st == 1 { if (v < 250 && v >= 60) { st = 2; d1 = t } else if (v < 60) { st = 0; hs = 0 }; next }
    st == 2 { if (v < 50) { st = 0; hs = 0 } else if (v > 600 && t - d1 <= 180) st = 3; else if (t - d1 > 180) { st = 0; hs = 0 }; next }
    st == 3 { if (v < 250) { if (t - d1 <= 600) print d1, t - d1; st = 0; hs = 0 } else if (t - d1 > 600) { st = 0; hs = 0 }; next }
  '';

  run = pkgs.writeShellApplication {
    name = "minisplit-defrost";
    runtimeInputs = [ pkgs.coreutils pkgs.curl pkgs.jq pkgs.gawk ];
    text = ''
      dir=/var/lib/minisplit-defrost
      csv=$dir/events.csv
      [ -f "$csv" ] || echo "start,minutes,outdoor_c" > "$csv"
      last=$(cat "$dir/last_end" 2>/dev/null || echo ${since})
      now=$(( $(date +%s) - 900 ))   # leave the last 15 min for next time
      from=$(( last - 900 ))         # overlap, so a cycle on the edge isn't cut
      newest=$(tail -n +2 "$csv" | cut -d, -f1 | while read -r s; do date -d "$s" +%s; done | sort -n | tail -1)
      newest=''${newest:-0}
      tmp=$(mktemp)
      t=$from
      while [ "$t" -lt "$now" ]; do
        e=$(( t + 86400 < now ? t + 86400 : now ))
        curl -sf --max-time 30 "${prom}/query_range" \
          --data-urlencode 'query=${power}' \
          --data-urlencode "start=$t" --data-urlencode "end=$e" --data-urlencode step=15 \
          | jq -r '.data.result[0].values[]? | "\(.[0]) \(.[1])"' >> "$tmp"
        t=$e
      done
      sort -n -u "$tmp" | awk -f ${detect} | while read -r start dur; do
        [ "$start" -gt "$newest" ] || continue
        out=$(curl -sf --max-time 10 "${prom}/query" --data-urlencode 'query=${outdoor}' --data-urlencode "time=$start" \
          | jq -r '.data.result[0].value[1] // ""')
        printf '%s,%s,%s\n' "$(date -d "@$start" --iso-8601=seconds)" "$(( (dur + 30) / 60 ))" "''${out:+$(printf '%.1f' "$out")}" >> "$csv"
      done
      rm -f "$tmp"
      echo "$now" > "$dir/last_end"
      n=$(( $(wc -l < "$csv") - 1 ))
      lastev=$(tail -n +2 "$csv" | tail -1 | cut -d, -f1)
      {
        echo '# HELP minisplit_defrost_events_total Living-room mini split defrost cycles seen since 2026-12-13.'
        echo '# TYPE minisplit_defrost_events_total counter'
        echo "minisplit_defrost_events_total{unit=\"living_room\"} $n"
        echo '# HELP minisplit_defrost_last_event_seconds Start of the most recent defrost cycle.'
        echo '# TYPE minisplit_defrost_last_event_seconds gauge'
        echo "minisplit_defrost_last_event_seconds{unit=\"living_room\"} $( [ -n "$lastev" ] && date -d "$lastev" +%s || echo 0 )"
      } > ${textfile}.tmp
      mv -f ${textfile}.tmp ${textfile}
    '';
  };
in
{
  environment.systemPackages = [ run ];

  systemd.services.minisplit-defrost = {
    description = "Log the living-room mini split's defrost cycles (from Prometheus)";
    after = [ "prometheus.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${run}/bin/minisplit-defrost";
      User = "root"; # writes the node_exporter textfile dir, like refoss-poll
      StateDirectory = "minisplit-defrost";
      ProtectSystem = "strict";
      ReadWritePaths = [ "/var/lib/node-exporter-textfile" ];
      ProtectHome = true;
      PrivateTmp = true;
      NoNewPrivileges = true;
      RestrictAddressFamilies = [ "AF_INET" "AF_INET6" ];
    };
  };
  systemd.timers.minisplit-defrost = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "hourly";
      RandomizedDelaySec = "2m";
      Persistent = true;
    };
  };

  # The same signature, live, for a status mark on the power dashboard
  # (Chris: "a little color ... whenever it's defrosting"). The Turbro has
  # no defrost DP over Tuya Local, so this reads its circuit power.
  # Trigger-based template: `this` is the PREVIOUS state, so each template
  # applies the same rules to the same inputs.
  #   last_high  last time the circuit drew >500 W (heating)
  #   dip_at     a drop to 60-250 W within 60 s of heating (valve reversal)
  #   on         >600 W within 180 s of that dip; off at the next <250 W
  #              dip (defrost over) or after 15 min as a safety net.
  # A normal stop also drops to ~100-135 W, but the compressor's anti-short-
  # cycle delay keeps it from ramping back within 3 min, so it doesn't
  # match. The hourly log above stays the record; this is only the light.
  services.home-assistant.config."template defrost" = [{
    triggers = [
      { trigger = "state"; entity_id = livePower; }
      { trigger = "time_pattern"; minutes = "/1"; }
    ];
    binary_sensor = [{
      name = "Living room mini split defrosting";
      unique_id = "living_room_mini_split_defrosting";
      default_entity_id = "binary_sensor.living_room_mini_split_defrosting";
      icon = "mdi:snowflake-melt";
      state = liveVars + ''
        {{ (not on and w > 600 and dip > 0 and t - dip <= 180)
           or (on and w >= 250 and t - started < 900) }}'';
      attributes = {
        last_high = liveVars + "{{ t if w > 500 else high }}";
        dip_at = liveVars + "{{ 0 if on else (t if (60 <= w < 250 and t - high <= 60) else (dip if t - dip <= 180 else 0)) }}";
        started = liveVars + "{{ started if on else t }}";
      };
    }];
  }];
}
