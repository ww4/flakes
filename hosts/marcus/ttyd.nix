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
{ pkgs, ... }:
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
      if [ -n "$s" ]; then
        exec byobu attach-session -t "=$s"
      fi
      exec byobu new-session
    '';
  };
in
{
  home.packages = [ byobuTab ];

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
