# dow-forum: unattended upgrades of forum.driveonwood.com, as ONE reviewed command.
#
# WHY: on 2026-12-23 Chris handed forum upgrades to the agent, to run overnight.
# The first one was interrupted when Claude Code's auto-mode classifier blocked
# `ssh dow` while the forum was down for its rebuild. The classifier judges each
# command on its own, so a general "yes" from Chris cannot rule that out. A
# narrow allow rule can: those are resolved before the classifier runs (broad
# ones, like this host's Bash(*), are dropped in auto mode).
#
# So the rules below allow six exact commands and nothing else. None takes a
# free-form argument. Plain `ssh dow` still goes through the classifier.
#
# ⚠️ `dow-forum upgrade` DELETES old database copies on the droplet, as root:
# exactly the names in old_copies() in remote.sh, and only after a fresh backup
# has been read back from storage. The live postgres_data is never a candidate.
#
# test.sh runs remote.sh against stubs at build time, failure paths included. A
# real rollback on the droplet has NOT been exercised.
{ pkgs, ... }:

let
  gromit-notify = import ../notify-pkg.nix { inherit pkgs; };

  remote = pkgs.runCommand "dow-forum-remote.sh" { nativeBuildInputs = [ pkgs.bash pkgs.gawk pkgs.gzip pkgs.util-linux ]; } ''
    bash ${./test.sh} ${./remote.sh}
    cp ${./remote.sh} $out
  '';

  dow-forum = pkgs.writeShellApplication {
    name = "dow-forum";
    runtimeInputs = [ pkgs.openssh pkgs.curl pkgs.jq pkgs.coreutils pkgs.gnugrep ];
    text = ''
      # usage: dow-forum due | status | log | upgrade | rollback | site
      [ "$#" -eq 1 ] || { echo "usage: dow-forum due|status|log|upgrade|rollback|site" >&2; exit 2; }
      remote() {
        # Install the reviewed script fresh each time, then run that copy.
        ssh -o BatchMode=yes -o ConnectTimeout=20 dow \
          'sudo install -d -m 0700 /var/lib/dow-forum && sudo install -m 0700 /dev/stdin /var/lib/dow-forum/remote.sh' < ${remote}
        # shellcheck disable=SC2029  # $1 is one of the literals below
        ssh -o BatchMode=yes -o ConnectTimeout=20 dow "sudo bash /var/lib/dow-forum/remote.sh $1"
      }
      case "$1" in
        due)      bash ${./due.sh} ;;
        site)     curl -s -m 20 -o /dev/null -w '%{http_code}\n' https://forum.driveonwood.com/srv/status ;;
        status)   remote status ;;
        log)      remote log ;;
        upgrade)  remote start ;;
        rollback) remote rollback ;;
        *) echo "unknown: $1" >&2; exit 2 ;;
      esac
    '';
  };
in
{
  environment.systemPackages = [ dow-forum ];

  # Drop-in beside the managed-settings.json that services.claudeAgent generates:
  # Claude Code merges managed-settings.d/*.json into it and unions the lists.
  # Exact commands, no wildcards.
  environment.etc."claude-code/managed-settings.d/20-dow-forum.json".text = builtins.toJSON {
    permissions.allow = map (c: "Bash(dow-forum ${c})") [ "due" "status" "log" "upgrade" "rollback" "site" ];
  };

  # Chris, 2026-12-23: "make sure I hear about the forum being down ASAP in the
  # morning". Independent of any Claude session. Quiet unless the forum is down.
  systemd.services.dow-forum-morning = {
    description = "Tell Chris if the Drive On Wood forum is down";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    path = [ pkgs.curl pkgs.coreutils gromit-notify ];
    serviceConfig = { Type = "oneshot"; DynamicUser = true; };
    script = ''
      for _ in 1 2 3; do
        code=$(curl -s -m 20 -o /dev/null -w '%{http_code}' https://forum.driveonwood.com/srv/status || true)
        [ "$code" = 200 ] && { echo "forum up"; exit 0; }
        sleep 20
      done
      gromit-notify "Drive On Wood forum is DOWN" "forum.driveonwood.com is not answering (HTTP $code)." high warning https://forum.driveonwood.com
    '';
  };
  systemd.timers.dow-forum-morning = {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnCalendar = "*-*-* 06:35:00"; Persistent = true; };
  };
}
