# Home Assistant: put the living-room stereo in standby when nothing is playing.
#
# Why: the Yamaha R-N301 gets left on. Measured 2026-12-14 with the house
# empty: switching it to standby dropped the right leg's unmonitored load
# 57 W -> 37 W, so ~20 W around the clock while silent (~$2/mo).
#
# Chris (2026-12-14): "if we can reliably detect that nothing is playing, we
# should turn it off". So the rule only acts on inputs where "not playing" can
# actually be read, and anything it can't read counts as playing:
#
#   network inputs (NET RADIO, SERVER, AirPlay, Spotify, Pandora):
#       the receiver's own Play_Info says Stop or Pause
#   OPTICAL (the TV):
#       the living-room Roku reports a sleeping power-mode (Suspend,
#       DisplayOff, Ready). The Roku is the only thing the TV plays through
#       the stereo (Chris, 2026-12-14: "No, nothing else").
#   TUNER, CD, COAXIAL, LINE1-3: not read (nothing to read); only the
#       overnight cutoff below applies.
#
# Overnight cutoff: any input, standby whenever it is on between 02:00 and
# 06:00 (Chris: "switch it off after 2am always, nobody is using it that late").
#
# Idle for 30 min straight -> standby. An unreachable receiver or Roku, or a
# value not listed above, is "not idle", so a fault never turns it off.
#
# Devices (both on the house LAN, no auth):
#   receiver  192.168.1.61, YNC XML API (static IP, set on the unit 2026-09-16)
#   Roku      192.168.1.89:8060, ECP /query/device-info (answers even in
#             Limited mode). ⚠️ IP assumed reserved in the router; if it moves,
#             OPTICAL reads "not idle" and the stereo is simply left alone.
{ config, lib, pkgs, ... }:

let
  receiver = "http://192.168.1.61/YamahaRemoteControl/ctrl";
  roku = "http://192.168.1.89:8060";
  idleMinutes = 30;
  nightStart = "02:00:00";
  nightEnd = "06:00:00";

  networkInputs = {
    "NET RADIO" = "NET_RADIO";
    "SERVER" = "SERVER";
    "AirPlay" = "AirPlay";
    "Spotify" = "Spotify";
    "Pandora" = "Pandora";
  };

  curl = "${pkgs.curl}/bin/curl";
  sed = "${pkgs.gnused}/bin/sed";

  # One JSON line: {"power","input","playback","roku"}. Exit non-zero if the
  # receiver doesn't answer (the sensor goes unavailable = not idle).
  stereoRead = pkgs.writeShellScript "stereo-read" ''
    set -u
    ync() {
      ${curl} -fsS -m 4 -X POST -H 'Content-Type: text/xml' --data "$1" ${receiver}
    }
    field() { ${sed} -n "s:.*<$1>\([^<]*\)</$1>.*:\1:p" | ${pkgs.coreutils}/bin/head -n1; }

    basic=$(ync '<YAMAHA_AV cmd="GET"><Main_Zone><Basic_Status>GetParam</Basic_Status></Main_Zone></YAMAHA_AV>') || exit 1
    power=$(printf '%s' "$basic" | field Power)
    input=$(printf '%s' "$basic" | field Input_Sel)
    [ -n "$power" ] || exit 1

    case "$input" in
    ${lib.concatStrings (lib.mapAttrsToList (i: s: "  \"${i}\") section=${s} ;;\n") networkInputs)}
      *) section= ;;
    esac

    playback=
    if [ "$power" = On ] && [ -n "$section" ]; then
      playback=$(ync "<YAMAHA_AV cmd=\"GET\"><$section><Play_Info>GetParam</Play_Info></$section></YAMAHA_AV>" | field Playback_Info) || playback=
    fi

    rokumode=
    if [ "$power" = On ] && [ "$input" = OPTICAL ]; then
      rokumode=$(${curl} -fsS -m 4 ${roku}/query/device-info | field power-mode) || rokumode=
    fi

    printf '{"power":"%s","input":"%s","playback":"%s","roku":"%s"}\n' \
      "$power" "$input" "$playback" "$rokumode"
  '';

  idleTemplate = ''
    {% set s = states.sensor.stereo %}
    {% if s is none or s.state != 'On' %}false{% else %}
    {% set i = state_attr('sensor.stereo', 'input') %}
    {% set pb = state_attr('sensor.stereo', 'playback') %}
    {% set r = state_attr('sensor.stereo', 'roku') %}
    {{ (i in ${builtins.toJSON (builtins.attrNames networkInputs)} and pb in ['Stop', 'Pause'])
       or (i == 'OPTICAL' and r in ['Suspend', 'DisplayOff', 'Ready']) }}
    {% endif %}'';
in
{
  config = lib.mkIf config.services.home-assistant.enable {
    # Plain `command_line`, not labelled (see home-assistant-power.nix).
    services.home-assistant.config.command_line = [{
      sensor = {
        name = "Stereo";
        unique_id = "stereo_status";
        command = "${stereoRead}";
        scan_interval = 60;
        command_timeout = 15;
        value_template = "{{ value_json.power }}";
        json_attributes = [ "input" "playback" "roku" ];
      };
    }];

    services.home-assistant.config.rest_command.stereo_standby = {
      url = receiver;
      method = "post";
      content_type = "text/xml";
      payload = ''<YAMAHA_AV cmd="PUT"><Main_Zone><Power_Control><Power>Standby</Power></Power_Control></Main_Zone></YAMAHA_AV>'';
      timeout = 5;
    };

    services.home-assistant.config."template stereo" = [{
      binary_sensor = [{
        name = "Stereo idle";
        unique_id = "stereo_idle";
        default_entity_id = "binary_sensor.stereo_idle";
        state = idleTemplate;
      }
      # On/off as a number, for Prometheus (its exporter drops text states).
      # Read by house-dashboard, which lights the receiver in its house model.
      {
        name = "Stereo on";
        unique_id = "stereo_on";
        default_entity_id = "binary_sensor.stereo_on";
        state = "{{ is_state('sensor.stereo', 'On') }}";
        availability = "{{ has_value('sensor.stereo') }}";
      }];
    }];

    services.home-assistant.config."automation stereo" = [{
      id = "stereo_auto_standby";
      alias = "Stereo: standby when nothing is playing";
      mode = "single";
      # comin deploys restart HA and reset `for:` timers, so also re-check
      # every 5 min against how long the idle state has actually lasted.
      triggers = [
        { trigger = "state"; entity_id = "binary_sensor.stereo_idle"; to = "on"; for = "00:${toString idleMinutes}:00"; }
        { trigger = "time_pattern"; minutes = "/5"; }
      ];
      conditions = [{
        condition = "template";
        value_template = "{% set s = states.binary_sensor.stereo_idle %}{{ s is not none and s.state == 'on' and now() - s.last_changed > timedelta(minutes=${toString idleMinutes}) }}";
      }];
      actions = [{ action = "rest_command.stereo_standby"; }];
    }
    {
      # Every 5 min in the window, so it also catches a stereo switched on
      # after 02:00 and survives an HA restart at 02:00.
      id = "stereo_night_standby";
      alias = "Stereo: standby overnight";
      mode = "single";
      triggers = [{ trigger = "time_pattern"; minutes = "/5"; }];
      conditions = [
        { condition = "time"; after = nightStart; before = nightEnd; }
        { condition = "state"; entity_id = "sensor.stereo"; state = "On"; }
      ];
      actions = [{ action = "rest_command.stereo_standby"; }];
    }];
  };
}
