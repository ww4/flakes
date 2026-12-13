# Home Assistant: house power by circuit (Refoss EM16P) and the alerts it feeds.
#
# Hardware (installed 2026-12-12): Refoss EM16P at 192.168.1.111, 2 x 200 A
# mains clamps + 16 x 60 A circuit clamps. Not bound to any cloud account.
#
# How HA reads it: a command_line sensor (sensor.refoss_em16p) POSTs one
# request every 15 s and keeps all 18 channels as its `electricity` attribute.
# NOT the built-in `refoss` integration: its UDP discovery finds nothing on
# this firmware (3.1.11; tried 2026-12-12 with udp/9989 open), and it has no
# way to add a device by IP. The local API, found by probing (Refoss's docs
# site didn't render): POST http://<ip>/config, a Meross-style header with
# sign = md5(messageId + key + timestamp), key "" while unbound. The device
# REJECTS a reused messageId (it drops the connection) but does not check the
# timestamp, so every request needs a fresh random id: hence a script, not a
# fixed `rest` payload. Units: power mW, current mA, voltage mV.
# ⚠️ The IP is fixed below: reserve it in the router (DHCP), or this breaks
# the day the lease moves.
#
# Wiring, as installed (Chris, 2026-12-12; board "Breaker Panel - 335 Hudson
# Lane"). Legs alternate by panel ROW: odd rows (L1, L3 .. R1, R3 ..) are the
# LEFT main lug's leg, even rows the RIGHT's. Voltage lead A sits on R15 (odd
# leg); B and C on R16 (even leg). Each clamp group is measured against its own
# lead, so A ports carry odd-row circuits and B/C ports even-row ones.
#   A1 main, left lug        B1 main, right lug
#   A2 L3  master mini split  B2 R4  dryer        (240 V)
#   A3 L9  oven outlet R      B3 R6  stove        (240 V)
#   A4 L15 dining freezers    B4 R8  dishwasher
#   A5 R7  fridge + microwave B5 R10 pantry counter
#   A6 R13 kitchen corner     B6 R16 kettle       (240 V)
#   C1 L4  PC closet          C4 R18 living room mini split (240 V)
#   C2 L10 oven outlet L      C5 L6  water heater (240 V)
#   C3 L14 island             C6 SPARE clamp, moved around to find loads.
#                                Rule: even row = normal arrow, odd row =
#                                reversed (C is an even-leg port). Update
#                                `spareAt` below and add a line to its log
#                                each time it moves, so its history reads.
# Mains: the A1/B1 plugs were crossed at install and the clamps flipped to
# hide it; Chris uncrossed them and flipped them back 2026-12-12 23:43. All
# arrows now agree.
# The 240 V loads have ONE clamp on one leg, so their power is x2. Close for
# the heating elements; the dryer's motor and the stove's clock and light run
# on one leg only, so those two read slightly off.
#
# Channel numbers: 1-6 = A1-A6, 7-12 = B1-B6, 13-18 = C1-C6.
#
# What this adds, all Nix-owned:
#   sensor.<circuit>_power    W, one per circuit, x2 applied (template)
#   sensor.<circuit>_energy   kWh, running total (Riemann sum of the above)
#   sensor.house_power / _energy, sensor.unmonitored_power
#   alerts (switchboard, see home-assistant-alerts.nix):
#     dining freezers not running    warn  (no compressor run in 4 h; wake once
#                                           tuned: see coldStorage below)
#     kitchen fridge not running     warn  (same)
#     kitchen fridge door open       warn  (light on 5 min; push only)
#     power monitor offline          warn  (every power alert is blind then)
# Long history: HA's Prometheus exporter, scraped every 15 s (the Refoss poll
# rate) by home-assistant.nix.
#
# Not here yet: cost per task (Owen Electric tariff x circuit energy), a
# Grafana board, the mudroom freezer (is it on L1? the spare clamp will tell).
{ config, lib, pkgs, ... }:

