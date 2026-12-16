# Defrost cycles of both mini splits, logged for an end-of-season evaluation
# (Chris, 2026-12-15: "I want to know when the defrost cycles and how many
# ... not necessarily on a dashboard"), plus a live "defrosting" light for
# the power dashboard. Neither unit reports defrost over the network, so
# both read the unit's circuit power.
#
# Signatures (12-15, ~32-36 F outside):
#   living room, Turbro LL12k23 (C4, 240 V): heating >500 W -> a dip to
#     ~130-170 W (the valve reversing) -> a ramp to ~1 kW within 3 min
#     (running in reverse, melting the coil) -> another ~130 W dip, all
#     within 10 min -> heating resumes. Chris heard the 20:20-20:27 one.
#     A full shutoff drops to ~16 W, so a dip below 50 W is NOT a defrost.
#   master, Costway FP10302US-22WH (A2, 120 V): heating ~750-860 W -> a
#     dip to ~3-60 W -> a ramp to ~800 W within ~5 min -> another dip to
#     ~3-30 W within 12 min -> a ~1.1-1.25 kW recovery for a few minutes.
#     Found by shape on 12-15: 10:01, 19:34, 21:06, 22:19 (6-10 min each,
#     ~every 90 min that evening). A normal stop drops to 0 and stays off
#     for ~10+ min, and its restart doesn't dip again, so it doesn't match.
# Over 12-13..12-15 the rules found Turbro 10:37, 18:36, 20:20 and the four
# Costway cycles above.
#
# Hourly, per unit: read the circuit's 15 s power from Prometheus (kept
# without a time limit), find new cycles, append start,minutes,outdoor_c to
# /var/lib/minisplit-defrost/events-<unit>.csv, and export
# minisplit_defrost_events_total{unit} to node_exporter. (The first version
# wrote living-room-only events.csv; that file is no longer updated, and
# events-living_room.csv backfills the same cycles from 12-13.)
{ lib, pkgs, ... }:

