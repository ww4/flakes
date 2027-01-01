# kids-focus <program>: give the keyboard to that program's window once it opens.
#
# Some JumpStart programs show a splash screen and start the real game as a
# second program. Wine makes the game the active window, but the X server goes on
# sending the keys to the splash program, which drops them, so nothing typed
# arrives (JumpStart Kindergarten Reading, name screen). This moves only the X
# focus. Activating the game again from inside Wine also works, but it interrupts
# the game, which then stays on its logo until someone clicks.
{ pkgs }:

pkgs.writeShellScript "kids-focus" ''
  export PATH=${pkgs.lib.makeBinPath [ pkgs.xdotool pkgs.coreutils ]}
  for _ in {1..240}; do
    window=$(xdotool search --onlyvisible --classname "^''${1//./\\.}$" 2>/dev/null | tail -n 1)
    if [ -n "$window" ]; then
      [ "$(xdotool getwindowfocus -f 2>/dev/null)" = "$window" ] && exit 0
      xdotool windowfocus "$window" 2>/dev/null
    fi
    sleep 0.5
  done
''
