# VM test for modules/services/postgresql-major-upgrade.nix.
#
# Boots PostgreSQL 14 with gromit's Immich extension set (vectorchord +
# pgvector, vchord preloaded), writes data plus a vchord index, then switches
# to a configuration on PostgreSQL 17 the way comin does
# (switch-to-configuration), and checks that the data, the extension and the
# index survived, the old cluster is untouched, and the upgrade does not run
# a second time.
#
# Run:  nix build --impure --expr '(builtins.getFlake (toString ./.)).inputs.nixpkgs.legacyPackages.x86_64-linux.testers.runNixOSTest ./tests/postgresql-major-upgrade.nix' -L
{ lib, ... }:
let
  common = { pkgs, ... }: {
    services.postgresql = {
      enable = true;
      extensions = ps: [ ps.pgvector ps.vectorchord ];
      settings.shared_preload_libraries = "vchord.so";
      settings.search_path = ''"$user", public, vectors'';
    };
  };
in
{
  name = "postgresql-major-upgrade";
  nodes.machine = { pkgs, ... }: {
    imports = [ common ../modules/services/postgresql-major-upgrade.nix ];
    system.stateVersion = "22.11"; # gromit's: defaults the package to postgresql_14
    services.postgresql.package = pkgs.postgresql_14;
    specialisation.pg17.configuration = {
      services.postgresql.package = lib.mkForce pkgs.postgresql_17;
    };
  };

  testScript = { nodes, ... }: ''
    def sql(q, db="app"):
        return machine.succeed(f"sudo -u postgres psql -d {db} -XAtq -c \"{q}\"").strip()

    machine.wait_for_unit("postgresql.service")
    assert sql("SHOW server_version_num", "postgres").startswith("14"), "expected 14 first"
    machine.succeed("sudo -u postgres createdb app")
    sql("CREATE EXTENSION vchord CASCADE")
    sql("CREATE TABLE items (id int PRIMARY KEY, v vector(3))")
    sql("INSERT INTO items SELECT g, ARRAY[random(), random(), random()]::vector FROM generate_series(1, 5000) g")
    sql("CREATE INDEX items_v ON items USING vchordrq (v vector_l2_ops)")
    machine.succeed("sudo -u postgres createdb otherdb")

    machine.succeed("/run/current-system/specialisation/pg17/bin/switch-to-configuration test >&2")
    machine.wait_for_unit("postgresql.service")
    machine.succeed("systemctl is-active postgresql-major-upgrade.service")
    print(machine.succeed("journalctl -u postgresql-major-upgrade --no-pager"))

    assert sql("SHOW server_version_num", "postgres").startswith("17"), "not on 17 after switch"
    assert sql("SELECT count(*) FROM items") == "5000", "rows lost"
    assert sql("SELECT extname FROM pg_extension WHERE extname = 'vchord'") == "vchord"
    assert "otherdb" in sql("SELECT string_agg(datname, ',') FROM pg_database", "postgres")
    sql("SET enable_seqscan = off; SELECT id FROM items ORDER BY v <-> '[0.5,0.5,0.5]' LIMIT 3")
    plan = sql("SET enable_seqscan = off; EXPLAIN SELECT id FROM items ORDER BY v <-> '[0.5,0.5,0.5]' LIMIT 3")
    assert "items_v" in plan, f"vchord index not used: {plan}"

    machine.succeed("test -f /var/lib/postgresql/14/PG_VERSION")
    machine.fail("test -e /var/lib/postgresql/14/postmaster.pid")
    machine.wait_until_succeeds("! test -e /var/lib/postgresql/17/.upgraded-from-14", timeout=120)
    machine.succeed("journalctl -u postgresql-major-upgrade-analyze --no-pager | grep -q 'Generating default (full) optimizer statistics'")

    # Runs once: a restart must not touch the new cluster.
    machine.succeed("systemctl stop postgresql postgresql-major-upgrade")
    machine.succeed("systemctl start postgresql")
    machine.wait_for_unit("postgresql.service")
    assert sql("SELECT count(*) FROM items") == "5000"
    machine.succeed("journalctl -u postgresql-major-upgrade --no-pager | grep -q 'unmet condition'")
  '';
}