let
  prom = "http://127.0.0.1:9090/api/v1";
  outdoor = ''max({__name__=~"homeassistant_sensor_temperature.*",entity="sensor.outdoors_thermometer_temperature"})'';
  # The first full day with both clamps where they are now.
  since = "1797267600"; # 2026-12-13 13:00 EST
  textfile = "/var/lib/node-exporter-textfile/minisplit_defrost.prom";

  # dipLo/dipHi: the valve-reversal dip; abortBelow: lower means a shutoff
  # (-1 = never); ramp: s from dip to >600 W; window: s from dip to the
  # second dip.
  # peak: the log also needs a recovery above this many W within 300 s of
  # the second dip (0 = no check). dipMax: the live light needs the circuit
  # to climb out of the dip within this many s (9999 = no check).
  # The CAMPER split (Chris, 2026-12-15; on B5 with ~26 W of camper
  # electronics) short-cycles every ~25 min: heating -> 26 W idle for ~4 min
  # -> restart, which the Costway-style rule alone matched 41 times in a
  # day. Its defrost dips to ~30-45 W for only ~1 min and ends in a
  # 1.18-1.26 kW recovery, so the peak and dipMax checks separate them:
  # 12-15 18:40, 20:28, 21:46, 23:05. The peak check also passes all four
  # Costway cycles (recoveries 1.19-1.27 kW).
  units = [
    { id = "living_room"; name = "Living room"; power = "sensor.living_room_minisplit_power";
      dipLo = 60; dipHi = 250; abortBelow = 50; ramp = 180; window = 600; peak = 0; dipMax = 9999; }
    { id = "master"; name = "Master"; power = "sensor.master_minisplit_power";
      dipLo = 0; dipHi = 150; abortBelow = -1; ramp = 300; window = 720; peak = 1000; dipMax = 9999; }
    { id = "camper"; name = "Camper"; power = "sensor.camper_power";
      dipLo = 0; dipHi = 150; abortBelow = -1; ramp = 300; window = 900; peak = 1000; dipMax = 90; }
  ];

  detect = pkgs.writeText "defrost.awk" ''
    { t = $1; v = $2 }
    st == 4 { if (v > pk) pk = v; if (t - d2 >= 300) { if (pk >= peak) print d1, d2 - d1; st = 0; hs = 0 }; next }
    st == 0 { if (v > 500) { if (!hs) hs = t } else hs = 0; if (hs && t - hs >= 60) st = 1; next }
    st == 1 { if (v < dhi && v >= dlo) { st = 2; d1 = t } else if (v < dlo) { st = 0; hs = 0 }; next }
    st == 2 { if (v < abort) { st = 0; hs = 0 } else if (v > 600 && t - d1 <= ramp) st = 3; else if (t - d1 > ramp) { st = 0; hs = 0 }; next }
    st == 3 { if (v < dhi) { if (t - d1 <= win) { if (peak > 0) { st = 4; d2 = t; pk = 0 } else { print d1, t - d1; st = 0; hs = 0 } } else { st = 0; hs = 0 } } else if (t - d1 > win) { st = 0; hs = 0 }; next }
  '';

  scanUnit = u: ''
    csv=$dir/events-${u.id}.csv
    [ -f "$csv" ] || echo "start,minutes,outdoor_c" > "$csv"
    last=$(cat "$dir/last_end-${u.id}" 2>/dev/null || echo ${since})
    from=$(( last - 900 ))   # overlap, so a cycle on the edge isn't cut
    newest=$(tail -n +2 "$csv" | cut -d, -f1 | while read -r s; do date -d "$s" +%s; done | sort -n | tail -1)
    newest=''${newest:-0}
    tmp=$(mktemp)
    t=$from
    while [ "$t" -lt "$now" ]; do
      e=$(( t + 86400 < now ? t + 86400 : now ))
      curl -sf --max-time 30 "${prom}/query_range" \
        --data-urlencode 'query=max(homeassistant_sensor_power_w{entity="${u.power}"})' \
        --data-urlencode "start=$t" --data-urlencode "end=$e" --data-urlencode step=15 \
        | jq -r '.data.result[0].values[]? | "\(.[0]) \(.[1])"' >> "$tmp"
      t=$e
    done
    sort -n -u "$tmp" \
      | awk -v dlo=${toString u.dipLo} -v dhi=${toString u.dipHi} -v abort=${toString u.abortBelow} \
            -v ramp=${toString u.ramp} -v win=${toString u.window} -v peak=${toString u.peak} -f ${detect} \
      | while read -r start dur; do
          [ "$start" -gt "$newest" ] || continue
          out=$(curl -sf --max-time 10 "${prom}/query" --data-urlencode 'query=${outdoor}' --data-urlencode "time=$start" \
            | jq -r '.data.result[0].value[1] // ""')
          printf '%s,%s,%s\n' "$(date -d "@$start" --iso-8601=seconds)" "$(( (dur + 30) / 60 ))" "''${out:+$(printf '%.1f' "$out")}" >> "$csv"
        done
    rm -f "$tmp"
    echo "$now" > "$dir/last_end-${u.id}"
    n=$(( $(wc -l < "$csv") - 1 ))
    lastev=$(tail -n +2 "$csv" | tail -1 | cut -d, -f1)
    echo "minisplit_defrost_events_total{unit=\"${u.id}\"} $n" >> "$prom_tmp"
    echo "minisplit_defrost_last_event_seconds{unit=\"${u.id}\"} $( [ -n "$lastev" ] && date -d "$lastev" +%s || echo 0 )" >> "$prom_tmp"
  '';

  run = pkgs.writeShellApplication {
    name = "minisplit-defrost";
    runtimeInputs = [ pkgs.coreutils pkgs.curl pkgs.jq pkgs.gawk ];
    text = ''
      dir=/var/lib/minisplit-defrost
      now=$(( $(date +%s) - 900 ))   # leave the last 15 min for next time
      prom_tmp=$(mktemp)
      {
        echo '# HELP minisplit_defrost_events_total Mini split defrost cycles seen since 2026-12-13.'
        echo '# TYPE minisplit_defrost_events_total counter'
        echo '# HELP minisplit_defrost_last_event_seconds Start of the most recent defrost cycle.'
        echo '# TYPE minisplit_defrost_last_event_seconds gauge'
      } > "$prom_tmp"
      ${lib.concatMapStrings scanUnit units}
      cp "$prom_tmp" ${textfile}.tmp
      rm -f "$prom_tmp"
      mv -f ${textfile}.tmp ${textfile}
    '';
  };

  # The live light. Trigger-based template: `this` is the PREVIOUS state, so
  # each template applies the same rules to the same inputs.
  #   last_high  last time the circuit drew >500 W (heating)
  #   dip_at     a dip into the unit's band within 60 s of heating; cleared
  #              while defrosting
  #   held       the circuit was still in the dip band >=15 s after dip_at
  #              (a real valve reversal, not a passing sample)
  #   rose_at    first time it climbed back out of the band
  #   on         >600 W within `ramp` s of a held dip, out of the dip within
  #              dipMax s, and >10 min since the last light went off (the
  #              Costway and camper recover from their second dip with a
  #              ramp that would otherwise re-light it); off at the next dip
  #              below dipHi (defrost over) or after 15 min as a safety net.
  # Simulated on 12-14..12-15 15 s data: it lights for every logged cycle
  # (living room 3, master 4, camper 4) plus about one stray a day per unit
  # (a pause in a normal run). The log is the record, not this.
  liveVars = u: "{% set w = states('${u.power}') | float(0) %}{% set t = now().timestamp() %}"
    + "{% set on = this.state == 'on' %}"
    + "{% set high = this.attributes.last_high | default(0) | float(0) %}"
    + "{% set dip = this.attributes.dip_at | default(0) | float(0) %}"
    + "{% set started = this.attributes.started | default(0) | float(0) %}"
    + "{% set rose = this.attributes.rose_at | default(0) | float(0) %}"
    + "{% set held = this.attributes.held | default(false) %}"
    + "{% set ended = this.attributes.ended_at | default(0) | float(0) %}"
    + "{% set inband = ${toString u.dipLo} <= w < ${toString u.dipHi} %}";
  liveSensor = u: {
    triggers = [
      { trigger = "state"; entity_id = u.power; }
      { trigger = "time_pattern"; minutes = "/1"; }
    ];
    binary_sensor = [{
      name = "${u.name} mini split defrosting";
      unique_id = "${u.id}_mini_split_defrosting";
      default_entity_id = "binary_sensor.${u.id}_mini_split_defrosting";
      icon = "mdi:snowflake-melt";
      state = liveVars u + ''
        {{ (not on and w > 600 and dip > 0 and t - dip <= ${toString u.ramp} and held
            and ((rose if rose > 0 else t) - dip) <= ${toString u.dipMax} and t - ended > 600)
           or (on and w >= ${toString u.dipHi} and t - started < 900) }}'';
      attributes = {
        last_high = liveVars u + "{{ t if w > 500 else high }}";
        dip_at = liveVars u + "{{ 0 if on else (t if (dip == 0 and inband and t - high <= 60) else (dip if (dip > 0 and t - dip <= ${toString u.ramp}) else 0)) }}";
        held = liveVars u + "{{ false if on else (true if (dip > 0 and inband and t - dip >= 15) else (held if (dip > 0 and t - dip <= ${toString u.ramp}) else false)) }}";
        rose_at = liveVars u + "{{ 0 if (on or dip == 0) else (rose if rose > 0 else (t if w >= ${toString u.dipHi} else 0)) }}";
        started = liveVars u + "{{ started if on else t }}";
        ended_at = liveVars u + "{{ t if (on and not (w >= ${toString u.dipHi} and t - started < 900)) else ended }}";
      };
    }];
  };
in
{
  environment.systemPackages = [ run ];

  systemd.services.minisplit-defrost = {
    description = "Log the mini splits' defrost cycles (from Prometheus)";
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

  # The hourly log stays the record; these only drive the dashboard light.
  services.home-assistant.config."template defrost" = map liveSensor units;
}
