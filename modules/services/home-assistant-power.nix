# Home Assistant: house power by circuit (Refoss EM16P) and the alerts it feeds.
#
# Hardware (installed 2026-12-12): Refoss EM16P at 192.168.1.111, 2 x 200 A
# mains clamps + 16 x 60 A circuit clamps. HA reads it with the built-in
# `refoss` integration (local only, polls every 15 s). The device is not bound
# to any cloud account.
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
#   C3 L14 island             C6 floating spare, now on L1 (master bedroom
#                                outlets), clamped REVERSED because L1 is an
#                                odd row on an even-leg port. Rule for the
#                                spare: even row = normal arrow, odd row =
#                                reversed; then rename it below.
# The 240 V loads have ONE clamp on one leg, so their power is x2. Close for
# the heating elements; the dryer's motor and the stove's clock and light run
# on one leg only, so those two read slightly off.
#
# Entity IDs: the Refoss integration names its sensors after the device
# ("<device>_a4_power" ...) and its unique IDs ("<mac>_<channel><key>") don't
# fit home-assistant-registry's MAC- prefix rule. So the circuit sensors here
# find their channel by PORT among the refoss integration's entities, and keep
# working whatever the device ends up called.
#
# What this adds, all Nix-owned:
#   sensor.<circuit>_power    W, one per circuit, x2 applied (template)
#   sensor.<circuit>_energy   kWh, running total (Riemann sum of the above)
#   sensor.house_power / _energy, sensor.unmonitored_power
#   alerts (switchboard, see home-assistant-alerts.nix):
#     dining freezers circuit dead   wake  (Chris: a freezer failure may wake him)
#     dining freezers not cycling    warn  (thresholds are first guesses: tune
#                                           them on a week of data)
#     kitchen fridge circuit dead    warn
#     power monitor offline          warn  (every power alert is blind then)
# Long history: HA's Prometheus exporter, scraped every 15 s (the Refoss poll
# rate) by home-assistant.nix.
#
# Not here yet: cost per task (Owen Electric tariff x circuit energy), a
# Grafana board, the mudroom freezer (is it on L1? the spare clamp will tell).
{ config, lib, ... }:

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
    { port = "c6"; id = "master_outlets"; name = "Master bedroom outlets (spare clamp)"; breaker = "L1"; }
  ];
  mains = [ "a1" "b1" ];

  # The refoss entity for a port's power. Exact suffix, so "_a4_power" never
  # matches "_a4_power_factor".
  refossPower = port:
    "(integration_entities('refoss') | select('search', '_${port}_power$') | list + ['sensor.refoss_${port}_missing']) | first";

  circuitSensor = c: {
    name = "${c.name} power";
    unique_id = "circuit_${c.id}_power";
    unit_of_measurement = "W";
    device_class = "power";
    state_class = "measurement";
    state = "{% set e = ${refossPower c.port} %}{{ (states(e) | float * ${toString (c.mult or 1)}) | round(1) }}";
    availability = "{% set e = ${refossPower c.port} %}{{ has_value(e) }}";
    attributes = {
      breaker = c.breaker;
      refoss_port = lib.toUpper c.port;
      multiplier = toString (c.mult or 1);
    };
  };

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

  # Thresholds. First guesses (Chris, 2026-12-12: three chest freezers on L15
  # read 188 W with compressors running). Tune on a week of history.
  deadWatts = 3; # a circuit with anything plugged in idles above this
  deadFor = 30; # minutes below deadWatts before "dead"
  cycleWatts = 40; # a compressor running draws well above this
  cycleHours = 4; # no compressor run in this long = something's wrong

  # comin deploys restart HA and RESET `for:` timers, so each alert re-checks
  # at start and every 5 min, and holds by last_changed instead of `for:`.
  recheck = [
    { trigger = "homeassistant"; event = "start"; }
    { trigger = "time_pattern"; minutes = "/5"; }
  ];
  heldBelow = entity: watts: minutes: {
    condition = "template";
    value_template = "{{ has_value('${entity}') and states('${entity}') | float < ${toString watts} and now() - states.${entity}.last_changed > timedelta(minutes=${toString minutes}) }}";
  };

  raise = args: { action = "rest_command.switchboard_alert_raise"; data = args; };
  clear = id: { action = "rest_command.switchboard_alert_clear"; data = { inherit id; }; };

  circuitDead = { id, entity, label, severity }: [
    {
      id = "power_${id}_dead";
      alias = "Power: ${label} circuit dead";
      mode = "single";
      triggers = [{ trigger = "numeric_state"; entity_id = entity; below = deadWatts; for = "00:${toString deadFor}:00"; }] ++ recheck;
      conditions = [ (heldBelow entity deadWatts deadFor) ];
      actions = [
        (raise {
          id = "power-${id}-dead";
          inherit severity;
          title = "${label}: no power";
          message = "The ${label} circuit has drawn under ${toString deadWatts} W for ${toString deadFor} minutes. Tripped breaker, unplugged, or dead.";
          ack_required = true;
          escalate_after_min = 10;
          repeat_every_min = 20;
          max_calls = 6;
        })
      ];
    }
    {
      id = "power_${id}_dead_clear";
      alias = "Power: ${label} circuit back";
      mode = "single";
      triggers = [{ trigger = "numeric_state"; entity_id = entity; above = 20; for = "00:05:00"; }];
      actions = [ (clear "power-${id}-dead") ];
    }
  ];
