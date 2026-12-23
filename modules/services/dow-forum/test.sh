#!/usr/bin/env bash
# Runs remote.sh against stub docker/launcher/curl in a temp dir. No network, no root.
# usage: test.sh path/to/remote.sh
set -uo pipefail
remote=$(readlink -f "$1"); fails=0; tag=$(date +%Y%m%d)
case_() { # name, FAIL mode, subcommand
  T=$(mktemp -d); export T FAIL="$2" DOW_ROOT="$T/d" DOW_STATE="$T/state"
  S="$T/d/shared/standalone"; mkdir -p "$S/postgres_data" "$S/postgres_data_old" "$S/postgres_data_pre_20200101" "$S/keepme" "$T/bin" "$T/state"
  echo 18 > "$S/postgres_data/PG_VERSION"; echo original > "$S/postgres_data/data"; : > "$T/calls"
  cat > "$T/bin/docker" <<'D'
#!/usr/bin/env bash
echo "docker $*" >> "$T/calls"
case "$*" in
  *"discourse backup"*) [ "$FAIL" = backup ] && exit 1; [ "$FAIL" = nobackup ] || touch "$T/made" ;;
  *"files.map"*) echo a.sql.gz; [ -e "$T/made" ] && echo b.sql.gz; true ;;
  *".source"*) echo http://x/b.sql.gz ;;
  "stop -t 600 app") rm -f "$T/up" ;;
  "start app") touch "$T/up" ;;
esac
D
  cat > "$T/bin/curl" <<'D'
#!/usr/bin/env bash
case "$*" in
  *srv/status*) [ -e "$T/up" ] && printf 200 || printf 502 ;;
  *) if [ "$FAIL" = truncated ]; then printf 'COPY public.posts (id) FROM stdin;\n1\n'
     else printf 'COPY public.posts (id) FROM stdin;\n1\n\\.\n-- PostgreSQL database dump complete\n'; fi | gzip ;;
esac
D
  cat > "$T/bin/df" <<'D'
#!/usr/bin/env bash
echo Avail; [ "$FAIL" = disk ] && echo 5G || echo 40G
D
  printf '#!/usr/bin/env bash\nexit 0\n' > "$T/bin/sleep"
  cat > "$DOW_ROOT/launcher" <<'D'
#!/usr/bin/env bash
echo "launcher $*" >> "$T/calls"; echo "+ docker run -e X_S3_SECRET_KEY=hunter2 -e LANG=C"
case "$1" in
  rebuild) echo migrated > "$DOW_ROOT/shared/standalone/postgres_data/data"; [ "$FAIL" = rebuild ] && exit 1; [ "$FAIL" = unhealthy ] || touch "$T/up" ;;
  start) touch "$T/up" ;;
esac
exit 0
D
  sed -i "1s|.*|#!$BASH|" "$T/bin/"* "$DOW_ROOT/launcher"   # no /usr/bin/env in the Nix sandbox
  chmod +x "$T/bin/"* "$DOW_ROOT/launcher"; touch "$T/up"
  [ "$2" = down ] && rm "$T/up"
  out=$(PATH="$T/bin:$PATH" bash "$remote" "$3" 2>&1); rc=$?; name="$1"
}
ok() { if eval "$2"; then echo "ok   $name: $1"; else echo "FAIL $name: $1"; echo "$out" | sed 's/^/     /'; fails=$((fails+1)); fi; }
live() { cat "$S/postgres_data/data"; }

case_ success none run
ok "exits 0" '[ $rc = 0 ]'; ok "migrated db live" '[ "$(live)" = migrated ]'
ok "restore copy is the original" '[ "$(cat "$S/postgres_data_pre_$tag/data")" = original ]'
ok "old copies deleted" '[ ! -e "$S/postgres_data_old" ] && [ ! -e "$S/postgres_data_pre_20200101" ]'
ok "nothing else deleted" '[ -d "$S/keepme" ]'; ok "secrets redacted" '! grep -q hunter2 <<<"$out"'
for f in backup nobackup truncated down; do
  case_ "$f" "$f" run
  ok "stops" '[ $rc != 0 ]'; ok "deletes nothing" '[ -d "$S/postgres_data_old" ] && [ -d "$S/postgres_data_pre_20200101" ]'
  ok "forum never stopped" '! grep -q "docker stop" "$T/calls"'
  case $f in down) w="not healthy to begin with" ;; *) w="STOPPED: backup failed" ;; esac
  ok "for the right reason" 'grep -q "$w" <<<"$out"'
done
case_ disk disk run
ok "for the right reason" 'grep -q "GB free, need" <<<"$out"'
ok "stops" '[ $rc != 0 ]'; ok "forum never stopped" '! grep -q "docker stop" "$T/calls"'
for f in rebuild unhealthy; do
  case_ "$f" "$f" run
  ok "reports failure" '[ $rc != 0 ]'; ok "original db live again" '[ "$(live)" = original ]'
  ok "says it rolled back" 'grep -q "ROLLED BACK" <<<"$out"'
  ok "old image started" 'grep -q "launcher start app --run-image local_discourse/app:pre-$tag" "$T/calls"'
  ok "forum up" '[ -e "$T/up" ]'; ok "failed db kept" '[ "$(cat "$S/postgres_data_failed_$tag/data")" = migrated ]'
done
[ $fails = 0 ] && echo "ALL PASSED"; exit $((fails>0))
