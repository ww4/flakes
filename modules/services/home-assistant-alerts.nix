# Home Assistant -> switchboard house alerts (phone escalation).
#
# HA decides WHEN something is wrong; the switchboard's hook decides what to do
# about it, and owns the clock: push (ntfy, quiet-hours aware), then if nobody
# acknowledges, ring services.switchboard.alerts.targets in order, "press 1 to
# acknowledge". See pkgs/switchboard/src/switchboard/alerts.py.
#
# What HA gets (all Nix-owned, read-only in the UI):
#   rest_command.switchboard_alert_raise   id, severity (info|warn|wake), title,
#                                          message, ack_required,
#                                          escalate_after_min, repeat_every_min,
#                                          max_calls (call ROUNDS)
#   rest_command.switchboard_alert_ack     id      (an "Acknowledge" button)
#   rest_command.switchboard_alert_clear   id      (the condition resolved)
#   rest_command.switchboard_alert_ack_all
#   input_button.switchboard_test_alert    "Test alert call": the live test
#   input_button.switchboard_ack_all       "Acknowledge alerts"
#
# Raising is IDEMPOTENT per id: re-sending an active alert keeps its clock, and
# an acknowledged alert stays acknowledged until cleared. So automations may
# (and should) re-assert their condition freely -- at HA start and on a timer.
#
# Severity: "wake" pushes urgent and may call at ANY hour (Chris, 2026-11-29:
# only a freezer failure earns that). "warn"/"info" are held through quiet hours
# (22:00-07:00): the push is delivered at 07:00 and the call clock resumes then.
#
# ---------------------------------------------------------------------------
# FREEZER TEMPLATE -- the real freezer automations land after the Refoss EM16P
# is installed (circuit power is the second signal). The shape, to copy then:
#
#   {
#     id = "freezer_mudroom_warm";
#     alias = "Freezer: mudroom warming";
#     mode = "single";
#     triggers = [
#       # the condition itself, held 15 min so a lid opening doesn't count
#       { trigger = "numeric_state"; entity_id = "sensor.mudroom_freezer_temperature"; above = 10; for = "00:15:00"; }
#       # comin deploys restart HA and RESET `for:` timers; re-assert at start
#       # and every 5 min so an alert can't be lost across a restart
#       { trigger = "homeassistant"; event = "start"; }
#       { trigger = "time_pattern"; minutes = "/5"; }
#     ];
#     conditions = [ { condition = "numeric_state"; entity_id = "sensor.mudroom_freezer_temperature"; above = 10; } ];
#     actions = [{
#       action = "rest_command.switchboard_alert_raise";
#       data = {
#         id = "freezer-mudroom"; severity = "wake";
#         title = "Mudroom freezer warming";
#         message = "It is at {{ states('sensor.mudroom_freezer_temperature') | round(0) }} degrees.";
#         ack_required = true; escalate_after_min = 10; repeat_every_min = 20; max_calls = 6;
#       };
#     }];
#   }
#   # ...and its pair: below 5 degrees for 10 min (plus the same start/timer
#   # re-check) -> rest_command.switchboard_alert_clear { id = "freezer-mudroom"; }
#   # A power-based twin ("compressor hasn't run in 3 h", from the Refoss
#   # circuit) uses its own id so either signal can raise independently.
# ---------------------------------------------------------------------------
{ config, lib, ... }:

let
  hook = "http://127.0.0.1:${toString config.services.switchboard.hookPort}";
  post = path: {
    url = "${hook}${path}";
    method = "post";
    timeout = 15;
  };
  # A press restored at HA start has from_state None; a real press does not.
  # ("unknown" -> timestamp is the very first press, which must count.)
  realPress = {
    condition = "template";
    value_template = "{{ trigger.from_state is not none and trigger.from_state.state != 'unavailable' }}";
  };
in
{
  config = lib.mkIf (config.services.home-assistant.enable && config.services.switchboard.enable) {
    services.home-assistant.config = {
      rest_command = {
        switchboard_alert_raise = post "/v1/alert" // {
          content_type = "application/json";
          payload = ''{{ {"id": id, "severity": severity | default("warn"), "title": title, "message": message | default(""), "ack_required": ack_required | default(true), "escalate_after_min": escalate_after_min | default(10), "repeat_every_min": repeat_every_min | default(30), "max_calls": max_calls | default(3)} | to_json }}'';
        };
        switchboard_alert_ack = post "/v1/alert/{{ id }}/ack";
        switchboard_alert_clear = post "/v1/alert/{{ id }}/clear";
        switchboard_alert_ack_all = post "/v1/ack-all";
      };

      input_button = {
        switchboard_test_alert = { name = "Test alert call"; icon = "mdi:phone-alert"; };
        switchboard_ack_all = { name = "Acknowledge alerts"; icon = "mdi:phone-check"; };
      };

      "automation alerts" = [
        {
          # The live test. A fresh id per press, severity wake (so it rings even
          # if pressed in quiet hours), first call after 1 minute, one round.
          # Cleared after 15 minutes so it doesn't sit in the alert list.
          id = "switchboard_test_alert_call";
          alias = "Switchboard: test alert call";
          mode = "parallel";
          triggers = [ { trigger = "state"; entity_id = "input_button.switchboard_test_alert"; } ];
          conditions = [ realPress ];
          actions = [
            { variables = { tid = "ha-test-{{ now().timestamp() | int }}"; }; }
            {
              action = "rest_command.switchboard_alert_raise";
              data = {
                id = "{{ tid }}";
                severity = "wake";
                title = "Test alert from Home Assistant";
                message = "This is only a test. Nothing is wrong.";
                ack_required = true;
                escalate_after_min = 1;
                repeat_every_min = 5;
                max_calls = 1;
              };
            }
            { delay = "00:15:00"; }
            { action = "rest_command.switchboard_alert_clear"; data = { id = "{{ tid }}"; }; }
          ];
        }
        {
          id = "switchboard_ack_all";
          alias = "Switchboard: acknowledge all alerts";
          mode = "single";
          triggers = [ { trigger = "state"; entity_id = "input_button.switchboard_ack_all"; } ];
          conditions = [ realPress ];
          actions = [ { action = "rest_command.switchboard_alert_ack_all"; } ];
        }
      ];
    };
  };
}
