# One-shot PostgreSQL major-version upgrade, run by systemd at deploy time.
#
# NixOS keeps each major's cluster in /var/lib/postgresql/<major>, and an
# upgrade is a manual step (nixpkgs manual, "Upgrading"). This module makes the
# manual step a unit: when services.postgresql.package moves to a new major and
# the new data dir does not exist yet, `postgresql-major-upgrade` runs
# pg_upgrade from the old cluster BEFORE postgresql.service starts.
#
# Properties that matter:
#  - COPY mode (no --link): the old cluster is left untouched. Rollback =
#    revert the package change; postgresql comes back on the old data dir.
#    Anything written after the upgrade is lost on rollback.
#  - Runs once: skipped when <new>/PG_VERSION already exists, and when the old
#    cluster does not exist (fresh installs).
#  - The new cluster is initdb'd with the OLD cluster's encoding/locale, read
#    from the old cluster itself, so pg_upgrade's compatibility check passes.
#  - Extensions: the old binaries are built with the SAME extension set as the
#    new ones (services.postgresql.extensions), so vectorchord/pgvector for
#    Immich load on both sides. shared_preload_libraries is passed to both.
#  - Afterwards, postgresql-major-upgrade-analyze runs vacuumdb
#    --analyze-in-stages once (pg_upgrade does not carry planner statistics).
#
# Remove the old dir by hand once the new cluster has proven itself:
#   /var/lib/postgresql/<oldMajor>
{ config, lib, pkgs, ... }:

let
  cfg = config.services.postgresql;
  oldMajor = "14";
  oldPackage = pkgs."postgresql_${oldMajor}".withPackages cfg.extensions;
  newPackage = cfg.finalPackage;
  newMajor = newPackage.psqlSchema;
  oldData = "/var/lib/postgresql/${oldMajor}";
  newData = cfg.dataDir;
  preload = cfg.settings.shared_preload_libraries or "";
  preloadOpt = lib.optionalString (preload != "") "-c shared_preload_libraries=${preload}";
  marker = "${newData}/.upgraded-from-${oldMajor}";
in
lib.mkIf (cfg.enable && newMajor != oldMajor) {
  systemd.services.postgresql-major-upgrade = {
    description = "Upgrade PostgreSQL cluster ${oldMajor} -> ${newMajor} (pg_upgrade, copy mode)";
    requiredBy = [ "postgresql.service" ];
    before = [ "postgresql.service" ];
    unitConfig = {
      ConditionPathExists = [ "${oldData}/PG_VERSION" "!${newData}/PG_VERSION" ];
      RequiresMountsFor = [ "/var/lib/postgresql" ];
    };
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      User = "postgres";
      Group = "postgres";
      StateDirectory = "postgresql";
      StateDirectoryMode = "0750";
      WorkingDirectory = "/var/lib/postgresql";
      TimeoutStartSec = "2h";
    };
    path = [ pkgs.coreutils ];
    script = ''
      set -euo pipefail
      OLDBIN=${oldPackage}/bin
      NEWBIN=${newPackage}/bin
      sock=$(mktemp -d /tmp/pg-upgrade-sock.XXXXXX)
      trap 'rm -rf "$sock"' EXIT

      echo "pg_upgrade ${oldMajor} -> ${newMajor}: reading old cluster's encoding/locale"
      if [ -e ${oldData}/postmaster.pid ]; then
        echo "old cluster has a postmaster.pid: refusing (is postgresql ${oldMajor} still running?)" >&2
        exit 1
      fi
      "$OLDBIN/pg_ctl" -D ${oldData} -w -l "$sock/old.log" \
        -o "-c listen_addresses= -c unix_socket_directories=$sock ${preloadOpt}" start
      read -r enc collate ctype < <("$OLDBIN/psql" -h "$sock" -d template1 -XAtq -F ' ' -c \
        "SELECT pg_encoding_to_char(encoding), datcollate, datctype FROM pg_database WHERE datname = 'template1'")
      "$OLDBIN/pg_ctl" -D ${oldData} -w -m fast stop
      echo "old cluster: encoding=$enc lc_collate=$collate lc_ctype=$ctype"

      # Build into a temp dir and move it into place only on success: a
      # half-built cluster at ${newData} would let postgresql.service start on
      # an EMPTY database (and nextcloud-setup would happily install fresh).
      tmp=${newData}.upgrading
      rm -rf "$tmp"
      install -d -m 0700 "$tmp"
      "$NEWBIN/initdb" -D "$tmp" -U postgres --encoding="$enc" --lc-collate="$collate" --lc-ctype="$ctype" \
        ${lib.escapeShellArgs cfg.initdbArgs}

      cd "$tmp"
      common=(
        --old-datadir ${oldData} --new-datadir "$tmp"
        --old-bindir "$OLDBIN" --new-bindir "$NEWBIN"
        --socketdir "$sock" --username postgres --jobs "$(nproc)"
        --old-options "${preloadOpt}" --new-options "${preloadOpt}"
      )
      "$NEWBIN/pg_upgrade" "''${common[@]}" --check
      "$NEWBIN/pg_upgrade" "''${common[@]}"
      cd /var/lib/postgresql
      date -Is > "$tmp/.upgraded-from-${oldMajor}"
      mv "$tmp" ${newData}
      echo "pg_upgrade ${oldMajor} -> ${newMajor} done; old cluster left intact at ${oldData}"
    '';
  };

  systemd.services.postgresql-major-upgrade-analyze = {
    description = "Rebuild planner statistics after the PostgreSQL ${newMajor} upgrade";
    after = [ "postgresql.service" ];
    requires = [ "postgresql.service" ];
    # Wanted by postgresql, not multi-user: switch-to-configuration does not
    # start a NEW unit hanging off multi-user.target (VM test showed it), but
    # it does start postgresql, which pulls this in.
    wantedBy = [ "postgresql.service" ];
    unitConfig.ConditionPathExists = marker;
    serviceConfig = {
      Type = "oneshot";
      User = "postgres";
      Group = "postgres";
    };
    script = ''
      set -euo pipefail
      ${newPackage}/bin/vacuumdb --all --analyze-in-stages
      rm -f ${marker}
    '';
  };
}