let
  # Refoss port -> circuit. `mult` = 2 for the one-clamp 240 V loads.
  circuits = [
    { port = "a2"; id = "master_minisplit"; name = "Master bedroom mini split"; breaker = "L3"; }
    { port = "a3"; id = "oven_outlet_right"; name = "Oven outlet (right)"; breaker = "L9"; }
    { port = "a4"; id = "dining_freezers"; name = "Dining freezers"; breaker = "L15"; }
    { port = "a5"; id = "kitchen_fridge"; name = "Kitchen fridge and microwave"; breaker = "R7"; }
    { port = "a6"; id = "kitchen_corner_outlets"; name = "Kitchen corner outlets"; breaker = "R13"; }
    { port = "b2"; id = "dryer"; name = "Dryer"; breaker = "R3-4"; mult = 2; }
    { port = "b3"; id = "stove"; name = "Stove"; breaker = "R5-6"; mult = 2; }
    { port = "b4"; id = "dishwasher"; name = "Dishwasher"; breaker = "R8"; }
    { port = "b5"; id = "pantry_counter_outlets"; name = "Pantry counter outlets"; breaker = "R10"; }
    { port = "b6"; id = "kettle"; name = "Kettle"; breaker = "R15-16"; mult = 2; }
    { port = "c1"; id = "pc_closet"; name = "PC closet"; breaker = "L4"; }
    { port = "c2"; id = "oven_outlet_left"; name = "Oven outlet (left)"; breaker = "L10"; }
    { port = "c3"; id = "island_outlets"; name = "Island outlets"; breaker = "L14"; }
    { port = "c4"; id = "living_room_minisplit"; name = "Living room mini split"; breaker = "R17-18"; mult = 2; }
    { port = "c5"; id = "water_heater"; name = "Water heater"; breaker = "L6-7"; mult = 2; }
    { port = "c6"; id = "spare_clamp"; name = "Spare clamp"; breaker = spareAt.breaker; what = spareAt.what; }
  ];
  mains = [ "a1" "b1" ];

  # Where the spare clamp (C6) is now. Log, newest last:
  #   2026-12-12 20:35-23:50  L1 master wall + bath outlets, reversed. The
  #                           mudroom freezer IS on L1 (Chris triggered it
  #                           23:37: 1.4 kW start surge, then +85 W). It has
  #                           its own Inkbird + power-fail alarm, so no clamp.
  #   2026-12-12 23:50-       R1 camper feed ("Generator / RV"), reversed
  #                           (odd row). Heated by a 12K mini split until it
  #                           is winterized.
  spareAt = { breaker = "R1"; what = "camper feed"; };

  refossIp = "192.168.1.111";
  raw = "sensor.refoss_em16p";

  # ONE owner polls the device (the plan's one-owner-per-device rule):
  # refoss-poll.service, every 15 s, writes the reply to `latest`. HA and
  # the Prometheus export both read that file. Until 2026-12-13 HA and the
  # exporter each polled on their own, collided, and a single failed poll
  # (the device's Wi-Fi had 130-150 ms pings that night; curl exit 28/22,
  # ~6 per 90 min) made EVERY power sensor unavailable for a cycle, which
  # flooded HA's logbook (Chris saw it on the fridge door sensor).
  stateDir = "/var/lib/refoss";
  latest = "${stateDir}/latest.json";
  staleAfter = 60; # s: HA calls the data unavailable only past this

  # One request, retried with a FRESH messageId each try (the device drops
  # a reused one, so curl's own --retry would just repeat the failure).
  refossPoll = pkgs.writeShellScript "refoss-poll" ''
    set -u
    for try in 1 2 3; do
      mid=$(${pkgs.coreutils}/bin/head -c 16 /dev/urandom | ${pkgs.coreutils}/bin/md5sum | ${pkgs.coreutils}/bin/cut -c1-32)
      ts=$(${pkgs.coreutils}/bin/date +%s)
      sign=$(printf '%s' "$mid$ts" | ${pkgs.coreutils}/bin/md5sum | ${pkgs.coreutils}/bin/cut -c1-32)
      if ${pkgs.curl}/bin/curl -sf -m 4 -H 'Content-Type: application/json' \
          -d '{"header":{"from":"http://${refossIp}/config","messageId":"'"$mid"'","method":"GET","namespace":"Appliance.Control.ElectricityX","payloadVersion":1,"sign":"'"$sign"'","timestamp":'"$ts"',"triggerSrc":"HA","uuid":""},"payload":{"electricity":[{"channel":65535}]}}' \
          http://${refossIp}/config; then
        exit 0
      fi
      ${pkgs.coreutils}/bin/sleep 1
    done
    exit 1
  '';

  # What HA runs: the saved reply, if it is fresh.
  refossRead = pkgs.writeShellScript "refoss-read" ''
    set -eu
    age=$(( $(${pkgs.coreutils}/bin/date +%s) - $(${pkgs.coreutils}/bin/stat -c %Y ${latest}) ))
    [ "$age" -le ${toString staleAfter} ]
    exec ${pkgs.coreutils}/bin/cat ${latest}
  '';

  channel = port:
    let
      group = { a = 0; b = 6; c = 12; }.${builtins.substring 0 1 port};
    in
    group + lib.toInt (builtins.substring 1 1 port);

  # A port's reading as a Jinja list: [ {channel, power, ...} ] or [].
  chan = port: "((state_attr('${raw}', 'electricity') or []) | selectattr('channel', 'eq', ${toString (channel port)}) | list)";
  # Watts for a port (mW -> W), and whether the port has a reading.
  watts = port: "(${chan port}[0].power / 1000)";
  hasPort = port: "(${chan port} | count > 0)";

  # default_entity_id: without it HA derives the ID from the NAME, so
  # "Kitchen fridge and microwave power" became
  # sensor.kitchen_fridge_and_microwave_power while the energy sum and the
  # alerts read sensor.kitchen_fridge_power (2026-12-12, renamed live). It
  # only applies when the entity is first created; the live IDs are in HA's
  # entity registry. The integration (energy) and statistics platforms have
  # no such option: their IDs come from their names, or from the registry.
  circuitSensor = c: {
    name = "${c.name} power";
    unique_id = "circuit_${c.id}_power";
    default_entity_id = "sensor.${c.id}_power";
    unit_of_measurement = "W";
    device_class = "power";
    state_class = "measurement";
    state = "{{ (${watts c.port} * ${toString (c.mult or 1)}) | round(1) }}";
    availability = "{{ ${hasPort c.port} }}";
    attributes = {
      breaker = c.breaker;
      refoss_port = lib.toUpper c.port;
      multiplier = toString (c.mult or 1);
    } // lib.optionalAttrs (c ? what) { clamped_on = c.what; };
  };

  # Every channel's full reading -> Prometheus (node_exporter textfile), for
  # load profiles: how often each load runs, for how long, at what watts, and
  # house peak demand (sizing the off-grid solar, Chris 2026-12-12). HA's
  # exporter already keeps each circuit's watts at 15 s; this adds what tells
  # loads APART: power factor (heater ~1.0, compressor/motor 0.7-0.85),
  # current, and voltage (sag when a big load starts). Raw per channel: the
  # x2 for one-clamp 240 V loads is a label, not applied.
  textfileDir = "/var/lib/node-exporter-textfile";
  portNames = lib.listToAttrs (
    map (c: lib.nameValuePair (toString (channel c.port)) { inherit (c) port id; mult = c.mult or 1; }) circuits
    ++ [
      (lib.nameValuePair (toString (channel "a1")) { port = "a1"; id = "main_left_lug"; mult = 1; })
      (lib.nameValuePair (toString (channel "b1")) { port = "b1"; id = "main_right_lug"; mult = 1; })
    ]
  );
  promJq = pkgs.writeText "refoss-prom.jq" ''
    def row(name; v): .payload.electricity[] as $e
      | ($names[($e.channel | tostring)]) as $n
      | select($n != null)
      | "\(name){port=\"\($n.port)\",circuit=\"\($n.id)\",mult=\"\($n.mult)\"} \($e | v)";
    "# HELP refoss_power_watts Real power per Refoss channel, one leg (x2 NOT applied; see mult).",
    "# TYPE refoss_power_watts gauge",
    row("refoss_power_watts"; .power / 1000),
    "# HELP refoss_current_amps Current per Refoss channel.",
    "# TYPE refoss_current_amps gauge",
    row("refoss_current_amps"; .current / 1000),
    "# HELP refoss_voltage_volts Voltage on the channel's reference lead.",
    "# TYPE refoss_voltage_volts gauge",
    row("refoss_voltage_volts"; .voltage / 1000),
    "# HELP refoss_power_factor Power factor per Refoss channel.",
    "# TYPE refoss_power_factor gauge",
    row("refoss_power_factor"; .factor),
    "# HELP refoss_up 1 if the last poll of the Refoss succeeded.",
    "# TYPE refoss_up gauge",
    "refoss_up 1"
  '';
  # The single poller: save the reply (atomically, for HA) and publish the
  # metrics (atomically: one malformed .prom file makes node_exporter drop
  # EVERY textfile metric; see internet-usage / qbit-seed-guard). A failed
  # poll leaves `latest` alone (HA keeps the last reading until staleAfter)
  # and publishes refoss_up 0, never stale watts that look current.
  refossCycle = pkgs.writeShellScript "refoss-cycle" ''
    set -u
    out=${textfileDir}/refoss.prom
    tmp=$(${pkgs.coreutils}/bin/mktemp "${textfileDir}/.refoss.prom.XXXXXX") || exit 0
    if json=$(${refossPoll}) \
        && printf '%s' "$json" | ${pkgs.jq}/bin/jq -e '.payload.electricity | length > 0' >/dev/null; then
      j=$(${pkgs.coreutils}/bin/mktemp "${stateDir}/.latest.XXXXXX")
      printf '%s' "$json" > "$j"
      ${pkgs.coreutils}/bin/chmod 0644 "$j"
      ${pkgs.coreutils}/bin/mv -f "$j" ${latest}
      printf '%s' "$json" | ${pkgs.jq}/bin/jq -r --argjson names '${builtins.toJSON portNames}' -f ${promJq} > "$tmp" \
        || printf '# TYPE refoss_up gauge\nrefoss_up 0\n' > "$tmp"
    else
      printf '# TYPE refoss_up gauge\nrefoss_up 0\n' > "$tmp"
    fi
    ${pkgs.coreutils}/bin/chmod 0644 "$tmp"
    ${pkgs.coreutils}/bin/mv -f "$tmp" "$out"
  '';

  sumOf = ids: lib.concatMapStringsSep " + " (id: "states('sensor.${id}_power') | float(0)") ids;

  energy = id: name: {
    platform = "integration";
    source = "sensor.${id}_power";
    name = "${name} energy";
    unique_id = "circuit_${id}_energy";
    method = "left";
    unit_prefix = "k";
    round = 3;
    # A load sitting at a steady value still accrues, not only on a change.
    max_sub_interval = { minutes = 5; };
  };

  # Cold-storage watch: "no compressor run in N hours". ONE signal covers a
  # tripped breaker, an unplugged cord and a compressor that quit, because
  # an idle fridge or freezer here draws NOTHING: they're all older
  # mechanical units, no electronics (Chris, 2026-12-12), and the Refoss
  # reads them as exactly 0 mA between compressor runs. So "dead circuit"
  # and "normal off-cycle" look the same for minutes on end; only a long
  # gap means trouble. PR 589's 30-minute
  # "circuit dead" alerts were wrong for that reason (a normal off-cycle
  # would have tripped them; the dining one could wake Chris) and were
  # switched off live, then removed here.
  #
  # Severity is WARN for now (held through quiet hours, delivered at 07:00):
  # a chest freezer holds for a day or more shut, and a false 3 AM call is
  # the bigger risk until a week of data shows the longest healthy gap.
  # Then the dining trio can go to wake (Chris: a freezer failure may wake
  # him). First-guess thresholds; tune them on that week.
  runWatts = 40; # a compressor running draws well above this
  coldStorage = [
    { id = "dining_freezers"; label = "Dining freezers"; hours = 4; severity = "warn"; }
    { id = "kitchen_fridge"; label = "Kitchen fridge"; hours = 4; severity = "warn"; }
  ];

  # Kitchen fridge door, from its incandescent light (Chris's idea,
  # 2026-12-12). Measured on R7, which also feeds the microwave:
  #   compressor alone         117-120 W   pf 0.73
  #   fridge light, comp. off   46 W       pf 1.00
  #   fridge light + compressor 162.5 W    pf 0.83   (+45 W)
  #   microwave lamp + comp.    139.5 W    pf 0.78   (+21 W: door open)
  #   microwave running        1,807 W     pf 0.90
  # So the fridge light sits in one of two bands and the microwave's lamp in
  # neither. The Refoss only refreshes every 4-8 s; the alert wants minutes.
  # Freezers have no light: a lid left open needs "compressor ran far longer
  # than usual" instead, once a week of data shows what usual is.
  fridgeLightBands = [ [ 38 58 ] [ 150 178 ] ];
  fridgeDoorMinutes = 5;

  # comin deploys restart HA and RESET `for:` timers, so each alert re-checks
  # at start and every 5 min.
  recheck = [
    { trigger = "homeassistant"; event = "start"; }
    { trigger = "time_pattern"; minutes = "/5"; }
  ];

  raise = args: { action = "rest_command.switchboard_alert_raise"; data = args; };
  clear = id: { action = "rest_command.switchboard_alert_clear"; data = { inherit id; }; };

  # The largest draw over the window: a compressor run shows as a peak well
  # above runWatts. Named "<label> peak" so its ID is sensor.<id>_peak.
  peakSensor = s: {
    platform = "statistics";
    name = "${s.label} peak";
    unique_id = "${s.id}_peak";
    entity_id = "sensor.${s.id}_power";
    state_characteristic = "value_max";
    max_age = { hours = s.hours; };
    sampling_size = 2000;
  };

  notRunning = s:
    let
      peak = "sensor.${s.id}_peak";
      alertId = "power-${lib.replaceStrings [ "_" ] [ "-" ] s.id}-not-running";
    in
    [
      {
        id = "power_${s.id}_not_running";
        alias = "Power: ${s.label} not running";
        mode = "single";
        triggers = [{ trigger = "numeric_state"; entity_id = peak; below = runWatts; }] ++ recheck;
        conditions = [{
          # A full window of samples, so a fresh restart can't trip it.
          condition = "template";
          value_template = "{{ has_value('${peak}') and states('${peak}') | float < ${toString runWatts} and (state_attr('${peak}', 'age_coverage_ratio') or 0) > 0.9 }}";
        }];
        actions = [
          (raise {
            id = alertId;
            inherit (s) severity;
            title = "${s.label}: no compressor run in ${toString s.hours} h";
            message = "The ${s.label} circuit hasn't gone above ${toString runWatts} W in ${toString s.hours} hours. Tripped breaker, unplugged, or a compressor that stopped.";
            ack_required = true;
            escalate_after_min = 30;
            repeat_every_min = 60;
            max_calls = 2;
          })
        ];
      }
      {
        id = "power_${s.id}_running_again";
        alias = "Power: ${s.label} running again";
        mode = "single";
        triggers = [{ trigger = "numeric_state"; entity_id = "sensor.${s.id}_power"; above = runWatts; for = "00:02:00"; }];
        actions = [ (clear alertId) ];
      }
    ];
