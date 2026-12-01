# Terminals in Chrome tabs (Home-Manager, chris on marcus).
#
# ttyd serves a real terminal (xterm.js) at http://localhost:7681; every tab you
# open runs `byobu-tab`, which gives that tab a byobu session. Asked for on
# 2026-12-01 so terminals can be managed as browser tabs.
#
# Security: ttyd has NO authentication — whoever reaches the port gets a shell
# as chris. So it is bound to the loopback interface only (never LAN/tailnet),
# and --check-origin refuses WebSocket connections from any other origin, so a
# web page open in Chrome can't connect to ws://localhost:7681 itself.
#
# Chrome keeps Ctrl+W / Ctrl+T / Ctrl+N and F5 (reload) for itself. A reload or
# a closed tab only DETACHES the byobu session; the next tab resumes it.
{ pkgs, lib, ... }:
let
  byobuTab = pkgs.writeShellApplication {
    name = "byobu-tab";
    runtimeInputs = [ pkgs.byobu pkgs.tmux pkgs.coreutils pkgs.gawk ];
    text = ''
      # Resume the oldest DETACHED session (a tab that was closed or reloaded);
      # if every session is already open in some tab, or there are none, start
      # a new one. `exit` in the shell ends a session for good.
      s=$(tmux list-sessions -F '#{session_attached} #{session_created} #{session_name}' 2>/dev/null \
            | awk '$1 == 0' | sort -k2,2n | head -n1 | cut -d' ' -f3-) || true

      # Tab title = the active pane's title (#T), which the shell sets: the ssh
      # wrapper below names the connection, and a remote shell that sets its own
      # title (Ubuntu: user@host: dir) overrides it. Byobu leaves set-titles OFF,
      # so without this the tab never changes. Server-wide (-g), applied on every
      # attach, so it also holds for sessions started from kitty.
      titles=(\; set-option -g set-titles on \; set-option -g set-titles-string '#T' \; set-option -g allow-set-title on)
      if [ -n "$s" ]; then
        exec byobu attach-session -t "=$s" "''${titles[@]}"
      fi
      exec byobu new-session "''${titles[@]}"
    '';
  };
in
{
  home.packages = [ byobuTab ];

  # Terminal titles inside byobu/tmux. The shared prompt (home/shell.nix) only
  # sets a title for TERM=xterm*/rxvt*, and inside tmux TERM is tmux-256color,
  # so add the same "user@host: dir" title there. `ssh` names the connection
  # in the title before connecting (network gear never sets one itself); the
  # prompt puts the local title back when the session ends.
  programs.bash.bashrcExtra = lib.mkAfter ''
    case "$TERM" in
      tmux*|screen*) PS1="\[\e]0;\u@\h: \w\a\]$PS1" ;;
    esac
    ssh() {
      # Destination = first non-option argument; skip the value of options that
      # take one (-p 22022, -i key, -J jump, -o Opt=x, ...).
      local dest="" a skip=0
      for a in "$@"; do
        if [ "$skip" = 1 ]; then skip=0; continue; fi
        case "$a" in
          -[BbcDEeFIiJLlmOoPpQRSWw]) skip=1 ;;
          -*) ;;
          *) dest="$a"; break ;;
        esac
      done
      printf '\e]0;ssh %s\a' "''${dest:-$*}"
      command ssh "$@"
    }
  '';

  # Super+Shift+Return: a terminal as a new TAB in the running Chrome window (on
  # purpose not a separate or app window). Super+Return still opens kitty.
  wayland.windowManager.hyprland.settings.bind = [
    "$mod SHIFT, Return, exec, google-chrome-stable --new-tab http://localhost:7681"
  ];

  systemd.user.services.ttyd = {
    Unit = {
      Description = "ttyd: byobu terminals in a browser tab (localhost only)";
      After = [ "hyprland-session.target" ];
    };
    Service = {
      ExecStart = "${pkgs.ttyd}/bin/ttyd --interface lo --port 7681 --writable --check-origin ${byobuTab}/bin/byobu-tab";
      WorkingDirectory = "%h";
      Restart = "on-failure";
      # The tmux server that holds the byobu sessions is forked from here, so it
      # lives in this unit's cgroup. KillMode=process stops/restarts ONLY ttyd,
      # so a deploy or `systemctl --user restart ttyd` doesn't kill the sessions.
      KillMode = "process";
    };
    # Bound to the Hyprland session (like Waybar) so it starts after Hyprland has
    # exported WAYLAND_DISPLAY etc. — wl-copy works inside the browser terminal.
    Install.WantedBy = [ "hyprland-session.target" ];
  };
}
