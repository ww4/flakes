#!/usr/bin/env bash
# Runs as root ON THE DROPLET. Sent there from the Nix store on every call, so
# the reviewed copy in this repo is the only one that ever executes.
# usage: remote.sh status | log | start | run | rollback
set -Eeuo pipefail

D="${DOW_ROOT:-/var/discourse}"          # overridden only by test.sh
S="$D/shared/standalone"
STATE="${DOW_STATE:-/var/lib/dow-forum}"
LOG="$STATE/upgrade.log"
SELF="$STATE/remote.sh"
UNIT=dow-forum-upgrade
NEED_GB=16                               # 8 GB cold copy + new image + headroom

say() { echo "[$(date '+%F %T %Z')] $*"; }
# The launcher echoes every environment variable, passwords included.
redact() { sed -uE 's/(-e [A-Z0-9_]*(KEY|PASSWORD|SECRET|TOKEN)[A-Z0-9_]*=)[^ ]+/\1<redacted>/g'; }
free_gb() { df --output=avail -BG "$S" | tail -1 | tr -dc 0-9; }
http() { curl -s -m 10 -o /dev/null -w '%{http_code}' -H 'Host: forum.driveonwood.com' -H 'X-Forwarded-Proto: https' http://127.0.0.1/srv/status || true; }
healthy() { local _; for _ in $(seq 1 "${1:-60}"); do [ "$(http)" = 200 ] && return 0; sleep 5; done; return 1; }
rails_r() { docker exec app bash -c 'cd /var/www/discourse && RAILS_ENV=production exec runuser -u discourse -- bundle exec rails r "$1"' _ "$1"; }
backups() { rails_r 'puts BackupRestore::BackupStore.create.files.map(&:filename)' | sort; }

# Every database copy this command may delete, by exact name. Never postgres_data.
old_copies() {
  local p
  for p in "$S"/postgres_data_pre_[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9] \
           "$S"/postgres_data_failed_[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9] \
           "$S"/postgres_data_old; do       # _old: PostgreSQL 15 leftover, September 2026
    if [ -d "$p" ] && [ ! -L "$p" ]; then echo "$p"; fi
  done
}

take_backup() {   # fresh backup, then stream it back from storage and read it to the end
  local before after new url
  before=$(backups) || return 1
  # Explicit "|| return 1" throughout: bash switches errexit OFF inside any
  # function called as `f || ...`, so a bare failing line would be ignored.
  docker exec app discourse backup --sql-only > "$STATE/backup.log" 2>&1 || return 1
  after=$(backups) || return 1
  new=$(comm -13 <(echo "$before") <(echo "$after") | tail -1)
  [[ "$new" =~ ^[A-Za-z0-9._-]+\.sql\.gz$ ]] || { say "no new .sql.gz backup appeared in storage"; return 1; }
  url=$(rails_r "puts BackupRestore::BackupStore.create.file('$new', include_download_source: true).source" | tail -1) || return 1
  curl -fsS "$url" | gunzip -c | awk '/^COPY public\.posts /{c=1;next} c&&/^\\\.$/{c=0} c{n++} /PostgreSQL database dump complete/{ok=1} END{exit !(ok && n>0)}' || return 1
  say "backup $new verified"
}

rollback() {      # $1 = tag. Old image AND the database as it was before the upgrade.
  local tag="$1" snap="$S/postgres_data_pre_$1" img="local_discourse/app:pre-$1"
  [ -f "$snap/PG_VERSION" ] || { say "no restore copy for $tag"; return 1; }
  docker image inspect "$img" >/dev/null || return 1
  [ ! -e "$S/postgres_data_failed_$tag" ] || { say "$tag was already rolled back once"; return 1; }
  cd "$D" || return 1
  docker stop -t 600 app || true
  mv "$S/postgres_data" "$S/postgres_data_failed_$tag" || return 1
  mv "$snap" "$S/postgres_data" || return 1
  if docker container inspect app >/dev/null 2>&1; then
    docker update --restart=no app >/dev/null || return 1
    docker rename app "app-failed-$tag" || return 1
  fi
  ./launcher start app --run-image "$img" 2>&1 | redact || { say "ROLLBACK FAILED - THE FORUM IS DOWN"; return 1; }
  healthy || { say "ROLLBACK NOT HEALTHY - THE FORUM IS DOWN"; return 1; }
  say "ROLLED BACK to the version before $tag"
}

run() {
  local tag img snap p
  tag=$(date +%Y%m%d); img="local_discourse/app:pre-$tag"; snap="$S/postgres_data_pre_$tag"
  say "START $tag"
  healthy 3 || { say "STOPPED: the forum is not healthy to begin with"; return 1; }
  if [ -e "$snap" ] || [ -e "$S/postgres_data_failed_$tag" ]; then say "STOPPED: already ran today"; return 1; fi
  take_backup || { say "STOPPED: backup failed; nothing changed"; return 1; }
  # Only now, with the forum up and a verified backup off the server.
  while read -r p; do
    [ -n "$p" ] || continue
    say "deleting old database copy $p"; rm -rf --one-file-system -- "$p"
  done < <(old_copies)
  [ "$(free_gb)" -ge "$NEED_GB" ] || { say "STOPPED: $(free_gb) GB free, need $NEED_GB; forum untouched"; return 1; }
  docker tag local_discourse/app:latest "$img"

  cd "$D"
  say "forum going down"
  docker stop -t 600 app
  if [ -e "$S/postgres_data/postmaster.pid" ] || ! cp -a "$S/postgres_data" "$snap"; then
    say "STOPPED: could not copy the database; restarting the old version"
    [ ! -e "$snap" ] || mv "$snap" "$S/postgres_data_failed_$tag"   # partial copy, never restorable
    docker start app; healthy || say "THE FORUM IS DOWN"
    return 1
  fi
  if ./launcher rebuild app 2>&1 | redact && healthy; then
    say "UPGRADED"
  else
    say "rebuild failed or unhealthy; rolling back"
    rollback "$tag" || return 1
    return 1
  fi
}

case "${1:-}" in
  status)
    echo "http: $(http)"; echo "free: $(free_gb) GB"
    echo "upgrade job: $(systemctl is-active $UNIT 2>/dev/null || true)"
    docker ps --format '{{.Names}} {{.Image}} {{.Status}}'
    echo "old database copies:"; old_copies
    ;;
  log) tail -n 60 "$LOG" ;;
  start)    # detached, so a dropped SSH session cannot stop it halfway
    if systemctl is-active -q $UNIT; then echo "already running"; exit 1; fi
    systemctl reset-failed $UNIT 2>/dev/null || true
    systemd-run --unit=$UNIT -p StandardOutput=append:"$LOG" -p StandardError=append:"$LOG" /bin/bash "$SELF" run
    ;;
  run)
    exec 9> "$STATE/lock"; flock -n 9 || { say "another run holds the lock"; exit 1; }
    # Called plainly, not under `||`: bash switches errexit OFF inside a guarded call.
    run
    ;;
  rollback)
    if systemctl is-active -q $UNIT; then echo "an upgrade is running"; exit 1; fi
    exec 9> "$STATE/lock"; flock -n 9 || { say "another run holds the lock"; exit 1; }
    p=$(old_copies | grep '_pre_' | sort | tail -1); [ -n "$p" ] || { say "no restore copy"; exit 1; }
    tag="${p##*_}"
    # Posts made after the upgrade are lost by going back, so only soon after it.
    [ "$(( $(date +%s) - $(date -d "$tag" +%s) ))" -lt 172800 ] || { say "copy $tag is over 2 days old; that needs Chris"; exit 1; }
    rollback "$tag" 2>&1 | tee -a "$LOG"
    ;;
  *) echo "usage: status|log|start|run|rollback" >&2; exit 2 ;;
esac
