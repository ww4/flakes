# games-stream: the kids' old learning programs, played in a browser.
#
# Asked for by Chris 2026-12-29: click a button on any computer and play, with
# nothing to install and one set of saved games. The trial (Math Blaster alone)
# went live the same day; this is all of them behind a page of buttons.
#
# How: one container runs launcher.py, which serves the buttons and starts a
# session per game when it is opened. A session is Selkies (streams a 640x480
# screen and its sound to the page, stretched to fit) with the program running
# under Wine. nginx sends /play/<id>/ to that session and the rest to the
# launcher. What each program needs is in modules/lib/kids-titles.nix.
#
# The program files are copyrighted, so they are not in this repo or the Nix
# store: the agent copies them from the pool archive to ${stateDir}/files/<id>
# (prefix/, cd/, cover.png). A game without files has no button. Installed
# copies and saved games are in ${stateDir}/home/<id>.
#
# One session per game: everyone who opens the same game sees and controls the
# same screen. Nobody watching = frozen after 20 s, because several of these use
# a whole CPU core on their menu. It carries on where it was, and is closed
# after 3 idle hours.
#
# Exposure: the shared house vhost (tailnet + LAN through the global nginx
# source gate). No login. The container runs as an ordinary user with no
# capabilities. File transfer, clipboard, microphone and running commands are off.
{ config, lib, pkgs, ... }:

