# games-stream: play the kids' old learning programs in a browser.
#
# Asked for by Chris 2026-12-29: click a button on any computer and play, with
# nothing to install and one set of saved games. This is the TRIAL, with one
# program (Math Blaster Ages 4-6). If it feels right, the rest follow.
#
# How: a container runs the program under Wine on a 640x480 screen and Selkies
# streams its picture and sound to the page, stretched to fill the window. The
# program files are the same ready-to-run copies modules/kids-programs.nix uses
# on shaun. They are copyrighted, so they are not in this repo or the Nix store:
# the agent copies them from the pool archive to ${stateDir}/files.
#
# One session: everyone who opens the page sees and controls the same game.
# Nobody watching = the program is frozen (it uses most of a CPU core even on
# its menu), and it carries on where it was when someone comes back.
#
# Exposure: the shared house vhost (tailnet + LAN through the global nginx
# source gate). No login. The container runs as an ordinary user with no
# capabilities. File transfer, clipboard, microphone and running commands are off.
{ pkgs, ... }:

let
  port = 9213;
  host = "games.rosemaryacres.com";
  stateDir = "/var/lib/games-stream";
  wine = pkgs.wineWow64Packages.stable;

  session = pkgs.writeShellScript "games-stream-session" ''
    export PATH=${pkgs.lib.makeBinPath [ wine pkgs.coreutils pkgs.gnugrep pkgs.procps ]}
    # Set by the image for its own programs; its libraries don't load into Nix ones.
    unset LD_PRELOAD LD_LIBRARY_PATH
    export WINEPREFIX=/config/mathblaster WINEDEBUG=-all
    export WINEDLLOVERRIDES="mscoree,mshtml=;winemenubuilder.exe=d"

    until [ -e /files/mathblaster/cd/MBJR32.EXE ]; do sleep 10; done
    if [ ! -d "$WINEPREFIX" ]; then
      new=$(mktemp -d "$WINEPREFIX.XXXXXX")
      cp -r --no-preserve=mode,ownership /files/mathblaster/prefix/. "$new/"
      mkdir -p "$new/dosdevices"
      ln -s ../drive_c "$new/dosdevices/c:"
      ln -s /files/mathblaster/cd "$new/dosdevices/r:"
      mv "$new" "$WINEPREFIX"
    fi

    # Freeze the program 20 s after the last viewer leaves. 0BB8 = port 3000.
    (
      idle=0 frozen=
      while sleep 2; do
        if grep -qE '^ *[0-9]+: [0-9A-F]+:0BB8 [0-9A-F]+:[0-9A-F]+ 01 ' /proc/net/tcp /proc/net/tcp6; then
          idle=0
          [ -z "$frozen" ] || { pkill -CONT -f 'mbjr32\.exe'; frozen=; }
        else
          idle=$((idle + 1))
          [ "$idle" -lt 10 ] || [ -n "$frozen" ] || { pkill -STOP -f 'mbjr32\.exe' && frozen=1; }
        fi
      done
    ) &

    cd "$WINEPREFIX/drive_c"
    # The game's own Exit button brings it back to the start.
    while :; do
      wine 'R:\mbjr32.exe' 'R:\mbjr.bap'
      sleep 2
    done
  '';
in
{
  virtualisation.oci-containers.containers.games-stream = {
    # LinuxServer's Selkies base image, tag debiantrixie, Selkies 2.3.1 (2026-12-29).
    image = "ghcr.io/linuxserver/baseimage-selkies@sha256:8a46d5b8a7df3424f93f7a9296722d7ba02eb1e79e01a8b3a54fb05c829d2180";
    user = "911:911"; # the image's own `abc` user; skips its root start-up
    entrypoint = "/opt/selkies/bin/selkies";
    cmd = [
      "session"
      "--session=${session}"
      "--addr=0.0.0.0" # inside the container; published on loopback below
      "--port=3000"
      "--ui-title=Math Blaster"
      "--manual-resolution=true"
      "--manual-width=640"
      "--manual-height=480"
      "--framerate=30"
      "--use-cpu=true"
      "--ui-show-sidebar=false"
      "--ui-show-logo=false"
      "--microphone-enabled=false"
      "--webcam-enabled=false"
      "--gamepad-enabled=false"
      "--command-enabled=false"
      "--file-transfers="
      "--enable-clipboard=false"
      "--enable-sharing=false"
      "--printing-enabled=false"
    ];
    environment.HOME = "/config";
    ports = [ "127.0.0.1:${toString port}:3000" ];
    volumes = [
      "/nix/store:/nix/store:ro"
      "${stateDir}/files:/files:ro"
      "${stateDir}/home:/config"
    ];
    extraOptions = [
      "--cap-drop=ALL"
      "--security-opt=no-new-privileges"
      "--memory=2g"
      "--cpus=2"
      "--pids-limit=512"
      "--shm-size=256m"
    ];
  };

  systemd.tmpfiles.rules = [
    "d ${stateDir}       0755 root   root  -"
    "d ${stateDir}/files 0755 claude users -" # filled by the agent
    "d ${stateDir}/home  0750 911    911   -" # saved games live here
  ];

  services.nginx.virtualHosts.${host} =
    import ../lib/proxy-vhost.nix {
      inherit port;
      extraConfig = ''
        proxy_read_timeout 1h;
        proxy_send_timeout 1h;
        proxy_buffering off;
      '';
    };
}
