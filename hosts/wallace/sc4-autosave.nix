# Autosave for SimCity 4 (Steam 24780), which has none of its own.
#
# On 2026-12-25 the game quit after 78 minutes and Chris lost the whole city.
# This is 0xC0000054's sc4-auto-save plugin (MIT), a DLL the game loads from the
# Plugins folder in its install directory. It was written for Windows; here it
# runs under Proton, whose Wine supplies the C++ runtime it needs.
#
# It is copied in each time Steam starts, so it survives the game being
# reinstalled, moved to another library, or verified by Steam. When Steam
# stops, the plugin's log goes to the journal: the only way to see from outside
# chris's home whether it really saved (`journalctl -u sc4-autosave`).
#
# To turn it off, remove the import AND delete SC4AutoSave.* from Plugins.
{ pkgs, ... }:

let
  minutes = 10;

  plugin = pkgs.fetchzip {
    url = "https://github.com/0xC0000054/sc4-auto-save/releases/download/v1.2.0/SC4AutoSave.zip";
    hash = "sha256-nQPUrIieQGiNyuSzRgCrxR6T4qYYofT3AWMlK2obapM=";
    stripRoot = false;
  };

  ini = pkgs.writeText "SC4AutoSave.ini" ''
    [Admin]
    Enabled=true
    [AutoSave]
    IntervalInMinutes=${toString minutes}
    ; Same as Ctrl+Alt+S: skips redrawing the region thumbnail.
    FastSave=true
    ; Time spent paused does not count, and it never saves while paused.
    IgnoreTimePaused=true
    LogSaveEvents=true
  '';

  script = pkgs.writeShellApplication {
    name = "sc4-autosave";
    runtimeInputs = [ pkgs.coreutils pkgs.findutils pkgs.gnused ];
    text = ''
      steam="$HOME/.local/share/Steam/steamapps"

      # The game's Plugins folder, in whichever Steam library holds it.
      plugins() {
        local lib acf dir found
        {
          echo "$HOME/.local/share/Steam"
          [ ! -r "$steam/libraryfolders.vdf" ] \
            || sed -n 's/^[[:space:]]*"path"[[:space:]]*"\(.*\)"[[:space:]]*$/\1/p' "$steam/libraryfolders.vdf"
        } | while IFS= read -r lib; do
          acf="$lib/steamapps/appmanifest_24780.acf"
          [ -r "$acf" ] || continue
          dir=$(sed -n 's/^[[:space:]]*"installdir"[[:space:]]*"\(.*\)"[[:space:]]*$/\1/p' "$acf")
          dir="$lib/steamapps/common/$dir"
          [ -d "$dir" ] || continue
          # Windows does not care about case; this file system does.
          found=$(find "$dir" -maxdepth 1 -type d -iname plugins -print -quit)
          echo "''${found:-$dir/Plugins}"
          break
        done
      }

      p=$(plugins)
      if [ -z "$p" ]; then
        echo "SimCity 4 is not installed; nothing to do"
        exit 0
      fi

      case "''${1:-}" in
        install)
          mkdir -p "$p"
          install -m 0644 ${plugin}/SC4AutoSave.dll "$p/SC4AutoSave.dll"
          install -m 0644 ${ini} "$p/SC4AutoSave.ini"
          echo "installed in $p, saving every ${toString minutes} minutes"
          ;;
        log)
          if [ -r "$p/SC4AutoSave.log" ]; then
            echo "plugin log from $(date -r "$p/SC4AutoSave.log" '+%F %T'):"
            tail -n 40 "$p/SC4AutoSave.log"
          else
            echo "the plugin has written no log: the game has not loaded it"
          fi
          ;;
        *) echo "usage: sc4-autosave install|log" >&2; exit 2 ;;
      esac
    '';
  };
in
{
  systemd.services.sc4-autosave = {
    description = "SimCity 4 autosave plugin";
    # Only `wanted` by Steam's session: a failure here must not stop Steam.
    wantedBy = [ "greetd.service" ];
    partOf = [ "greetd.service" ];
    before = [ "greetd.service" ];
    # Not while someone is playing.
    restartIfChanged = false;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      User = "chris";
      ExecStart = "${script}/bin/sc4-autosave install";
      ExecStop = "${script}/bin/sc4-autosave log";
    };
  };
}