let
  port = 9213; # the launcher; games follow from 9221
  host = "games.rosemaryacres.com";
  stateDir = "/var/lib/games-stream";

  titles = import ../../lib/kids-titles.nix { inherit pkgs; };
  focus = import ../../lib/kids-focus.nix { inherit pkgs; };

  # In the order of the buttons. fit: start it through
  # FITWIN.EXE (fitwin.c), which looks after its windows. MIDI programs always are.
  shown = [
    { id = "jumpstart-toddlers"; }
    { id = "jumpstart-kindergarten"; }
    { id = "jumpstart-kindergarten-reading"; }
    { id = "jumpstart-1st-grade"; }
    { id = "mathblaster"; fit = true; sub = "Numbers"; }
    { id = "readingblaster"; fit = true; sub = "Letters and words"; }
    { id = "richard-scarry"; sub = "Reading"; }
    { id = "jumpstart-artist"; sub = "Art"; }
    { id = "music-ace"; sub = "Music"; }
    { id = "world-discovery"; sub = "Maps"; }
  ];

  # TEMPORARY: keeps the last 20 minutes of each game's sound in ${soundDir}, for
  # finding pops (Chris, 2026-12-29). Set to false to turn it off; to remove it,
  # drop recorder.py and everything here and in launcher.py that says `record`.
  recordSound = true;
  soundDir = "/var/lib/games-sound";

  wine = pkgs.wineWow64Packages.stable;
  winepulse = import ./winepulse wine;
  # World Discovery runs under the 32-bit-only Wine, which has its own copy.
  winepulse32 = import ./winepulse pkgs.wine;

  # Wine's ALSA (MIDI) and PulseAudio drivers are identical stub files. gromit
  # deduplicates its Nix store, which makes them one file, and Wine then takes
  # one driver for the other: no MIDI, and programs hang. One more byte at the
  # end keeps them apart; these go over the originals inside the container.
  midiDrivers = pkgs.runCommand "wine-midi-drivers" { } ''
    mkdir $out
    for a in i386 x86_64; do
      cat ${wine}/lib/wine/$a-windows/winealsa.drv <(printf '\0') > $out/$a.drv
    done
  '';

  session = { id, t, port, fit ? false, ... }:
    let
      prefix = "/config/${id}${lib.optionalString (t ? rev) "-${toString t.rev}"}";
    in
    pkgs.writeShellScript "games-stream-${id}" (''
      export PATH=${lib.makeBinPath ([ (t.wine or wine) pkgs.coreutils pkgs.diffutils pkgs.gnugrep pkgs.pulseaudio ]
        ++ lib.optionals (t.midi or false) [ pkgs.fluidsynth pkgs.alsa-utils ])}
      # Set by the image for its own programs; its libraries don't load into Nix ones.
      unset LD_PRELOAD LD_LIBRARY_PATH
      # Selkies' own ALSA settings know sound output but no sequencer (MIDI).
      unset ALSA_CONFIG_PATH ALSA_CONFIG_DIR ALSA_PLUGIN_DIR
      # launcher.py freezes and thaws the processes that carry this.
      export GAMES_ROLE=game
      export WINEPREFIX=${prefix} WINEDEBUG=-all
      # The container runs on UTC: in the evening the games' calendars showed tomorrow.
      export TZ=:${pkgs.tzdata}/share/zoneinfo/${config.time.timeZone}
      # Upscaled copies of the recorded sounds, if there are any: winepulse/hd.c.
      if [ -d /files/${id}/hd ]; then export KIDS_HD=/files/${id}/hd KIDS_HD_LOG="$GAMES_RUN/${id}.hd"; fi
      export WINEDLLOVERRIDES="mscoree,mshtml=;winemenubuilder.exe=d"

      if [ ! -d "$WINEPREFIX" ]; then
        new=$(mktemp -d "$WINEPREFIX.XXXXXX")
        cp -r --no-preserve=mode,ownership /files/${id}/prefix/. "$new/"
        mkdir -p "$new/dosdevices"
        ln -s ../drive_c "$new/dosdevices/c:"
        mv "$new" "$WINEPREFIX"
      fi
      ln -sfn /files/${id}/cd "$WINEPREFIX/dosdevices/r:"
      # Programs patched after they were installed: bring them up to date, without
      # the new prefix (and lost saved games) that a higher `rev` means.
      for f in ${lib.escapeShellArgs (t.patched or [ ])}; do
        cmp -s "/files/${id}/prefix/drive_c/$f" "$WINEPREFIX/drive_c/$f" ||
          cp --no-preserve=mode,ownership "/files/${id}/prefix/drive_c/$f" "$WINEPREFIX/drive_c/$f"
      done
      touch "$GAMES_RUN/${id}.installed"
      cd "$WINEPREFIX/"${lib.escapeShellArg (if t ? cdDir then "dosdevices/r:/${t.cdDir}" else "drive_c/${t.dir or ""}")}
      # These programs' speech is recorded as loud as it can be, so any music on
      # top of it went over the limit and crackled; at gain 0.8 most songs did
      # that alone. Turning the whole mix down makes the room: with KG's speech
      # over all 56 songs, clipped samples went from 1.4% to 0 (the median song).
      # The Blasters, without a synthesizer, clip the same way.
      # Selkies makes this output only when the page connects, so keep trying.
      (until pactl set-sink-volume output 0.6; do sleep 1; done) 2>/dev/null &
    '' + lib.optionalString (t.midi or false) ''
      # -z, -c: its usual buffer is 1 ms, which left hundreds of gaps a minute in
      # the music and cost PulseAudio 16% of a core. 23 ms: none, and 2%.
      # shell.port: it listens on a port of its own and quits if that is taken, so
      # a second game opened at the same time had no music.
      fluidsynth -is -o shell.port=${toString (port + 100)} -a pulseaudio -m alsa_seq -g 0.5 -z 1024 -c 4 \
        ${pkgs.soundfont-fluid}/share/soundfonts/FluidR3_GM2-2.sf2 >/dev/null 2>&1 &
      # Which synthesizer is this game's: see fitwin.c.
      export KIDS_SYNTH="Synth input port ($!:0)"
      # Loading its instruments can take 10 s. A program that starts before that
      # does not find the synthesizer and stays silent.
      for _ in {1..60}; do
        aconnect -l | grep -qF "$KIDS_SYNTH" && break
        sleep 0.5
      done
    '' + lib.optionalString (t ? game) ''
      ${focus} ${t.game} >/dev/null 2>&1 &
    '' + ''
      wine explorer /desktop=kids,640x480 ${lib.escapeShellArgs (
        lib.optional (fit || t.midi or false) ''R:\FITWIN.EXE'' ++ [ t.exe ] ++ (t.args or [ ]))}
      # Closed from inside the game: tell the launcher, which ends the session.
      touch "$GAMES_RUN/${id}.done"
      exec sleep infinity
    '');

  games = lib.imap0
    (i: g: g // {
      t = titles.${g.id};
      port = 9221 + i;
    })
    shown;

  settings = pkgs.writeText "games-stream.json" (builtins.toJSON {
    port = 3000;
    files = "/files";
    web = "${./web}";
    selkies = "/opt/selkies/bin/selkies";
    freezeAfter = 20;
    stopAfter = 3 * 3600;
    books = { id = "getty-dubay"; name = titles.getty-dubay.name; sub = "To print"; };
    flags = [
      "--addr=0.0.0.0" # inside the container; published on loopback below
      "--enable-basic-auth=false"
      "--allowed-origins=" # same origin only; the image allows any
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
      # The page plays a fixed number of frames behind. Longer ones ride out an
      # uneven network: 14 dropouts in 40 s became 3 in a test.
      "--audio-frame-duration-ms=40"
    ];
    record = lib.optionals recordSound [
      "${pkgs.coreutils}/bin/env" "TZDIR=${pkgs.tzdata}/share/zoneinfo"
      "PATH=${lib.makeBinPath [ pkgs.pulseaudio pkgs.flac ]}"
      "${pkgs.python3}/bin/python3" "${./recorder.py}"
      "/rec" "${config.time.timeZone}" "20" "300000000"
    ];
    # A list keeps the order.
    order = map (g: g.id) games;
    games = lib.listToAttrs (map
      (g: lib.nameValuePair g.id {
        inherit (g) port;
        sub = g.sub or "";
        inherit (g.t) name;
        session = "${session g}";
        prefix = "/config/${g.id}${lib.optionalString (g.t ? rev) "-${toString g.t.rev}"}";
      })
      games);
  });

  proxy = p: extra: {
    proxyPass = "http://127.0.0.1:${toString p}";
    proxyWebsockets = true;
    extraConfig = ''
      proxy_set_header Host $host;
      proxy_set_header X-Real-IP $remote_addr;
      proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
      proxy_set_header X-Forwarded-Proto $scheme;
    '' + extra;
  };
