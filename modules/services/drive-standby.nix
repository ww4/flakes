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
in
{
  environment.systemPackages = [ driveStandby ];
}
