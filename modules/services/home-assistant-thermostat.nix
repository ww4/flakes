# Living-room thermostat: hold the ROOM at a temperature, not the mini split's
# own intake sensor (Chris, 2027-01-01).
#
# Why: the Turbro's sensor sits in the head and reads 1-4 F warmer than the
# room thermometer, so at "71" it throttled early. On 2027-01-01 at 23-25 F
# outside it idled along at ~1,000 W (it can pull 1,500+) while the room slid
# from 69.6 to 68.
#
# How: every 15 min, trim the unit's setpoint from the room error:
#     setpoint = target + 1 + 2 x (target - room)
# clamped to [target - 2, target + 5] and never above 76. It is deliberately
#   - a TRIM, not generic_thermostat: an inverter should modulate, not be
#     switched on and off;
#   - proportional, with no stored integral: the room moves over hours, so an
#     integral would wind up and overshoot, and comin restarts HA on deploys.
#     A sensor offset of 1.5 F settles ~0.2 F under target, 4 F ~1 F under.
#
# Uses: input_boolean.living_room_thermostat (OFF on first deploy, so merging
# changes nothing until it is switched on) and input_number.living_room_target.
# While it is on, set the TARGET: a setpoint sent from the remote, the
# `minisplit` CLI or homelab-mcp is overwritten at the next pass.
#
# Fails to plain behaviour: no reading from the room thermometer for 45 min,
# or switching the thermostat off, puts the unit on the target itself. If HA
# dies, the unit keeps its last setpoint, which the clamp bounds. It never
# turns the unit on or off and only acts in heat mode.
#
# Living room only: the master's Costway has no network control.
{ config, lib, ... }:

let
  climate = "climate.living_room_mini_split";
  room = "sensor.living_room_thermometer_temperature";
  humidity = "sensor.living_room_thermometer_humidity";
  enabled = "input_boolean.living_room_thermostat";
  target = "input_number.living_room_target";

  # last_reported, not last_updated: a steady room reports the same value.
  # The same sensor's humidity counts as proof it is being heard.
  setpoint = ''
    {% set t = states('${target}') | float %}
    {% set r = states('${room}') %}
    {% set seen = [states['${room}'], states['${humidity}']] | select('defined') | reject('none') | map(attribute='last_reported') | list %}
    {% set fresh = is_number(r) and seen | count > 0 and (now() - seen | max).total_seconds() < 2700 %}
    {% if is_state('${enabled}', 'on') and fresh %}
      {% set want = t + 1 + 2 * (t - r | float) %}
      {{ [[want, t - 2] | max, t + 5, 76] | min | round(0) | int }}
    {% else %}
      {{ t | round(0) | int }}
    {% endif %}
  '';
in
{
  config = lib.mkIf config.services.home-assistant.enable {
    services.home-assistant.config = {
      input_boolean.living_room_thermostat = {
        name = "Living room thermostat";
        icon = "mdi:home-thermometer";
      };
      # No `initial`: HA restores the last value. The very first value is `min`.
      input_number.living_room_target = {
        name = "Living room target";
        icon = "mdi:thermostat";
        min = 64;
        max = 74;
        step = 1;
        unit_of_measurement = "°F";
        mode = "box";
      };

      "automation thermostat" = [
        {
          id = "living_room_thermostat";
          alias = "Thermostat: living room mini split";
          mode = "single";
          max_exceeded = "silent";
          triggers = [
            { trigger = "time_pattern"; minutes = "/15"; }
            { trigger = "state"; entity_id = target; for = "00:00:05"; }
            { trigger = "state"; entity_id = enabled; from = "off"; to = "on"; }
            { trigger = "state"; entity_id = enabled; from = "on"; to = "off"; id = "released"; }
          ];
          conditions = [
            {
              condition = "template";
              value_template = "{{ is_state('${enabled}', 'on') or trigger.id == 'released' }}";
            }
            { condition = "state"; entity_id = climate; state = "heat"; }
            { condition = "template"; value_template = "{{ is_number(states('${target}')) }}"; }
          ];
          actions = [
            { variables.want = setpoint; }
            # Write only on a real change.
            {
              condition = "template";
              value_template = "{{ (state_attr('${climate}', 'temperature') | float(0) - want | float) | abs >= 1 }}";
            }
            {
              action = "climate.set_temperature";
              target.entity_id = climate;
              data.temperature = "{{ want }}";
            }
          ];
        }
      ];
    };
  };
}