in
{
  virtualisation.oci-containers.containers.games-stream = {
    # LinuxServer's Selkies base image, tag debiantrixie, Selkies 2.3.1 (2026-12-29).
    image = "ghcr.io/linuxserver/baseimage-selkies@sha256:8a46d5b8a7df3424f93f7a9296722d7ba02eb1e79e01a8b3a54fb05c829d2180";
    user = "911:911"; # the image's own `abc` user; skips its root start-up
    entrypoint = "${pkgs.python3}/bin/python3";
    cmd = [ "${./launcher.py}" "${settings}" ];
    environment.HOME = "/config";
    ports = [ "127.0.0.1:${toString port}:3000" ]
      ++ map (g: "127.0.0.1:${toString g.port}:${toString g.port}") games;
    volumes = [
      "/nix/store:/nix/store:ro"
      "${stateDir}/files:/files:ro"
      "${stateDir}/home:/config"
    ] ++ map (a: "${midiDrivers}/${a}.drv:${wine}/lib/wine/${a}-windows/winealsa.drv:ro") [ "i386" "x86_64" ]
      ++ [ "${winepulse}/winepulse.so:${wine}/lib/wine/x86_64-unix/winepulse.so:ro" ]
      ++ [ "${winepulse32}/winepulse.so:${pkgs.wine}/lib/wine/i386-unix/winepulse.so:ro" ]
      ++ lib.optional recordSound "${soundDir}:/rec";
    extraOptions = [
      "--init" # reaps what the Wine programs leave behind
      "--cap-drop=ALL"
      "--security-opt=no-new-privileges"
      "--memory=4g"
      "--cpus=3"
      "--pids-limit=2048"
      "--shm-size=512m"
      # The synthesizers for the MIDI programs listen on the ALSA sequencer.
      "--device=/dev/snd/seq"
      "--group-add=${toString config.ids.gids.audio}"
    ];
  };
  boot.kernelModules = [ "snd-seq" ];

  systemd.tmpfiles.rules = [
    "d ${stateDir}       0755 root   root  -"
    "d ${stateDir}/files 0755 claude users -" # filled by the agent
    "d ${stateDir}/home  0750 911    911   -" # saved games live here
  ] ++ lib.optional recordSound "d ${soundDir} 2750 911 users -"; # the agent reads it

  services.nginx.virtualHosts.${host} = {
    forceSSL = true;
    enableACME = true;
    acmeRoot = null;
    locations = {
      "/" = proxy port "";
    } // lib.listToAttrs (map
      (g: lib.nameValuePair "/play/${g.id}/" (proxy g.port ''
        proxy_read_timeout 1h;
        proxy_send_timeout 1h;
        proxy_buffering off;
      ''))
      games);
  };
}