in
{
  # The alerts use the switchboard rest_commands (home-assistant-alerts.nix).
  config = lib.mkIf (config.services.home-assistant.enable && config.services.switchboard.enable) {
    # command_line must be listed: this HA build ships an integration's Python
    # deps (here jsonpath-python) only for extraComponents.
    services.home-assistant.extraComponents = [ "command_line" ];

    # The single poller (see refossCycle), every 15 s. Root only because the
    # textfile directory is root's, like the other writers there. The saved
    # reply is world-readable: HA (user hass) reads it. It holds watts only.
    systemd.services.refoss-poll = {
      description = "Refoss EM16P: poll once, feed HA and Prometheus";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = refossCycle;
        User = "root";
        StateDirectory = "refoss";
        StateDirectoryMode = "0755";
        ProtectSystem = "strict";
        ReadWritePaths = [ textfileDir ];
        ProtectHome = true;
        PrivateTmp = true;
        NoNewPrivileges = true;
        RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
      };
    };
    systemd.timers.refoss-poll = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "30s";
        OnUnitActiveSec = "15s";
        AccuracySec = "1s";
      };
    };

    # The raw poll: all 18 channels in one attribute, every 15 s. Kept out
    # of the recorder (the circuit sensors below are what's worth keeping).
    # Plain `command_line`, NOT "command_line <label>": unlike template,
    # sensor and automation, this integration reads only its bare key and
    # silently ignores a labelled one (PR 590 shipped that way: no sensor).
    services.home-assistant.config.command_line = [{
      sensor = {
        name = "Refoss EM16P";
        unique_id = "refoss_em16p";
        command = "${refossRead}";
        scan_interval = 15;
        command_timeout = 5;
        value_template = "{{ value_json.payload.electricity | count }}";
        json_attributes_path = "$.payload";
        json_attributes = [ "electricity" ];
      };
    }];
    services.home-assistant.config.recorder.exclude.entities = [ raw ];

    services.home-assistant.config = {
      "template power" = [{
        sensor = map circuitSensor circuits ++ [
          {
            name = "House power";
            unique_id = "house_power";
            default_entity_id = "sensor.house_power";
            unit_of_measurement = "W";
            device_class = "power";
            state_class = "measurement";
            state = "{{ (" + lib.concatMapStringsSep " + " watts mains + ") | round(1) }}";
            availability = "{{ " + lib.concatMapStringsSep " and " hasPort mains + " }}";
          }
          {
            # Everything not on a clamp: lights, the other outlet circuits.
            # Small negatives come from the x2 estimate on 240 V loads.
            name = "Unmonitored power";
            unique_id = "unmonitored_power";
            default_entity_id = "sensor.unmonitored_power";
            unit_of_measurement = "W";
            device_class = "power";
            state_class = "measurement";
            state = "{{ (states('sensor.house_power') | float - (${sumOf (map (c: c.id) circuits)})) | round(1) }}";
            availability = "{{ has_value('sensor.house_power') }}";
          }
        ];
        binary_sensor = [{
          name = "Kitchen fridge door";
          unique_id = "kitchen_fridge_door";
          default_entity_id = "binary_sensor.kitchen_fridge_door";
          device_class = "door";
          state = "{% set w = states('sensor.kitchen_fridge_power') | float(0) %}{{ "
            + lib.concatMapStringsSep " or " (b: "(${toString (builtins.elemAt b 0)} <= w <= ${toString (builtins.elemAt b 1)})") fridgeLightBands
            + " }}";
          availability = "{{ has_value('sensor.kitchen_fridge_power') }}";
        }];
      }];

      "sensor power" =
        map (c: energy c.id c.name) circuits
        ++ [ (energy "house" "House") ]
        ++ map peakSensor coldStorage;

      "automation power" =
        lib.concatMap notRunning coldStorage
        ++ [
          {
            # A push, never a call: someone is home if the door is open.
            id = "power_kitchen_fridge_door_open";
            alias = "Power: kitchen fridge door left open";
            mode = "single";
            triggers = [{ trigger = "state"; entity_id = "binary_sensor.kitchen_fridge_door"; to = "on"; for = "00:0${toString fridgeDoorMinutes}:00"; }] ++ recheck;
            conditions = [{
              condition = "template";
              value_template = "{% set s = states.binary_sensor.kitchen_fridge_door %}{{ s is not none and s.state == 'on' and now() - s.last_changed > timedelta(minutes=${toString fridgeDoorMinutes}) }}";
            }];
            actions = [
              (raise {
                id = "kitchen-fridge-door-open";
                severity = "warn";
                title = "Kitchen fridge door open";
                message = "The kitchen fridge light has been on for ${toString fridgeDoorMinutes} minutes. Is the door shut?";
                ack_required = false;
              })
            ];
          }
          {
            id = "power_kitchen_fridge_door_closed";
            alias = "Power: kitchen fridge door closed";
            mode = "single";
            triggers = [{ trigger = "state"; entity_id = "binary_sensor.kitchen_fridge_door"; to = "off"; for = "00:00:30"; }];
            actions = [ (clear "kitchen-fridge-door-open") ];
          }
          {
            id = "power_monitor_offline";
            alias = "Power: monitor offline";
            mode = "single";
            triggers = [{ trigger = "state"; entity_id = "sensor.house_power"; to = "unavailable"; for = "00:30:00"; }] ++ recheck;
            conditions = [{
              condition = "template";
              value_template = "{% set s = states.sensor.house_power %}{{ s is not none and not has_value('sensor.house_power') and now() - s.last_changed > timedelta(minutes=30) }}";
            }];
            actions = [
              (raise {
                id = "power-monitor-offline";
                severity = "warn";
                title = "Power monitor offline";
                message = "HA has had no reading from the Refoss for 30 minutes. The freezer power alerts can't see anything until it's back.";
                ack_required = false;
              })
            ];
          }
          {
            id = "power_monitor_back";
            alias = "Power: monitor back";
            mode = "single";
            triggers = [{ trigger = "state"; entity_id = "sensor.house_power"; from = "unavailable"; }];
            conditions = [{ condition = "template"; value_template = "{{ has_value('sensor.house_power') }}"; }];
            actions = [ (clear "power-monitor-offline") ];
          }
        ];
    };
  };
}
