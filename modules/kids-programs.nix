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

  titles = import ./lib/kids-titles.nix { inherit pkgs; };
  focus = import ./lib/kids-focus.nix { inherit pkgs; };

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
      cd "$WINEPREFIX/"${lib.escapeShellArg (if t ? cdDir then "dosdevices/r:/${t.cdDir}" else "drive_c/${t.dir or ""}")}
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
    '' + lib.optionalString (t ? game) ''
      ${focus} ${t.game} >/dev/null 2>&1 &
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
