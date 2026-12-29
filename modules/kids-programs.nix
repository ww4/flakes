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
    richard-scarry = {
      name = "Richard Scarry's Best Reading Program";
      exe = ''C:\RScarry\Reading\rsread31.exe'';
      dir = "RScarry/Reading";
    };
    world-discovery = { name = "World Discovery Deluxe"; exe = ''C:\wd\WD_DEL.EXE''; dir = "wd"; };
    # Seven PDF workbooks; just opens the folder.
    getty-dubay = { name = "Getty-Dubay Handwriting Books"; folder = true; };
  };

  launcher = id: t: pkgs.writeShellApplication {
    name = "kids-${id}";
    runtimeInputs = [ wine pkgs.coreutils pkgs.zenity pkgs.xdg-utils ];
    text = ''
      data=${dataDir}/${id}
      if [ ! -d "$data" ]; then
        zenity --error --text=${lib.escapeShellArg "${t.name} has not been copied to this computer yet."} || true
        exit 1
      fi
    '' + (if t.folder or false then ''
      exec xdg-open "$data"
    '' else ''
      export WINEPREFIX="$HOME/.local/share/kids-programs/${id}"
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
      exec wine ${lib.optionalString (t.window or false) "explorer /desktop=kids,640x480 "}${lib.escapeShellArgs ([ t.exe ] ++ (t.args or [ ]))}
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