in
{
  # The alerts use the switchboard rest_commands (home-assistant-alerts.nix).
  config = lib.mkIf (config.services.home-assistant.enable && config.services.switchboard.enable) {
    # Refoss discovery: HA broadcasts to udp/9988 and the device answers to
    # udp/9989. Without this the config flow finds nothing.
    networking.firewall.interfaces."enp3s0".allowedUDPPorts = [ 9989 ];

    services.home-assistant.config = {
      "template power" = [{
        sensor = map circuitSensor circuits ++ [
          {
            name = "House power";
            unique_id = "house_power";
            unit_of_measurement = "W";
            device_class = "power";
            state_class = "measurement";
            state = "{{ (" + lib.concatMapStringsSep " + " (p: "states(${refossPower p}) | float") mains + ") | round(1) }}";
            availability = "{{ " + lib.concatMapStringsSep " and " (p: "has_value(${refossPower p})") mains + " }}";
          }
          {
            # Everything not on a clamp: lights, the other outlet circuits.
            # Small negatives come from the x2 estimate on 240 V loads.
            name = "Unmonitored power";
            unique_id = "unmonitored_power";
            unit_of_measurement = "W";
            device_class = "power";
            state_class = "measurement";
            state = "{{ (states('sensor.house_power') | float - (${sumOf (map (c: c.id) circuits)})) | round(1) }}";
            availability = "{{ has_value('sensor.house_power') }}";
          }
        ];
      }];

      "sensor power" =
        map (c: energy c.id c.name) circuits
        ++ [
          (energy "house" "House")
          {
            # The largest draw on the freezer circuit over the window: a
            # compressor run shows as a peak well above cycleWatts.
            platform = "statistics";
            name = "Dining freezers peak";
            unique_id = "dining_freezers_peak";
            entity_id = "sensor.dining_freezers_power";
            state_characteristic = "value_max";
            max_age = { hours = cycleHours; };
            sampling_size = 2000;
          }
        ];

      "automation power" =
        circuitDead { id = "dining_freezers"; entity = "sensor.dining_freezers_power"; label = "Dining freezers"; severity = "wake"; }
        ++ circuitDead { id = "kitchen_fridge"; entity = "sensor.kitchen_fridge_power"; label = "Kitchen fridge"; severity = "warn"; }
        ++ [
          {
            # Power is on but no compressor ran for hours: a freezer that has
            # stopped cooling. Warn, not wake, until the thresholds are tuned.
            id = "power_dining_freezers_not_cycling";
            alias = "Power: dining freezers not cycling";
            mode = "single";
            triggers = [{ trigger = "numeric_state"; entity_id = "sensor.dining_freezers_peak"; below = cycleWatts; }] ++ recheck;
            conditions = [{
              # A full window of samples, so a fresh restart can't trip it.
              condition = "template";
              value_template = "{{ has_value('sensor.dining_freezers_peak') and states('sensor.dining_freezers_peak') | float < ${toString cycleWatts} and (state_attr('sensor.dining_freezers_peak', 'age_coverage_ratio') or 0) > 0.9 }}";
            }];
            actions = [
              (raise {
                id = "power-dining-freezers-not-cycling";
                severity = "warn";
                title = "Dining freezers: no compressor run in ${toString cycleHours} h";
                message = "The dining freezer circuit hasn't gone above ${toString cycleWatts} W in ${toString cycleHours} hours. A freezer may have stopped cooling.";
                ack_required = true;
                escalate_after_min = 30;
                repeat_every_min = 60;
                max_calls = 2;
              })
            ];
          }
          {
            id = "power_dining_freezers_cycling_again";
            alias = "Power: dining freezers cycling again";
            mode = "single";
            triggers = [{ trigger = "numeric_state"; entity_id = "sensor.dining_freezers_power"; above = cycleWatts; for = "00:02:00"; }];
            actions = [ (clear "power-dining-freezers-not-cycling") ];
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
