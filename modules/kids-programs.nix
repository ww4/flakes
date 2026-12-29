# The kids' old learning programs (JumpStart, Blaster, Richard Scarry...), run
# under Wine from hard drive copies: no discs, no installers, no product keys.
#
# To put one on a machine: import this file and list it in
# `services.kids-programs.titles`. The program files are NOT in this repo or the
# Nix store (they are copyrighted). The agent copies them from gromit's archive,
# /mnt/fusion/ISOs/kids-software/ready/<title>, to /var/lib/kids-programs/<title>.
#
# Each title folder holds `prefix` (Wine with the program already installed),
# `cd` (the disc's files) and `icon.png`. The first start copies `prefix` into
# the user's home, so every user keeps their own saved games.
{ config, lib, pkgs, ... }:

let
  cfg = config.services.kids-programs;
  dataDir = "/var/lib/kids-programs";
  wine = pkgs.wineWow64Packages.stable;

  # midi = true: the program plays music as MIDI notes, so run a synthesizer
  # alongside it to turn them into sound.
  # rev: raise it when the archived `prefix` changes. Everyone then starts from
  # the new one; saved games from the old one stay in its folder, unused.
  # window = true: run inside a 640x480 Wine desktop window, for programs that
  # draw in the corner of a modern screen instead of centering themselves.
  titles = {
    jumpstart-kindergarten = { name = "JumpStart Kindergarten"; exe = ''C:\KA\KG\KG.EXE''; dir = "KA/KG"; };
    jumpstart-1st-grade = { name = "JumpStart 1st Grade"; exe = ''C:\KA\FG\FG.EXE''; dir = "KA/FG"; };
    jumpstart-kindergarten-reading = {
      name = "JumpStart Kindergarten Reading";
      exe = ''C:\KA\JSKR\JSKR.EXE'';
      dir = "KA/JSKR";
      window = true;
    };
    jumpstart-artist = {
      name = "JumpStart Artist";
      exe = ''C:\Program Files (x86)\Knowledge Adventure\JSARTIST\jsartist.exe'';
      dir = "Program Files (x86)/Knowledge Adventure/JSARTIST";
      window = true;
    };
    # The archived Blaster discs carry a small replacement for their SmartHeap
    # memory library, which crashes under Wine.
    mathblaster = { name = "Math Blaster Ages 4-6"; exe = ''R:\mbjr32.exe''; args = [ ''R:\mbjr.bap'' ]; };
    readingblaster = {
      name = "Reading Blaster Ages 4-6";
      exe = ''R:\win95\rbjr32.exe'';
      args = [ ''R:\win95\rbjr.bap'' ];
    };
    # Says "Please set your monitor to 256 colors" first. Press OK; it runs fine.
    # This is the disc's Windows 95 version, patched to see 128 MB of memory: it
    # overflows on a modern PC. The Windows 3.1 one runs out of memory (rev 1).
    richard-scarry = {
      name = "Richard Scarry's Best Reading Program";
      exe = ''C:\Program Files\Richard Scarry\Best Reading Program\rsread95.exe'';
      dir = "Program Files/Richard Scarry/Best Reading Program";
      rev = 2;
    };
    # A 16-bit Windows program. Wine 11.0's combined 32/64-bit build mixes up
    # its memory segments, so it could not read its maps (rev 1). Fixed upstream
    # in e1a2843c, 2026-12-14; until a release has that, use the 32-bit Wine.
    world-discovery = {
      name = "World Discovery Deluxe";
      exe = ''C:\wd\WD_DEL.EXE'';
      dir = "wd";
      wine = pkgs.wine;
      rev = 2;
    };
    # Its ACES.EXE is patched to run on more than 256 colors and to redraw the
    # whole screen when the colors change.
    jumpstart-toddlers = {
      name = "JumpStart Toddlers";
      exe = ''C:\KA\TODDLER\TODDLER.EXE'';
      dir = "KA/TODDLER";
      midi = true;
      window = true;
    };
    # The burned disc was named "Music_Ace"; the program wants "Music Ace", so
    # that is the name in the archived copy's .windows-label.
    music-ace = {
      name = "Music Ace";
      exe = ''C:\Program Files (x86)\Harmonic Vision\Music Ace\MusicAce.exe'';
      dir = "Program Files (x86)/Harmonic Vision/Music Ace";
      midi = true;
      # Without its own window it hangs on its logo when the PC is slow to start
      # it, such as the first time after a reboot.
      window = true;
    };
    # Seven PDF workbooks; just opens the folder.
    getty-dubay = { name = "Getty-Dubay Handwriting Books"; folder = true; };
  };

  launcher = id: t: pkgs.writeShellApplication {
    name = "kids-${id}";
    runtimeInputs = [ (t.wine or wine) pkgs.coreutils pkgs.gnugrep pkgs.zenity pkgs.xdg-utils ]
      ++ lib.optional (t.midi or false) pkgs.fluidsynth;
    text = ''
      data=${dataDir}/${id}
      if [ ! -d "$data" ]; then
        zenity --error --text=${lib.escapeShellArg "${t.name} has not been copied to this computer yet."} || true
        exit 1
      fi
    '' + (if t.folder or false then ''
      exec xdg-open "$data"
    '' else ''
      export WINEPREFIX="$HOME/.local/share/kids-programs/${id}${lib.optionalString (t ? rev) "-${toString t.rev}"}"
      export WINEDEBUG=-all WINEDLLOVERRIDES="mscoree,mshtml=;winemenubuilder.exe=d"
      if [ ! -d "$WINEPREFIX" ]; then
        mkdir -p "$(dirname "$WINEPREFIX")"
        new=$(mktemp -d "$WINEPREFIX.XXXXXX")
        cp -r --no-preserve=mode,ownership "$data/prefix/." "$new/" &
        copy=$!
        while kill -0 "$copy" 2>/dev/null; do echo; sleep 0.5; done |
          zenity --progress --pulsate --auto-close --no-cancel \
            --text=${lib.escapeShellArg "Getting ${t.name} ready (first time only)..."} || true
        wait "$copy"
        mkdir -p "$new/dosdevices"
        ln -s ../drive_c "$new/dosdevices/c:"
        mv "$new" "$WINEPREFIX"
      fi
      ln -sfn "$data/cd" "$WINEPREFIX/dosdevices/r:"
      cd "$WINEPREFIX/drive_c/"${lib.escapeShellArg (t.dir or "")}
    '' + lib.optionalString (t.midi or false) ''
      fluidsynth -is -a pulseaudio -m alsa_seq -g 0.8 \
        ${pkgs.soundfont-fluid}/share/soundfonts/FluidR3_GM2-2.sf2 >/dev/null 2>&1 &
      synth=$!
      trap 'kill "$synth" 2>/dev/null || true' EXIT
      # Loading its instruments can take 10 s after a reboot. A program that starts
      # before that does not find the synthesizer and stays silent.
      for _ in {1..60}; do
        grep -qF "FLUID Synth ($synth)" /proc/asound/seq/clients && break
        sleep 0.5
      done
    '' + ''
      ${lib.optionalString (!(t.midi or false)) "exec "}wine ${lib.optionalString (t.window or false) "explorer /desktop=kids,640x480 "}${lib.escapeShellArgs ([ t.exe ] ++ (t.args or [ ]))}
    '');
  };

  package = id:
    let
      t = titles.${id};
      run = launcher id t;
    in
    pkgs.symlinkJoin {
      name = "kids-${id}";
      paths = [
        run
        (pkgs.makeDesktopItem {
          name = "kids-${id}";
          desktopName = t.name;
          exec = "${run}/bin/kids-${id}";
          icon = if t.folder or false then "folder-documents" else "${dataDir}/${id}/icon.png";
          categories = [ "Education" ];
        })
      ];
    };
in
{
  options.services.kids-programs.titles = lib.mkOption {
    type = lib.types.listOf (lib.types.enum (lib.attrNames titles));
    default = [ ];
    description = "Which of the kids' learning programs to offer in the app menu.";
  };

  config = lib.mkIf (cfg.titles != [ ]) {
    environment.systemPackages = map package cfg.titles;
    # Filled by the agent from gromit's archive.
    systemd.tmpfiles.rules = [ "d ${dataDir} 0755 claude users -" ];
  };
}
