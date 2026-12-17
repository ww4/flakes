# drive-standby: park ONE idle pool or backup drive now, so the network-closet
# clamp (Refoss C1) shows what that drive draws spinning (Chris, 2026-12-15:
# "power each one down in turn and measure the savings ... only if they are
# not being used for streaming").
#
# Closed vocabulary, like smart-dump and netdiag-priv: the only argument is a
# drive's /dev/disk/by-id name, and it must be on the list below (the six
# fusion members and the four backup drives). The SSD and the boot NVMe are
# not on it. Before parking, it samples the drive's block I/O for 60 s and
# refuses if there was ANY: a stream, a seed, a sync or a scan all read
# steadily, so "no I/O for a minute" is the "not in use" test. A parked drive
# spins back up by itself on the next access (a few seconds' delay for that
# one read), so nothing is left down.
#
# Spin-down uses hd-idle's one-shot mode (`-t`), the same SCSI STOP the
# drive-spindown service already sends the backup drives every day.
{ pkgs, ... }:

let
  allowed = [
    # fusion pool (/mnt/primary/D1-D6)
    "usb-Seagate_Expansion_Desk_NA8FLKVA-0:0"            # D1
    "usb-WD_Elements_25A3_4A454B4237364B5A-0:0"          # D2 (WD100EMAZ)
    "ata-Hitachi_HUA723030ALA640_MK0331YHGUS12A"         # D3
    "ata-Hitachi_HUA723030ALA640_MK0371YVHESMXA"         # D4
    "ata-Hitachi_HUA723030ALA640_MK0371YVHN3KWA"         # D5
    "ata-WDC_WD40EZRX-22SPEB0_WD-WCC4E0HAKTH3"           # D6
    # backup pool (/mnt/backup/D1-D4), also on drive-spindown's list
    "usb-WD_Elements_25A3_575832324439303132343737-0:0"
    "usb-WD_Elements_25A3_57583532444330364C304B32-0:0"
    "usb-WD_Elements_25A3_575835314438394844563632-0:0"
    "usb-WD_Elements_25A3_575832324443303254584B36-0:0"
  ];

  driveStandby = pkgs.writeShellApplication {
    name = "drive-standby";
    runtimeInputs = [ pkgs.coreutils pkgs.hd-idle pkgs.util-linux ];
    text = ''
      if [ "$(id -u)" != 0 ]; then
        echo "drive-standby: run it with sudo" >&2; exit 1
      fi
      if [ $# -ne 1 ]; then
        echo "usage: drive-standby <by-id name>   (one of:)" >&2
        printf '  %s\n' ${toString allowed} >&2
        exit 2
      fi
      id=$1
      ok=0
      for a in ${toString allowed}; do [ "$a" = "$id" ] && ok=1; done
      if [ "$ok" != 1 ]; then
        echo "drive-standby: $id is not on the allowed list" >&2; exit 2
      fi
      dev=$(readlink -f "/dev/disk/by-id/$id")
      name=''${dev#/dev/}
      stat=/sys/block/$name/stat
      [ -r "$stat" ] || { echo "drive-standby: $id is not present" >&2; exit 3; }

      io() { read -r r _ _ _ w _ < "$stat"; echo "$((r + w))"; }
      before=$(io)
      sleep 60
      after=$(io)
      if [ "$before" != "$after" ]; then
        echo "drive-standby: $id ($name) had $((after - before)) I/O requests in the last 60 s: in use, not parking it" >&2
        exit 4
      fi
      logger -t drive-standby "parking $id ($name) for a power measurement"
      # hd-idle -t opens its argument as a path: a bare "sdk" fails with
      # "open sdk: no such file or directory" (2026-12-15, D2 and D6).
      hd-idle -t "$dev"
      echo "parked $id ($name) at $(date '+%H:%M:%S')"
    '';
  };

  # pool-readers: WHO keeps the pool drives awake (Chris, 2026-12-16: quiet
  # gromit overnight). Every pool read goes through the mergerfs daemon, so
  # cgroup I/O stats only ever name `mnt-fusion.mount`; this watches file
  # events system-wide for a bounded time (fatrace, fanotify) and counts them
  # by process and pool path. Read-only, closed vocabulary: the only argument
  # is how many seconds to watch (10-300, default 60). Paths are cut to their
  # top two directories, so it reports "jellyfin /mnt/fusion/TV Shows", not
  # every file name.
  poolReaders = pkgs.writeShellApplication {
    name = "pool-readers";
    runtimeInputs = [ pkgs.coreutils pkgs.fatrace pkgs.gawk ];
    text = ''
      if [ "$(id -u)" != 0 ]; then
        echo "pool-readers: run it with sudo" >&2; exit 1
      fi
      secs=''${1:-60}
      case "$secs" in
        ""|*[!0-9]*) echo "usage: pool-readers [seconds 10-300]" >&2; exit 2 ;;
      esac
      if [ "$secs" -lt 10 ] || [ "$secs" -gt 300 ]; then
        echo "usage: pool-readers [seconds 10-300]" >&2; exit 2
      fi
      echo "watching pool file access for $secs s ..." >&2
      fatrace -s "$secs" -f RWO 2>/dev/null \
        | awk '{
            split($0, a, ": "); proc = a[1]; sub(/\([0-9]+\)$/, "", proc)
            path = substr($0, index($0, "/"))
            if (path !~ /^\/(mnt\/(fusion|primary|backup)|data)\//) next
            # Down to the title (/mnt/primary/D3/arr/downloads/<torrent>), never the
            # file. First run (12-16) showed only the mergerfs daemon at
            # drive level: FUSE callers are invisible to fanotify, so the
            # DIRECTORY is the only clue to which app is reading.
            n = split(path, p, "/"); k = (n - 1 < 7 ? n - 1 : 7); top = ""
            for (i = 2; i <= k; i++) top = top "/" p[i]
            ev = substr(a[2], 1, index(a[2], " ") - 1)
            c[proc "\t" ev "\t" top]++
          }
          END { for (k in c) printf "%7d  %s\n", c[k], k }' \
        | sort -rn | awk 'NR <= 40'
    '';
  };
in
{
  environment.systemPackages = [ driveStandby poolReaders ];
}
