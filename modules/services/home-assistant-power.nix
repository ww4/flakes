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
#   A4 L15 dining fridge +    B4 R8  dishwasher
#          laundry freezer
#   A5 R7  fridge + microwave B5 L5 LIGHTS: laundry, dining, mudroom,
#                             REVERSED arrow (odd row on a B port). Moved
#                             here 2026-12-24 18:58. Before: R11 garage
#                             heat tape 12-20..12-24, R1 camper feed
#                             12-14..12-20 (as sensor.camper_*, which also
#                             holds the heat tape 12-20..12-24), R10 pantry
#                             counter until 12-14.
#   A6 R13 kitchen corner +   B6 R12 overhead lights: kitchen,
#          R11 GARAGE         master, bathroom. Moved here 2026-12-24
#          HEAT TAPE, both    14:27, normal arrow (even row). Was R16,
#          wires in one clamp the kettle (240 V), which is now spotted
#          since 12-24 18:50  on the mains instead (see kettleSignature).
#   C1 L4  PC closet          C4 R18 living room mini split (240 V)
#   C2 L1  master + bath      C5 L6  water heater (240 V)
#          outlets, mudroom freezer. Moved from L10 (behind-oven left,
#          read 0 W for its whole first day) 2026-12-14 18:08; L1 is an
#          odd row on a C port, so its arrow is REVERSED.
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
#     dining fridge circuit dead     warn  (A4: nothing ran in 4 h)
#     kitchen fridge not running     warn  (no COMPRESSOR run in 4 h)
#     dining freezer not running     warn  (C6: no run in 3 h)
#     dining fridge too warm         warn  (its thermometer above 45 F for 30 min)
#     kitchen fridge door open       warn  (light on 5 min; push only)
#     power monitor offline          warn  (every power alert is blind then)
# Long history: HA's Prometheus exporter, scraped every 15 s (the Refoss poll
# rate) by home-assistant.nix.
#
# Not here yet: cost per task (Owen Electric tariff x circuit energy), a
# Grafana board.
{ config, lib, pkgs, ... }:

let
  # Refoss port -> circuit. `mult` = 2 for the one-clamp 240 V loads.
  circuits = [
    { port = "a2"; id = "master_minisplit"; name = "Master bedroom mini split"; breaker = "L3"; }
    { port = "a3"; id = "oven_outlet_right"; name = "Oven outlet (right)"; breaker = "L9"; }
    { port = "a4"; id = "dining_freezers"; name = "Dining fridge and laundry freezer"; breaker = "L15"; }
    { port = "a5"; id = "kitchen_fridge"; name = "Kitchen fridge and microwave"; breaker = "R7"; }
    { port = "a6"; id = "garage_and_corner"; name = "Garage heat tape and toaster oven"; breaker = "R13"; what = "R11 and R13, two wires in one clamp (split below)"; }
    { port = "b2"; id = "dryer"; name = "Dryer"; breaker = "R3-4"; mult = 2; }
    { port = "b3"; id = "stove"; name = "Stove"; breaker = "R5-6"; mult = 2; }
    { port = "b4"; id = "dishwasher"; name = "Dishwasher"; breaker = "R8"; }
    { port = "b5"; id = "north_lights"; name = "Laundry, dining and mudroom lights"; breaker = "L5"; what = "seven LED cans: laundry 2, dining 3 (dimmer), mudroom 2"; }
    { port = "b6"; id = "overhead_lights"; name = "Kitchen, master and bath lights"; breaker = "R12"; what = "overhead lights and the kitchen ceiling fan"; }
    { port = "c1"; id = "pc_closet"; name = "PC closet"; breaker = "L4"; }
    { port = "c2"; id = "master_bath_outlets"; name = "Mudroom freezer and master/bath outlets"; breaker = "L1"; what = "master wall + bath outlets and the mudroom freezer"; }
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
  #   2026-12-13 18:53-       L16 mudroom / north outer wall outlets, normal
  #                           arrow (even row): the full DINING FREEZER (on an
  #                           Inkbird, 0-1 F) and the washer.
  spareAt = { breaker = "L16"; what = "dining freezer and washer"; };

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
  # abs: nothing here feeds power back, so a minus sign only means the clamp is on
  # backwards. The water heater's was from 12-24, 2-5 PM, and its 4.6 kW was then
  # counted twice in "unmonitored". refoss_power_watts keeps the sign.
  watts = port: "((${chan port}[0].power / 1000) | abs)";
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
  #
  # 2026-12-14 retune, from a day of data:
  #   A4 (dining fridge + laundry freezer): the laundry freezer runs about
  #     every 20 min, so this only catches a dead CIRCUIT. The dining fridge
  #     itself runs 1-2.5 h then rests 4-6 h; its own watch is the thermometer
  #     inside it (fridgeTemp below).
  #   R7 kitchen fridge: watched through kitchen_fridge_compressor, not the
  #     raw circuit. The fridge LIGHT alone is 46 W, above runWatts, so on the
  #     raw circuit every door opening counted as a "run" and would hide a dead
  #     compressor; the microwave (1.8 kW) did the same.
  #   C6 dining freezer: Inkbird at 0-1 F, runs 10-14 min every 30-35 min;
  #     longest healthy gap 25 min, so 3 h is wide. The washer shares the
  #     circuit (a wash looks like a run). Drop this entry if C6 moves.
  runWatts = 40; # a compressor running draws well above this
  coldStorage = [
    { id = "dining_freezers"; label = "Dining fridge circuit"; hours = 4; severity = "warn"; }
    { id = "kitchen_fridge"; label = "Kitchen fridge"; hours = 4; severity = "warn"; source = "kitchen_fridge_compressor"; }
    { id = "spare_clamp"; label = "Dining freezer"; hours = 3; severity = "warn"; }
    # The 25 cu ft chest in the unheated mudroom, with this year's beef (Chris,
    # 2026-12-19: its twin already failed under warranty, so he trusts it
    # least). Read from its split sensor (C2 minus the master/bath outlets).
    # 4 days of data: 119 runs, ~37 min apart, longest gap 46 min. If the
    # mudroom ever gets cold enough to idle it for hours, raise this.
    { id = "mudroom_freezer"; label = "Mudroom freezer"; hours = 3; severity = "warn"; }
  ];
  # The sensor a watch reads: sensor.<source>_power, default the circuit's.
  srcOf = s: "sensor.${s.source or s.id}_power";

  # Kitchen fridge compressor alone: R7 counts only inside the compressor's
  # band (117-120 W alone, ~162 W with the light, ~140 W with the microwave's
  # lamp). Light alone (46 W) and the microwave running (1.8 kW) read 0.
  compressorBand = [ 90 200 ];

  # Appliances that share a clamp, split by signature (Chris, 2026-12-14:
  # "I'd rather microwave just showed up as microwave"). One rule per shared
  # circuit: a small steady appliance, plus a big one that only ever draws far
  # above it. Below `above` W everything is the small one. Above it, the small
  # one is HELD at its last reading (template `this.state`) and the big one is
  # the rest. Approximate while both run; daily energy comes out close.
  # Thresholds from a day of 15 s readings:
  #   R7: fridge compressor 100-150 W, light +46 W, DEFROST HEATER 325-375 W
  #       (~14 min a day), microwave 1,575-1,800 W  -> above 500
  #   C6: dining freezer 100-150 W (pf ~0.95); washer agitate ~740 W, spin
  #       ~520 W -> above 300. Drop this one if the spare clamp moves.
  splits = [
    { circuit = "kitchen_fridge"; above = 500;
      small = { id = "kitchen_fridge_unit"; name = "Kitchen fridge"; };
      big = { id = "microwave"; name = "Microwave"; }; }
    { circuit = "spare_clamp"; above = 300;
      small = { id = "dining_freezer"; name = "Dining freezer"; };
      big = { id = "washer"; name = "Washer"; }; }
    # Two circuits in one clamp since 2026-12-24, to free one for the lights on
    # L5. The heat tape never passed 350 W; the toaster oven draws nothing or
    # 1,400 W and up. `uid` keeps the entities they had with their own clamps.
    { circuit = "garage_and_corner"; above = 800;
      small = { id = "garage_heat_tape"; name = "Garage heat tape"; uid = "circuit_garage_heat_tape"; };
      big = { id = "kitchen_corner_outlets"; name = "Toaster oven"; uid = "circuit_kitchen_corner_outlets"; }; }
  ];
  splitSensors = sp:
    let
      w = "states('sensor.${sp.circuit}_power') | float(0)";
      common = {
        unit_of_measurement = "W";
        device_class = "power";
        state_class = "measurement";
        availability = "{{ has_value('sensor.${sp.circuit}_power') }}";
      };
    in
    [
      (common // {
        name = "${sp.small.name} power";
        unique_id = "${sp.small.uid or "split_${sp.small.id}"}_power";
        default_entity_id = "sensor.${sp.small.id}_power";
        state = "{% set w = ${w} %}{{ ((this.state | float(0)) if w > ${toString sp.above} else w) | round(1) }}";
        attributes.split_from = "sensor.${sp.circuit}_power";
      })
      (common // {
        name = "${sp.big.name} power";
        unique_id = "${sp.big.uid or "split_${sp.big.id}"}_power";
        default_entity_id = "sensor.${sp.big.id}_power";
        state = "{% set w = ${w} %}{{ ([w - (states('sensor.${sp.small.id}_power') | float(0)), 0] | max if w > ${toString sp.above} else 0) | round(1) }}";
        attributes.split_from = "sensor.${sp.circuit}_power";
      })
    ];
  splitEnergy = a: (energy a.id a.name) // { unique_id = "${a.uid or "split_${a.id}"}_energy"; };

  # Two more shared clamps, split so each appliance gets its own tile and
  # energy (Chris, 2026-12-15). Neither fits the threshold rule above.
  #
  # A4, dining fridge + laundry freezer: both compressors draw about the same
  # watts, so they part by POWER FACTOR instead. A day of 30 s readings
  # (2026-12-14/15), clusters:
  #   60-79 W  pf 0.55-0.60  laundry freezer alone (18-20 min on/off)
  #   80-99 W  pf 0.75       dining fridge alone (pf 0.93 when it ran nonstop)
  #   150-170 W pf 0.65-0.70 both
  #   ~350 W  pf ~1.0        the fridge's defrost heater; ~420 W with the freezer
  # Below 125 W one compressor runs: pf under 0.68 says the freezer. Above,
  # both run and the freezer is booked at its typical ~70 W.
  a4pf = "((${chan "a4"}[0].factor) | float(1))";
  laundryFreezerTypical = 70;
  laundryFreezerPfMax = 0.68;
  laundryFreezerState = "{% set w = states('sensor.dining_freezers_power') | float(0) %}{% set pf = ${a4pf} %}"
    + "{{ (0 if w < 30 else (w if pf < ${toString laundryFreezerPfMax} else 0) if w < 125"
    + " else ${toString laundryFreezerTypical} if w < 250 or w > 395 else 0) | round(1) }}";

  # C2, mudroom freezer + master/bath outlets: the outlets idle at 11-15 W
  # (43 W with a light on); the freezer adds 86-100 W for 11-15 min about
  # every 45 min. The outlets' level is C2's MINIMUM over the last hour (the
  # freezer is always off for part of an hour), and the freezer is what sits
  # 50-200 W above it. Bigger than that (a hair dryer, the freezer's 1.4 kW
  # start surge) goes to the outlets and the freezer holds its last reading.
  c2BaseMinutes = 60;
  mudroomFreezerState = "{% set w = states('sensor.master_bath_outlets_power') | float(0) %}"
    + "{% set d = w - (states('sensor.master_bath_outlets_baseline') | float(w)) %}"
    + "{{ (d if 50 <= d <= 200 else (this.state | float(0)) if d > 200 else 0) | round(1) }}";

  pairSplits = [
    { circuit = "dining_freezers";
      a = { id = "laundry_freezer"; name = "Laundry freezer"; state = laundryFreezerState; };
      b = { id = "dining_fridge"; name = "Dining fridge"; }; }
    { circuit = "master_bath_outlets";
      a = { id = "mudroom_freezer"; name = "Mudroom freezer"; state = mudroomFreezerState; };
      b = { id = "master_bath_outlets_only"; name = "Master and bath outlets"; }; }
  ];
  pairSensors = sp:
    let
      common = {
        unit_of_measurement = "W";
        device_class = "power";
        state_class = "measurement";
        availability = "{{ has_value('sensor.${sp.circuit}_power') }}";
        attributes.split_from = "sensor.${sp.circuit}_power";
      };
    in
    [
      (common // {
        name = "${sp.a.name} power";
        unique_id = "split_${sp.a.id}_power";
        default_entity_id = "sensor.${sp.a.id}_power";
        state = sp.a.state;
      })
      (common // {
        name = "${sp.b.name} power";
        unique_id = "split_${sp.b.id}_power";
        default_entity_id = "sensor.${sp.b.id}_power";
        state = "{{ ([(states('sensor.${sp.circuit}_power') | float(0)) - (states('sensor.${sp.a.id}_power') | float(0)), 0] | max) | round(1) }}";
      })
    ];
  c2Baseline = {
    platform = "statistics";
    name = "Master bath outlets baseline";
    unique_id = "master_bath_outlets_baseline";
    entity_id = "sensor.master_bath_outlets_power";
    state_characteristic = "value_min";
    max_age = { minutes = c2BaseMinutes; };
    sampling_size = 2000;
  };

  # Appliances on NO clamp, picked out of "unmonitored" by signature.
  #
  # Toaster (Chris, 2026-12-15): a 4-slice, dual wattage, on L12 (kitchen
  # double / living room TV wall, unclamped, right leg). Seen 07:48, 11:43
  # and 12:07 that day: unmonitored +790 W for ~2 min, right main's power
  # factor 0.92-0.93 -> 0.99-1.00 (a bare heating element). Both sides
  # should be ~1.6 kW. Rule: unmonitored minus its 15-minute MEDIAN (the
  # toaster is too short to move a median) lands in one of the bands, and
  # the right main reads resistive. The blender and mixer share L12 but are
  # motors (pf well under 1), so the pf test keeps them out.
  rightMainPf = "((${chan "b1"}[0].factor) | float(0))";
  detected = [
    { id = "toaster"; name = "Toaster"; bands = [ [ 650 950 ] [ 1400 1800 ] ]; minPf = 0.97;
      note = "L12, unclamped; one side ~790 W, both ~1.6 kW"; }
  ];
  unmonitoredMedianMinutes = 15;
  detectedSensor = a: {
    name = "${a.name} power";
    unique_id = "detected_${a.id}_power";
    default_entity_id = "sensor.${a.id}_power";
    unit_of_measurement = "W";
    device_class = "power";
    state_class = "measurement";
    availability = "{{ has_value('sensor.unmonitored_power') }}";
    attributes = { detected_from = "sensor.unmonitored_power"; signature = a.note; };
    state = "{% set d = (states('sensor.unmonitored_power') | float(0)) - (states('sensor.unmonitored_median') | float(0)) %}"
      + "{{ (d if (" + lib.concatMapStringsSep " or " (b: "${toString (builtins.elemAt b 0)} <= d <= ${toString (builtins.elemAt b 1)}") a.bands
      + ") and ${rightMainPf} >= ${toString a.minPf} else 0) | round(1) }}";
  };
  unmonitoredMedian = {
    platform = "statistics";
    name = "Unmonitored median";
    unique_id = "unmonitored_median";
    entity_id = "sensor.unmonitored_power";
    state_characteristic = "median";
    max_age = { minutes = unmonitoredMedianMinutes; };
    sampling_size = 2000;
  };

  # The kettle, without a clamp (Chris, 2026-12-24: "it's 220 volts at 3,000 W
  # for maybe a couple of minutes, that's a pretty distinctive signature").
  # Total watts alone are not enough (other ~3 kW blips look the same), but
  # the two mains clamps see it as the SAME unexplained step, ~1,470 W, on
  # both legs at once. Rule: the left leg's unexplained watts sit 1,380-1,560
  # over their 15-minute median, and the right leg's step matches it within
  # 80 W, or is 650-950 W bigger (the toaster running too, 12-16 07:29).
  #
  # It must hold for TWO polls. The Refoss does not refresh its channels at the
  # same instant, so when the stove cycles off, its clamp can read low while the
  # mains still carry it: one poll of a perfect-looking kettle (12-24 15:30, the
  # first evening live, delay_on was 10 s, less than one 15 s poll). Replayed at
  # 15 s over 2026-12-14..24 on total watts alone, against the clamp it had
  # then: one poll finds 15 of 15 runs with 6 false; two polls, 12 of 15 with 1
  # false, before the matching-legs test. The misses are the shortest runs.
  # Most runs are only 30-45 s, so the end is held back as long as the start:
  # the time on, and the energy, come out right, 20 s late.
  # Legs, from the breaker's row: odd = left lug, even = right; the one-clamp
  # 240 V loads (mult 2) draw their reading on both.
  onLeg = odd: c: (c.mult or 1) == 2
    || lib.mod (lib.toInt (builtins.substring 1 (-1) c.breaker)) 2 == (if odd then 1 else 0);
  legs = [ { id = "left"; name = "Left"; main = "a1"; odd = true; } { id = "right"; name = "Right"; main = "b1"; odd = false; } ];
  legSensor = l: {
    name = "${l.name} leg unexplained power";
    unique_id = "${l.id}_leg_unexplained_power";
    default_entity_id = "sensor.${l.id}_leg_unexplained_power";
    unit_of_measurement = "W";
    device_class = "power";
    state_class = "measurement";
    state = "{{ (${watts l.main} - (${lib.concatMapStringsSep " + " (c: watts c.port) (lib.filter (onLeg l.odd) circuits)})) | round(1) }}";
    availability = "{{ ${hasPort l.main} }}";
  };
  legMedian = l: {
    platform = "statistics";
    name = "${l.name} leg unexplained median";
    unique_id = "${l.id}_leg_unexplained_median";
    entity_id = "sensor.${l.id}_leg_unexplained_power";
    state_characteristic = "median";
    max_age = { minutes = unmonitoredMedianMinutes; };
    sampling_size = 2000;
  };
  legStep = id: "((states('sensor.${id}_leg_unexplained_power') | float(0)) - (states('sensor.${id}_leg_unexplained_median') | float(0)))";
  kettleSignature = {
    name = "Kettle signature";
    unique_id = "kettle_signature";
    default_entity_id = "binary_sensor.kettle_signature";
    state = "{% set l = ${legStep "left"} %}{% set extra = ${legStep "right"} - l %}"
      + "{{ 1380 <= l <= 1560 and ((extra | abs) <= 80 or 650 <= extra <= 950) }}";
    delay_on = { seconds = 20; }; # longer than one 15 s poll
    delay_off = { seconds = 20; };
    availability = "{{ has_value('sensor.left_leg_unexplained_median') and has_value('sensor.right_leg_unexplained_median') }}";
  };
  # Same unique_ids as when it had a clamp, so its entities, energy total and
  # history carry straight on.
  kettlePower = {
    name = "Kettle power";
    unique_id = "circuit_kettle_power";
    default_entity_id = "sensor.kettle_power";
    unit_of_measurement = "W";
    device_class = "power";
    state_class = "measurement";
    state = "{{ 2930 if is_state('binary_sensor.kettle_signature', 'on') else 0 }}"; # its measured draw, 2,895-2,960 W
    availability = "{{ has_value('sensor.unmonitored_power') }}";
    attributes = { detected_from = "both mains clamps"; signature = "equal ~1,470 W steps on both legs"; };
  };

  # The network closet clamp (C1, L4) split into what's on it (Chris,
  # 2026-12-15). Measured that day, Wallace off, closet ~150 W:
  #   fan          ~20 W  off 17:40:22 / on 17:41:24, steps ~-28 / +25 W
  #   lamp          4 W   too small to see; Chris's figure (on-step +3-5)
  #   IoT AP        3.5 W UniFi app "PoE in Use 3.2/45 W" + the switch's loss
  #   switch        6 W   estimate (spec max 15 W excl. PoE)
  #   backup drives 6.5 W each while spinning: four hd-idle parks dropped C1
  #                 ~26 W in all (13:51 and earlier that day)
  #   pool drives   6 W each x 6, estimate: parking D1/D2 gave no clear step
  #                 (the USB bridges may ignore it); D3-D5 never go idle
  #   gromit        the rest (~75-80 W). Includes WALLACE whenever it is on
  #                 (~153 W idle); nothing here knows Wallace's state yet.
  # The fan is assumed ON. An A/B test on whether it's still needed in
  # winter is planned (Chris); change closetFanOn if it goes.
  backupModel = "WDC_WD60EDAZ-11U78B0";
  backupDriveWatts = 6.5;
  closetFanOn = true;
  closetFixed = [
    { id = "closet_fan"; name = "Closet fan"; watts = if closetFanOn then 20 else 0; }
    { id = "closet_lamp"; name = "Closet lamp"; watts = 4; }
    { id = "house_switch"; name = "House switch"; watts = 6; }
    { id = "iot_ap"; name = "IoT access point"; watts = 3.5; }
    { id = "pool_drives"; name = "Pool drives"; watts = 36; }
  ];
  closetSensor = id: name: state: {
    name = "${name} power";
    unique_id = "closet_${id}_power";
    default_entity_id = "sensor.${id}_power";
    unit_of_measurement = "W";
    device_class = "power";
    state_class = "measurement";
    availability = "{{ has_value('sensor.pc_closet_power') }}";
    attributes.part_of = "sensor.pc_closet_power";
    inherit state;
  };
  backupState = "{{ ((states('sensor.backup_drives_spinning') | int(0)) * ${toString backupDriveWatts}) | round(1) }}";
  closetSensors =
    map (p: closetSensor p.id p.name "{{ ${toString p.watts} }}") closetFixed
    ++ [
      (closetSensor "backup_drives" "Backup drives" backupState)
      (closetSensor "gromit" "Gromit" ("{{ ([(states('sensor.pc_closet_power') | float(0))"
        + lib.concatMapStrings (p: " - (states('sensor.${p}_power') | float(0))") ((map (p: p.id) closetFixed) ++ [ "backup_drives" ])
        + ", 0] | max) | round(1) }}"))
      # Chris, 2026-12-15: the per-part split is too granular for the energy
      # view. These two go there with Gromit; the parts stay as sensors.
      (closetSensor "closet_drives" "Closet drives" (sumPower [ "pool_drives" "backup_drives" ]))
      (closetSensor "closet_misc" "Closet misc" (sumPower [ "closet_fan" "closet_lamp" "house_switch" "iot_ap" ]))
    ];
  sumPower = ids: "{{ (" + lib.concatMapStringsSep " + " (i: "(states('sensor.${i}_power') | float(0))") ids + ") | round(1) }}";
  closetEnergy = map (p: (energy p.id p.name) // { unique_id = "closet_${p.id}_energy"; })
    (closetFixed ++ [ { id = "backup_drives"; name = "Backup drives"; } { id = "gromit"; name = "Gromit"; }
      { id = "closet_drives"; name = "Closet drives"; } { id = "closet_misc"; name = "Closet misc"; } ]);

  # The dining-room fridge's own thermometer (the H5100 that was the
  # basement's, inside on the middle shelf since 2026-12-14 18:37; heard only
  # through shaun's BLE proxy). "Too warm" = it never got below fridgeTempMax
  # for a whole fridgeTempMinutes: a 30-minute MINIMUM, so a door opening or
  # the warm end of a normal cycle can't trip it. First guess at the line;
  # tune once a few full cycles show the normal range.
  fridgeTemp = "sensor.dining_fridge_thermometer_temperature";
  # 46, not 45 (Chris, 2026-12-16): with the worn cold control the fridge
  # peaks about 46 F before the compressor starts; alerts at 45 were noise.
  # Revisit once the ITC-1000 (arriving 12-20) holds it near 37 F.
  fridgeTempMax = 46;
  fridgeTempMinutes = 30;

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
    entity_id = srcOf s;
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
            message = "${s.label}: nothing above ${toString runWatts} W in ${toString s.hours} hours. Tripped breaker, unplugged, or a compressor that stopped.";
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
        triggers = [{ trigger = "numeric_state"; entity_id = srcOf s; above = runWatts; for = "00:02:00"; }];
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

    # gromit's own CPU + RAM power (Chris, 2026-12-15: split the network
    # closet clamp, C1, into gromit / drives / network gear). The CPU's RAPL
    # energy counters (package, core, uncore, dram) are root-only since the
    # 2020 PLATYPUS fix, so node_exporter's rapl collector has been failing
    # (node_scrape_collector_success{collector="rapl"} 0). Let its group read
    # them, nobody else. udev covers every boot; tmpfiles fixes the running
    # one at deploy. RAPL counts the CPU package and DRAM only: the PSU's
    # loss, the board, fans and drives are not in it.
    services.udev.extraRules = ''
      ACTION=="add", SUBSYSTEM=="powercap", KERNEL=="intel-rapl:*", RUN+="${pkgs.coreutils}/bin/chgrp node-exporter /sys%p/energy_uj", RUN+="${pkgs.coreutils}/bin/chmod 0440 /sys%p/energy_uj"
    '';
    systemd.tmpfiles.rules = [ "z /sys/class/powercap/intel-rapl:*/energy_uj 0440 root node-exporter -" ];

    # The same into HA, from Prometheus: watts over the last minute.
    services.home-assistant.config.rest = [{
      resource = "http://127.0.0.1:9090/api/v1/query";
      params.query = "sum(rate(node_rapl_package_joules_total[1m])) + sum(rate(node_rapl_dram_joules_total[1m]))";
      scan_interval = 30;
      timeout = 5;
      sensor = [{
        name = "Gromit CPU and RAM power";
        unique_id = "gromit_cpu_ram_power";
        unit_of_measurement = "W";
        device_class = "power";
        state_class = "measurement";
        value_template = "{{ (value_json.data.result[0].value[1] | float) | round(1) if value_json.data.result | count > 0 else none }}";
      }];
    }
    {
      # How many of the four backup drives are spinning: a drive with any
      # block I/O in the last 10 min (drive-spindown parks them after 10 min
      # idle). Picked by model, not sdX (letters drift). Checked against
      # hd-idle's own spunDown log on 2026-12-15: 4 at 13:45/13:50, 0 at
      # 13:55/14:05 (it parked them 13:51-13:52), 2 at 18:55 (sdh, sdj).
      # (The PoE reading from PR 614 is gone: the switch answers SNMP but
      # has no POWER-ETHERNET-MIB. The AP's 3.2 W came from the UniFi app.)
      resource = "http://127.0.0.1:9090/api/v1/query";
      params.query = "count((increase(node_disk_reads_completed_total[10m]) + increase(node_disk_writes_completed_total[10m])) > 0 and on(device) node_disk_info{model=\"${backupModel}\"}) or vector(0)";
      scan_interval = 60;
      timeout = 5;
      sensor = [{
        name = "Backup drives spinning";
        unique_id = "backup_drives_spinning";
        state_class = "measurement";
        value_template = "{{ (value_json.data.result[0].value[1] | int) if value_json.data.result | count > 0 else none }}";
      }];
    }];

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
          ] ++ lib.concatMap splitSensors splits ++ lib.concatMap pairSensors pairSplits ++ map detectedSensor detected ++ map legSensor legs ++ [ kettlePower ] ++ closetSensors ++ [
          {
            name = "Kitchen fridge compressor power";
            unique_id = "kitchen_fridge_compressor_power";
            default_entity_id = "sensor.kitchen_fridge_compressor_power";
            unit_of_measurement = "W";
            device_class = "power";
            state_class = "measurement";
            state = "{% set w = states('sensor.kitchen_fridge_power') | float(0) %}{{ w if ${toString (builtins.elemAt compressorBand 0)} <= w <= ${toString (builtins.elemAt compressorBand 1)} else 0 }}";
            availability = "{{ has_value('sensor.kitchen_fridge_power') }}";
          }
        ];
        binary_sensor = [ kettleSignature {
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
        ++ map splitEnergy (lib.concatMap (sp: [ sp.small sp.big ]) splits)
        ++ map splitEnergy (lib.concatMap (sp: [ sp.a sp.b ]) pairSplits)
        ++ [ c2Baseline unmonitoredMedian (energy "kettle" "Kettle") ] ++ map legMedian legs
        ++ map (a: (energy a.id a.name) // { unique_id = "detected_${a.id}_energy"; }) detected
        ++ closetEnergy
        ++ map peakSensor coldStorage
        ++ [{
          platform = "statistics";
          name = "Dining fridge minimum";
          unique_id = "dining_fridge_minimum";
          entity_id = fridgeTemp;
          state_characteristic = "value_min";
          max_age = { minutes = fridgeTempMinutes; };
          sampling_size = 2000;
        }];

      # Today's house kWh (resets at midnight), for the Homepage House tab.
      # sensor.house_energy is a running total since install.
      utility_meter = {
        house_energy_today = {
          name = "House energy today";
          unique_id = "house_energy_today";
          source = "sensor.house_energy";
          cycle = "daily";
        };
      };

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
            # Push only (warn): a fridge warms over hours, and the line is a
            # first guess until a few cycles of data are in.
            id = "dining_fridge_too_warm";
            alias = "Dining fridge too warm";
            mode = "single";
            triggers = [{ trigger = "numeric_state"; entity_id = "sensor.dining_fridge_minimum"; above = fridgeTempMax; }] ++ recheck;
            conditions = [{
              condition = "template";
              value_template = "{{ has_value('sensor.dining_fridge_minimum') and states('sensor.dining_fridge_minimum') | float > ${toString fridgeTempMax} and (state_attr('sensor.dining_fridge_minimum', 'age_coverage_ratio') or 0) > 0.8 }}";
            }];
            actions = [
              (raise {
                id = "dining-fridge-too-warm";
                severity = "warn";
                title = "Dining fridge too warm";
                message = "The dining-room fridge hasn't been below ${toString fridgeTempMax} F for ${toString fridgeTempMinutes} minutes (now {{ states('${fridgeTemp}') }} F). Check the door, then whether the compressor is running.";
                ack_required = true;
                escalate_after_min = 60;
                repeat_every_min = 120;
                max_calls = 1;
              })
            ];
          }
          {
            id = "dining_fridge_cold_again";
            alias = "Dining fridge cold again";
            mode = "single";
            triggers = [{ trigger = "numeric_state"; entity_id = fridgeTemp; below = fridgeTempMax - 3; for = "00:10:00"; }];
            actions = [ (clear "dining-fridge-too-warm") ];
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
