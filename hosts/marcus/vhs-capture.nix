# VHS tape capture on marcus — Home-Manager side (chris). marcus sits on top of
# the Samsung DVD-V2000 deck with the Elgato Video Capture V2 stick (cx231xx) in a
# USB port. Click "Capture VHS tape" in the launcher (or Super+Shift+R): a kitty
# window asks for the tape name, a preview window opens, and the recording stops
# by itself at end of tape. Files land in /srv/vhs-capture (see configuration.nix
# for the directory). The script is ./vhs-capture.sh; its header documents knobs.
{ pkgs, ... }:
let
  vhsCapture = pkgs.writeShellApplication {
    name = "vhs-capture";
    runtimeInputs = with pkgs; [
      ffmpeg            # ffmpeg + ffplay (v4l2 + pulse inputs, tee muxer, ffv1)
      v4l-utils         # v4l2-ctl: pick S-Video/composite, set NTSC
      pulseaudio        # pactl only — finds the stick's audio source on PipeWire
      libnotify coreutils gawk gnugrep
    ];
    text = builtins.readFile ./vhs-capture.sh;
  };
  vhsCaptureWindow = pkgs.writeShellScriptBin "vhs-capture-window" ''
    exec ${pkgs.kitty}/bin/kitty --class vhs-capture --title "VHS capture" ${vhsCapture}/bin/vhs-capture "$@"
  '';
in
{
  home.packages = [ vhsCapture vhsCaptureWindow ];

  xdg.desktopEntries.vhs-capture = {
    name = "Capture VHS tape";
    comment = "Record a VHS tape from the Elgato stick (stops at end of tape)";
    exec = "vhs-capture-window";
    icon = "media-record";
    terminal = false;
    categories = [ "AudioVideo" "Recorder" ];
  };

  wayland.windowManager.hyprland.settings.bind = [
    "$mod SHIFT, R, exec, vhs-capture-window"
  ];
}
