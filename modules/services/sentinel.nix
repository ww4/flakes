# gromit-sentinel — Phase 1: a lightweight watchdog that detects trouble and
# notifies (NO autonomous action yet — that's Phase 2/3).
#
# Tier 1 (this module): a cheap check runs every 2 min (systemd timer). It reads
# its checks from a config file, debounces + dedups, and on a confirmed NEW
# incident gathers a bit of evidence and posts to ntfy. The hand-off point where
# Phase 2 will call `claude -p` is marked in the script.
#
# Edit `sentinelConfig` below to change what it watches — it renders to
# /etc/sentinel/config.json, which the watcher reads each run (no code change
# needed to add/remove checks, just edit the attrset + deploy).
#
# Quick test without waiting for a real failure: trigger the built-in `selftest`
# marker check —  `touch /run/sentinel/fire-test`  (as the claude user, or
# `sudo touch ...`). Within ~2 min you get a "🔍 Sentinel: selftest" ntfy, the
# marker auto-clears, and ~2 min later a "✅ resolved" — exercising the whole
# detect → debounce → notify → resolve pipeline. Nothing actually wrong.
{ config, lib, pkgs, ... }:

let
  # Helper for the backup-health check: fires (exit 0 + a message) if any key
  # backup unit's last run did not succeed.
  # Claude subscription login — warns BEFORE the refresh token dies rather than
  # after every scheduled run has started failing. The access token refreshes
  # silently on use and is never the problem; the refresh token is a hard wall,
  # and when it goes every `claude -p` unit fails at once with no fix but an
  # interactive login. Chris found out the bad way: "Its annoying to find out
  # I'm logged out because a bunch of auto-run commands start failing."
  #
  # ⚠️ Reads only the expiry timestamp — no token is printed, and no API call is
  # made, so this costs nothing and cannot itself be the thing that fails.
  # A revoked-but-unexpired token is NOT caught here; that shows up as a failed
  # unit instead, and `claude-auth` tells the two apart.
  #
  # ⚠️ EXIT-CODE POLARITY — this check shipped INVERTED and was fixed 2026-10-31.
  # A `command` check fires when the command exits with `fireOnExit`, which
  # defaults to 0, so for sentinel **exit 0 means "there is a problem"**. Every
  # other command check obeys that: backupCheck prints and exits 0, and the
  # `oom` check is a bare grep, which exits 0 on a match. This one exited 0 when
  # the login was HEALTHY and 1 once the token was nearly dead.
  #
  # The result was not a missing alert but a wrong one in both directions:
  #   healthy  -> exit 0 -> fires  -> escalates once, then latches active=True
  #   expiring -> exit 1 -> "not fired" -> the watcher's resolve path sends
  #                                        "Sentinel resolved: claude-login cleared."
  # So the notification owed to Chris when his login actually died was a green
  # resolved tick, and the one real escalation it ever sent was for a healthy
  # token. Confirmed live before this fix: refresh token healthy with 26.6 days
  # left, the check exited 0 with empty stdout, and state.json carried
  # claude-login active=True since 2026-10-28 15:38 — latched, so the `active`
  # gate below would have suppressed every later detection anyway.
  #
  # The ⚠️ note on that `active` gate cites claude-login as an example of a
  # chronic condition going quiet (11,671 consecutive, one escalation). The
  # edge-trigger problem is real, but it is NOT why this check was stuck: it was
  # firing on the healthy state, which never clears. Fixing the gate would not
  # have fixed this. No `reescalateSec` is added here — an expiring token is a
  # genuine edge (it happens once per login cycle) and the existing 7-day lead
  # is the reminder.
  claudeLoginCheck = pkgs.writeShellApplication {
    name = "sentinel-check-claude-login";
    runtimeInputs = [ pkgs.python3 ];
    text = ''
      # exit 0 = FIRE (sentinel's command-check convention), exit 1 = all clear.
      cred=/home/claude/.claude/.credentials.json
      if [ ! -r "$cred" ]; then
        echo "claude login: no readable credentials at $cred — every scheduled claude -p run will fail. Run 'claude' interactively on gromit."
        exit 0
      fi
      # Epoch MILLISECONDS. Read as seconds this dates to 1970 and cries wolf
      # permanently, which is worse than having no check.
      python3 - "$cred" <<'EOF'
import json, sys, time
d = json.load(open(sys.argv[1]))["claudeAiOauth"]
days = (d["refreshTokenExpiresAt"] / 1000 - time.time()) / 86400
when = time.strftime("%Y-%m-%d %H:%M", time.localtime(d["refreshTokenExpiresAt"] / 1000))
if days <= 0:
    # Already gone. "expires in -5.0 days" is a confusing thing to read at 7am,
    # and this is the case that matters most: every claude -p unit is ALREADY
    # soft-failing (exits 0, prints the auth error to stdout) — see
    # modules/agent/claude-run-pkg.nix.
    print("claude login: refresh token EXPIRED %.1f days ago (%s). Every scheduled claude -p unit is already failing silently. Run 'claude' interactively on gromit." % (-days, when))
    sys.exit(0)   # fire
if days <= 7:
    print("claude login: refresh token expires in %.1f days (%s). Run 'claude' interactively on gromit to re-auth; every scheduled claude -p unit stops when it lapses." % (days, when))
    sys.exit(0)   # fire
sys.exit(1)       # healthy
EOF
    '';
  };

  backupCheck = pkgs.writeShellApplication {
    name = "sentinel-check-backups";
    runtimeInputs = [ pkgs.systemd ];
    text = ''
      units=(restic-backups-critical-local restic-backups-critical-b2 bub-mirror-sync media-mirror-sync gyb-backup postgresqlBackup-immich postgresqlBackup-nextcloud)
      bad=""
      for u in "''${units[@]}"; do
        r="$(systemctl show -p Result --value "$u" 2>/dev/null || echo unknown)"
        [ "$r" = "success" ] || bad="$bad $u($r)"
      done
      if [ -n "$bad" ]; then
        echo "backup unit(s) not OK:$bad"
        exit 0    # fire
      fi
      exit 1        # all good -> no incident
    '';
  };

  # Container-level silent failures. Units/metrics can't see these — proven by
  # TWO multi-week incidents: jellyseerr logged [error] ~24x/hour for 4 weeks
  # behind an active unit (docker-bridge firewall gap, #73), and qbittorrent
  # crash-looped for 17 days behind an "Up" container with EMPTY docker logs
  # (stale QLockFile, #93). Two detection modes:
  #   A. error-spam  — >= ERR_MAX error-ish lines in a container's journald
  #      stream (log-driver=journald) within the last hour. Generic, all
  #      running containers.
  #   B. dead-backend — a KNOWN loopback-published HTTP web UI stops answering
  #      HTTP while its container is Up. curl treats ANY HTTP status as alive;
  #      refused/timeout/empty/reset = dead. This catches the qbit mode, where
  #      docker-proxy ACCEPTS the TCP connect and the inside resets it — a raw
  #      TCP probe would false-negative. Static list on purpose (a mempool/
  #      fulcrum port speaks non-HTTP and would false-positive); extend the
  #      list when a new loopback web UI is added.
  # Runs as the sentinel user (claude): docker ps via the #76 scoped sudo,
  # journald via the systemd-journal group.
  containerCheck = pkgs.writeShellApplication {
    name = "sentinel-check-containers";
    runtimeInputs = [ pkgs.curl pkgs.gnugrep pkgs.coreutils pkgs.systemd ];
    text = ''
      ERR_MAX=20
      GRACE=120   # seconds; a backend within this of its unit (re)start is still
                  # in startup, not wedged (kills the ~daily qbit mod-init page).
      found=0

      # Benign, high-volume log lines to exclude from the error-spam count. Kept
      # tight (anchored to the emitting label) so it suppresses ONLY the known
      # noise, never a real error:
      #   - jellyseerr's nightly Jellyfin library sync logs one [error] per library
      #     item it can't map to a TMDb/TVDb/IMDb id — a data gap in the source
      #     metadata, not a jellyseerr fault. ~nightly at 03:05, enough to trip
      #     ERR_MAX on its own (Day 10 of that noise).
      BENIGN_RE='Jellyfin Sync.*Unable to find (TMDb|TVDb|IMDb) ID'

      # A: error-spam across every running container's journal stream.
      while IFS= read -r name; do
        [ -n "$name" ] || continue
        n=$(journalctl CONTAINER_NAME="$name" --since -1h --no-pager 2>/dev/null \
              | grep -vE "$BENIGN_RE" \
              | grep -cE '\[(error|ERROR|fatal|FATAL)\]|ERROR|FATAL|panic:' || true)
        if [ "''${n:-0}" -ge "$ERR_MAX" ]; then
          echo "$name: $n error-lines in the last hour"
          found=1
        fi
      done < <(/run/wrappers/bin/sudo -n docker ps --format '{{.Names}}' 2>/dev/null || true)

      # B: known loopback HTTP backends, probed only while their container is Up.
      running="$(/run/wrappers/bin/sudo -n docker ps --format '{{.Names}}' 2>/dev/null || true)"
      for entry in qbittorrent:8085 prowlarr:9696 sonarr:8989 radarr:7878 jellyseerr:5055 flaresolverr:8191; do
        cname="''${entry%%:*}"; port="''${entry##*:}"
        grep -qx "$cname" <<<"$running" || continue
        # Startup grace: skip a backend still within GRACE sec of its container
        # unit's (re)start. qbittorrent refetches the VueTorrent WebUI mod on boot
        # and doesn't answer :8085 for ~60-90s — a healthy init that the raw HTTP
        # probe otherwise reads as a wedge. An unknown/empty timestamp (unit name
        # drift) falls through to the probe, i.e. today's behaviour.
        started_ts=$(systemctl show "docker-$cname.service" -p ActiveEnterTimestamp --value 2>/dev/null || true)
        if [ -n "$started_ts" ]; then
          started_epoch=$(date -d "$started_ts" +%s 2>/dev/null || echo 0)
          age=$(( "$(date +%s)" - started_epoch ))
          if [ "$started_epoch" -gt 0 ] && [ "$age" -lt "$GRACE" ]; then
            continue
          fi
        fi
        if ! curl -s -o /dev/null --max-time 4 "http://127.0.0.1:$port/"; then
          echo "$cname: web backend :$port not answering HTTP while container is Up"
          found=1
        fi
      done

      [ "$found" -eq 1 ]   # exit 0 => findings => sentinel fires
    '';
  };

  # SEEDING health — new 2026-08-10, because the cost of silent seeding downtime
  # changed. Four private trackers are now live, and DarkPeers' rules (3.4-3.6)
  # turn *disconnection* into account damage on an automated schedule staff cannot
  # override: 24h -> pre-warning, 3 days -> Warning, 3 Warnings -> 14-day download
  # ban, repeated -> ban. Seeding downtime used to cost nothing; it now costs
  # standing on every private tracker at once.
  #
  # This host has THREE documented ways to stop seeding SILENTLY, none of which any
  # existing check sees — every one of them leaves the container "Up" and the unit
  # "active":
  #   - qBit <-> gluetun VPN-restart wedge: every tracker returns EPERM, DHT 0
  #     peers, status "firewalled", while gluetun still reports (healthy)
  #   - qBittorrent stale QLockFile: crash-loop with EMPTY docker logs — ran 17 days
  #   - container DNS wedge: EAI_AGAIN forever, neighbouring containers fine
  # Under the old rules those were an annoyance. Under DarkPeers' they are 3 days
  # from a download ban.
  #
  # Four probes, cheapest first. Thresholds chosen to catch a SYSTEMIC failure and
  # ignore ordinary churn:
  seedingCheck = pkgs.writeShellApplication {
    name = "sentinel-check-seeding";
    runtimeInputs = [ pkgs.curl pkgs.jq pkgs.coreutils ];
    text = ''
      Q=http://127.0.0.1:8085

      # 1. Is the API answering at all? Catches the crash-loop / stale-lock mode,
      #    where the container is Up and docker logs are empty.
      info=$(curl -sS --max-time 10 "$Q/api/v2/transfer/info" 2>/dev/null || true)
      if [ -z "$info" ] || ! printf '%s' "$info" | jq -e . >/dev/null 2>&1; then
        echo "qBittorrent API not answering on $Q (container may be Up but wedged)"
        exit 0
      fi

      # 2. connection_status. "firewalled" is the exact signature of the
      #    gluetun VPN-restart wedge; "disconnected" is a dead tunnel.
      cs=$(printf '%s' "$info" | jq -r '.connection_status // "unknown"')
      if [ "$cs" != "connected" ]; then
        echo "qBittorrent connection_status=$cs (expected connected) — inbound likely dead, HnR risk on the private trackers"
        exit 0
      fi

      t=$(curl -sS --max-time 20 "$Q/api/v2/torrents/info" 2>/dev/null || true)
      printf '%s' "$t" | jq -e . >/dev/null 2>&1 || { echo "qBittorrent torrents API returned nothing usable"; exit 0; }
      total=$(printf '%s' "$t" | jq 'length')
      [ "$total" -eq 0 ] && exit 1   # nothing loaded: not a seeding fault

      # 3. Loaded but nothing seeding at all -> systemic, not per-torrent.
      seeding=$(printf '%s' "$t" | jq '[.[]|select(.state|test("UP$|uploading"))]|length')
      if [ "$seeding" -eq 0 ]; then
        echo "qBittorrent has $total torrents loaded but NONE seeding"
        exit 0
      fi

      # 4. Torrents with no WORKING tracker. qBit blanks .tracker when every
      #    announce fails, which is what EPERM does to all of them at once.
      #    50% because individual public trackers die routinely; a systemic
      #    failure takes them all. Healthy baseline measured 0/143.
      notrk=$(printf '%s' "$t" | jq '[.[]|select((.tracker//"")=="")]|length')
      if [ "$total" -ge 10 ] && [ "$(( notrk * 100 / total ))" -ge 50 ]; then
        echo "$notrk of $total torrents have NO working tracker — announces failing (EPERM/DNS wedge signature)"
        exit 0
      fi

      exit 1
    '';
  };

  # API-CONTENT checks — the gap that let mempool.space break for 17 days.
  #
  # Every liveness signal we had was green the whole time: containers "Up",
  # units "active", and the FRONTEND happily serving HTTP 200. The only broken
  # thing was /api/v1/blocks (500). The lesson generalises: for an app split
  # into a web frontend and a backend API, probing the frontend proves almost
  # nothing — it serves its bundle happily while everything behind it is dead.
  #
  # THREE probes, in order of how early they catch a real fault:
  #
  #   1. DIVERGENCE (primary) — mempool's tip vs the REAL chain tip, read from
  #      Fulcrum's Electrum port. This is the honest signal. It caught nothing
  #      before 2026-08-10 because the check only measured wall-clock age, and
  #      age is the wrong quantity: a tip 149 min old passed a 180 min limit
  #      while mempool sat 14 BLOCKS behind, plainly broken. Blocks are ~10 min
  #      apart and mempool normally trails by 0-1, so >=3 behind is unambiguous
  #      and cannot flap on ordinary timing.
  #      Fulcrum is the oracle rather than bitcoind because it needs no auth
  #      (bitcoind's cookie is 0600 and unreadable by the sentinel user) and it
  #      tracks bitcoind's tip exactly.
  #
  #   2. REACHABILITY — non-200 or unparsable => backend broken outright.
  #
  #   3. STALENESS (backstop) — catches the case divergence CANNOT see: the
  #      whole stack frozen together, where mempool and Fulcrum agree because
  #      neither is advancing. 6h, deliberately loose; divergence is the tripwire.
  # ── vhost health — is the FRONT DOOR open at all ───────────────────────────
  #
  # Written after 2026-09-05, when nginx was down 13:14 -> 16:00 and NOTHING
  # noticed. Every vhost on the box — Forgejo, Grafana, Jellyfin, Nextcloud —
  # was unreachable for 2h46m, and the first to spot it was Chris, because herdr
  # panes, the CLI and the Claude app all bypass nginx entirely.
  #
  # Two signals, deliberately distinct:
  #
  #   1. THE UNIT. `systemctl is-active nginx` must say `active`. That day it sat
  #      in **`activating`** — wedged in a looping start-pre — for the whole
  #      outage. `is-failed` would have answered "no" the entire time, so a
  #      naive "is it failed?" check would have reported healthy throughout. Any
  #      state that is not `active` means every vhost is dark.
  #
  #   2. REACHABILITY, and only when ALL sampled vhosts fail. Not "any": `chat`
  #      proxies to wallace-1, which has been offline for days by design, so an
  #      any-fails rule would page forever and get muted inside a week. All-fail
  #      is the shape of an nginx-level fault; one-fails is somebody's upstream.
  #
  # When everything fails BY NAME we re-probe through 127.0.0.1 with an explicit
  # Host header. That separates "DNS is broken" from "nginx is broken" — both
  # deny the user the same page, but they have different remedies, and naming
  # the wrong one sends the next reader down the wrong path.
  vhostCheck = pkgs.writeShellApplication {
    name = "sentinel-check-vhosts";
    runtimeInputs = [ pkgs.curl pkgs.coreutils pkgs.systemd ];
    text = ''
      found=0

      state=$(systemctl is-active nginx 2>/dev/null || true)
      if [ "$state" != "active" ]; then
        echo "nginx is '$state' (expected active) — EVERY vhost on the box is unreachable"
        found=1
      fi

      # Local backends only. A vhost fronting another host would make this check
      # report on THAT host's uptime instead of gromit's front door.
      hosts=(git grafana ntfy notes)

      # A probe list that somehow arrived empty must never read as "all healthy".
      if [ ''${#hosts[@]} -eq 0 ]; then
        echo "vhost check has no probes configured — cannot conclude anything"
        exit 0
      fi

      up=0; down=0; downlist=""
      for h in "''${hosts[@]}"; do
        code=$(curl -sS -k --max-time 10 -o /dev/null -w '%{http_code}' \
                 "https://$h.rosemaryacres.com/" 2>/dev/null || true)
        case "$code" in
          200|301|302|303|307|401|403) up=$((up + 1)) ;;
          *) down=$((down + 1)); downlist="$downlist $h($code)" ;;
        esac
      done

      if [ "$up" -eq 0 ]; then
        # Everything failed by name. Discriminate DNS from nginx before saying why.
        direct=$(curl -sS -k --max-time 10 -o /dev/null -w '%{http_code}' \
                   -H "Host: git.rosemaryacres.com" https://127.0.0.1/ 2>/dev/null || true)
        case "$direct" in
          200|301|302|303|307|401|403)
            echo "all $down sampled vhosts fail BY NAME but 127.0.0.1 answers ($direct) — DNS resolution is the fault, nginx is serving"
            ;;
          *)
            echo "all $down sampled vhosts unreachable and 127.0.0.1 also fails ($direct) — nginx is not serving:$downlist"
            ;;
        esac
        found=1
      fi

      [ "$found" -eq 1 ]   # exit 0 => findings => sentinel fires
    '';
  };

  apiCheck = pkgs.writeShellApplication {
    name = "sentinel-check-apis";
    runtimeInputs = [ pkgs.curl pkgs.jq pkgs.coreutils pkgs.gnused pkgs.libressl ];
    text = ''
      found=0

      # --- the real chain tip, via Fulcrum's Electrum protocol (no auth) ---
      chain=$(printf '{"jsonrpc":"2.0","id":1,"method":"blockchain.headers.subscribe","params":[]}\n' \
        | timeout 15 nc 127.0.0.1 50001 2>/dev/null | head -1 \
        | jq -r '.result.height // empty' 2>/dev/null || true)

      # name | url | jq expr yielding a unix timestamp | max age (s) | jq expr yielding a height
      probes=(
        "mempool|http://127.0.0.1:8081/api/v1/blocks|.[0].timestamp|21600|.[0].height"
      )
      for p in "''${probes[@]}"; do
        IFS='|' read -r name url expr maxage hexpr <<< "$p"
        body=$(curl -sS --max-time 15 -w $'\n%{http_code}' "$url" 2>/dev/null || true)
        code=$(printf '%s' "$body" | tail -n1)
        json=$(printf '%s' "$body" | sed '$d')
        if [ "$code" != "200" ]; then
          echo "$name: $url -> HTTP ''${code:-no-response}"
          found=1; continue
        fi

        # 1. divergence vs the real chain tip
        h=$(printf '%s' "$json" | jq -r "$hexpr" 2>/dev/null || true)
        if [ -n "$chain" ] && [ -n "$h" ] && [ "$h" != "null" ]; then
          lag=$(( chain - h ))
          if [ "$lag" -ge 3 ]; then
            echo "$name: BEHIND CHAIN by $lag blocks (mempool=$h, chain=$chain) — indexer stalled"
            found=1; continue
          fi
        fi

        # 2. usable data at all
        ts=$(printf '%s' "$json" | jq -r "$expr" 2>/dev/null || true)
        case "$ts" in
          ""|null|*[!0-9]*)
            echo "$name: $url returned 200 but no usable data at '$expr' (backend up, data broken)"
            found=1; continue ;;
        esac

        # 3. staleness backstop (whole stack frozen together)
        age=$(( $(date +%s) - ts ))
        if [ "$age" -gt "$maxage" ]; then
          echo "$name: data STALE — newest entry $((age/60)) min old (limit $((maxage/60)) min)"
          found=1
        fi
      done
      [ "$found" -eq 1 ] && exit 0   # fire
      exit 1                          # all good
    '';
  };

  # mempool-api's RBF cache dump (disk-cache.ts, upstream) is a single
  # unchunked `JSON.stringify` of every tracked RBF tree — unlike the regular
  # mempool/blocks cache, which the SAME file deliberately splits into 25
  # chunks to avoid exactly this. Past ~512 MB, V8 refuses to stringify it,
  # the backend's own try/catch logs a warning and gives up, and the file
  # simply stops moving. That ran undetected for a month (2026-09-26 ->
  # 2026-10-26, frozen at 485 MB) before anyone noticed — there was no check
  # on this file, only on the permissions bug that preceded it (#337). This
  # cannot be fixed from our side (no MEMPOOL_RBF_* setting exists in either
  # the pinned digest or the current mempool/backend:latest — checked by
  # pulling both images' start.sh/mempool-config.json, byte-identical; the
  # unchunked JSON.stringify is unchanged on upstream's current main branch
  # too), so this is a tripwire, not a cure: catch the next freeze in hours,
  # not a month.
  rbfCacheCheck = pkgs.writeShellApplication {
    name = "sentinel-check-mempool-rbfcache";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      f=/var/lib/mempool/cache/rbfcache.json
      # Absent is normal early (first dump needs Fulcrum caught up) — not an incident.
      [ -e "$f" ] || exit 1

      age=$(( $(date +%s) - $(stat -c %Y "$f") ))
      size=$(stat -c %s "$f")

      # Written every ~6 blocks (~60 min on average). 6h is several multiples
      # of that, so this only fires on a real stall, not ordinary block-time
      # variance.
      if [ "$age" -gt 21600 ]; then
        echo "mempool rbfcache.json stale: last write $((age / 60)) min ago — the dump may be failing silently (V8 string-length ceiling, or something else; check docker logs mempool-api for 'Error writing rbf data')"
        exit 0
      fi

      # Early warning well under the ~512 MB ceiling that froze it at 485 MB
      # last time, so there's room to look before it seizes again.
      if [ "$size" -gt 400000000 ]; then
        echo "mempool rbfcache.json is $((size / 1000000)) MB and still being written — approaching the ~512 MB V8 ceiling that froze it on 2026-09-26"
        exit 0
      fi

      exit 1
    '';
  };

  # forum.driveonwood.com — the one production service in Chris's world that
  # nothing watched. Two questions, both previously answerable only by hand:
  # is it behind upstream, and did last night's backup finish.
  #
  # WHY IT WENT UNNOTICED FOR FOUR MONTHS (measured 2026-09-01, not guessed):
  # Discourse's OWN update checker is not reporting on this forum.
  # /admin/version_check returns installed_version, installed_sha,
  # installed_describe and git_branch — but NO latest_version, and
  # `updated_at: null`. The admin UI therefore has nothing to raise an update
  # banner from. So this check does NOT ask Discourse whether it is current; it
  # asks GitHub what the newest tag is and compares itself.
  #
  # TWO RATE/POLITENESS CONSTRAINTS shape the design:
  #   1. The sentinel ticks every 2 min. Hitting a PUBLIC forum and the GitHub
  #      API 720x/day is rude and would blow GitHub's 60/hr unauthenticated
  #      limit outright. So the network work is throttled to once per
  #      CHECK_INTERVAL (6 h) behind a state file; between runs this exits
  #      immediately and costs nothing.
  #   2. The forum is ALREADY ~4 releases behind, so a naive "is it behind?"
  #      would fire every cooldown forever. Per the polite-polling ethos, the
  #      version arm fires on STATE CHANGE — when the newest upstream tag
  #      differs from the one last reported — not on the standing gap. Being
  #      persistently behind is a digest fact, not a page.
  #
  # The backup arm has no such damping: a missed backup is a real, actionable,
  # time-sensitive fault and should re-fire.
  #
  # ⚠️ A MISSING SECRET FIRES. It does not silently pass. An unreadable
  # credential means the check cannot answer its question, and "cannot check"
  # must never render as "fine" — that is exactly how the temperature monitor
  # published nothing for 10 days while looking green.
  discourseCheck = pkgs.writeShellApplication {
    name = "sentinel-check-discourse";
    runtimeInputs = [ pkgs.curl pkgs.jq pkgs.coreutils pkgs.gnugrep ];
    text = ''
      FORUM="https://forum.driveonwood.com"
      SECRET=/run/secrets/discourse-api
      # -v2: the filename is deliberately bumped. The v1 run on 2026-09-01
      # recorded last_upstream=v2026.9.0-latest but never escalated (the
      # minConsecutive bug above), so leaving that state in place would suppress
      # the version arm forever — the standing 4-release gap would never be
      # reported even once. A fresh filename gives one clean first run.
      STATE=/var/lib/sentinel/discourse-v2.json
      CHECK_INTERVAL=21600          # 6 h between network probes
      BACKUP_MAX_AGE=129600         # 36 h — daily at ~08:35, so this tolerates one miss + margin
      UPSTREAM_RETRY=1800           # 30 min — retry cadence when the GitHub tag fetch fails
      UPSTREAM_FAIL_ESCALATE=21600  # 6 h of consecutive fetch failures before we page about it

      now=$(date +%s)

      # --- throttle: only do network work every CHECK_INTERVAL ---
      if [ -r "$STATE" ]; then
        last=$(jq -r '.last_run // 0' "$STATE" 2>/dev/null || echo 0)
        case "$last" in ""|null|*[!0-9]*) last=0 ;; esac
        [ $(( now - last )) -lt "$CHECK_INTERVAL" ] && exit 1
      fi

      if [ ! -r "$SECRET" ]; then
        echo "Discourse monitor cannot run: $SECRET is missing or unreadable — DOW forum is UNMONITORED (this is not 'fine')"
        exit 0   # fire
      fi
      set -a
      # shellcheck source=/dev/null
      . "$SECRET"
      set +a

      auth=(-H "Api-Key: $DISCOURSE_API_KEY" -H "Api-Username: $DISCOURSE_API_USERNAME"
            -H "User-Agent: gromit-sentinel")
      found=0
      msg=""

      # ---------- arm 1: backup freshness ----------
      bk=$(curl -sS --max-time 20 -w $'\n%{http_code}' "''${auth[@]}" "$FORUM/admin/backups.json" 2>/dev/null || true)
      code=$(printf '%s' "$bk" | tail -n1)
      body=$(printf '%s' "$bk" | sed '$d')
      if [ "$code" != "200" ]; then
        msg="$msg; backups endpoint -> HTTP ''${code:-no-response}"
        found=1
      else
        newest=$(printf '%s' "$body" | jq -r 'map(.last_modified) | max // empty' 2>/dev/null || true)
        if [ -z "$newest" ] || [ "$newest" = "null" ]; then
          msg="$msg; backups endpoint returned 200 but NO backups listed (auth ok, data empty)"
          found=1
        else
          bts=$(date -d "$newest" +%s 2>/dev/null || echo 0)
          age=$(( now - bts ))
          if [ "$bts" -eq 0 ]; then
            msg="$msg; could not parse newest backup timestamp '$newest'"
            found=1
          elif [ "$age" -gt "$BACKUP_MAX_AGE" ]; then
            msg="$msg; NEWEST BACKUP IS $(( age / 3600 ))h OLD (limit $(( BACKUP_MAX_AGE / 3600 ))h) — newest=$newest"
            found=1
          fi
        fi
      fi

      # ---------- arm 2: version drift, fires on CHANGE only ----------
      installed=$(curl -sS --max-time 20 "''${auth[@]}" "$FORUM/admin/version_check.json" 2>/dev/null \
                    | jq -r '.installed_version // empty' 2>/dev/null || true)
      upstream=$(curl -sS --max-time 20 -H "User-Agent: gromit-sentinel" \
                   "https://api.github.com/repos/discourse/discourse/tags?per_page=20" 2>/dev/null \
                   | jq -r '[.[].name] | map(select(test("^v[0-9]{4}\\.[0-9]+\\.[0-9]+-latest$"))) | .[0] // empty' 2>/dev/null || true)

      prev=""
      failsince=0
      if [ -r "$STATE" ]; then
        prev=$(jq -r '.last_upstream // ""' "$STATE" 2>/dev/null || echo "")
        failsince=$(jq -r '.upstream_fail_since // 0' "$STATE" 2>/dev/null || echo 0)
        case "$failsince" in ""|null|*[!0-9]*) failsince=0 ;; esac
      fi

      if [ -z "$installed" ]; then
        msg="$msg; could not read installed_version (auth or route changed)"
        found=1
      fi

      if [ -z "$upstream" ]; then
        # ⚠️ THE COMPARISON SOURCE IS UNREACHABLE. This branch exists because
        # its absence was a real fail-open bug: the original code was
        # `if installed && upstream; ... elif [ -z "$installed" ]`, so an empty
        # upstream with a good installed matched NEITHER branch and the check
        # passed in silence. Observed live 2026-09-01 17:22 — the first probe
        # after deploy wrote last_upstream:"" and raised nothing.
        # "Cannot check" must never render as "fine".
        [ "$failsince" -eq 0 ] && failsince="$now"
        failed_for=$(( now - failsince ))
        if [ "$failed_for" -ge "$UPSTREAM_FAIL_ESCALATE" ]; then
          msg="$msg; CANNOT DETERMINE UPSTREAM VERSION — GitHub tag fetch failing for $(( failed_for / 3600 ))h (rate-limited or unreachable). Version drift is NOT being watched"
          found=1
        fi
        # Retry sooner than the full interval, but NOT every 2-min tick —
        # hammering a rate-limited endpoint only prolongs the limit.
        next_probe=$(( now - CHECK_INTERVAL + UPSTREAM_RETRY ))
      else
        failsince=0
        next_probe="$now"
        if [ -n "$installed" ] && [ "v$installed" != "$upstream" ] && [ "$upstream" != "$prev" ]; then
          msg="$msg; NEW DISCOURSE RELEASE — forum runs $installed, upstream is $upstream"
          found=1
        fi
      fi

      # persist state even when nothing fired, so the throttle and the
      # fire-on-change comparison both advance.
      # NOTE last_upstream falls back to $prev, never to "" — blanking it on a
      # transient fetch failure would make the next successful run report a
      # spurious "NEW DISCOURSE RELEASE" for a version we already knew about.
      printf '{"last_run":%s,"last_upstream":"%s","installed":"%s","upstream_fail_since":%s}\n' \
        "$next_probe" "''${upstream:-$prev}" "''${installed:-}" "$failsince" > "$STATE" 2>/dev/null || true

      if [ "$found" -eq 1 ]; then
        echo "DOW forum: ''${msg#; }"
        exit 0   # fire
      fi
      exit 1     # all good
    '';
  };

  # ── media pipeline integrity (added 2026-09-27, The Ark S03E07/E08) ─────────
  # The arr API keys, read from the sops copy owned by the sentinel user. Same
  # encrypted value decluttarr already uses — no new secret material.
  arrKeys = config.sops.secrets."arr-api-keys".path;

  # PRE-AIR GRAB. The single best discriminator for indexer bait: nothing
  # legitimate publishes days before broadcast. The Ark S03E07 was grabbed
  # 2026-09-07 for an episode that aired 2026-09-10, and S03E08 three days early
  # likewise; both were a single Windows .exe. Comparing the grab against the
  # airdate Sonarr already holds catches the whole class at grab time, hours
  # before the download finishes — far earlier than any content scan can.
  #
  # TOLERANCE is 24 h, not zero. TVDB airDateUtc is broadcast time, a WEB-DL can
  # legitimately surface the same evening, and a few hours of metadata skew is
  # ordinary. The bait pattern is measured in days, so a day of slack costs
  # nothing and removes the only plausible false positive.
  #
  # Sonarr only: a movie has no airdate in this sense, and judging Radarr grabs
  # against inCinemas/digitalRelease is a genuinely different (and noisier)
  # question.
  preAirGrabCheck = pkgs.writeShellApplication {
    name = "sentinel-check-preair-grab";
    runtimeInputs = [ pkgs.curl pkgs.jq pkgs.coreutils ];
    text = ''
      TOLERANCE_HOURS=24
      set -a
      # shellcheck source=/dev/null
      . "${arrKeys}"
      set +a

      since=$(date -u -d '-26 hours' +%Y-%m-%dT%H:%M:%SZ)
      h=$(curl -sS --max-time 20 -H "X-Api-Key: $SONARR_API_KEY" \
            "http://127.0.0.1:8989/api/v3/history/since?date=$since&eventType=grabbed&includeEpisode=true" \
            2>/dev/null || true)
      # An unreachable Sonarr is the seeding/container checks' business, not
      # this one's. Staying quiet here avoids two alarms for one fault — but it
      # does mean a silent Sonarr reads as "no pre-air grabs", which is only
      # safe BECAUSE another check owns that failure.
      printf '%s' "$h" | jq -e 'type=="array"' >/dev/null 2>&1 || exit 1

      bad=$(printf '%s' "$h" | jq -r --argjson tol "$TOLERANCE_HOURS" '
        [ .[]
          | select(.episode.airDateUtc != null)
          | ((.episode.airDateUtc | fromdateiso8601) - (.date | fromdateiso8601)) as $lead
          | select($lead > ($tol * 3600))
          | "\(.sourceTitle) — grabbed \(($lead/86400)|floor)d before air, from \(.data.indexer // "?")"
        ] | .[]' 2>/dev/null || true)

      if [ -n "$bad" ]; then
        n=$(printf '%s\n' "$bad" | grep -c . || true)
        echo "$n pre-air grab(s) — nothing legitimate publishes this early, treat as indexer bait:"
        printf '%s\n' "$bad"
        exit 0   # fire
      fi
      exit 1     # all good
    '';
  };

  # STUCK IMPORT. The fault that turned two bad grabs into a three-week outage:
  # a blocked import parks the queue item as importPending/importBlocked, which
  # Sonarr reads as "still working", so it never re-searches — AND the parked
  # item then rejects every real release for that episode ("Release in queue
  # already meets cutoff"). Nothing surfaced it; the gap was found by eye.
  #
  # Reports each downloadId ONCE and then stays quiet. Some of these can only be
  # cleared by a person (a season pack whose episode numbering does not match,
  # say), and a check that re-fires every two hours against a condition only a
  # human can clear is a false-alarm generator that trains you to mute the
  # channel. Decluttarr handles the machine-clearable ones inside ~45 min, so
  # anything still here after two days is genuinely worth one look.
  stuckImportCheck = pkgs.writeShellApplication {
    name = "sentinel-check-stuck-import";
    runtimeInputs = [ pkgs.curl pkgs.jq pkgs.coreutils ];
    text = ''
      STALE_DAYS=2
      SEEN=/var/lib/sentinel/stuck-import-seen.json
      set -a
      # shellcheck source=/dev/null
      . "${arrKeys}"
      set +a

      [ -s "$SEEN" ] || echo '[]' > "$SEEN"
      seen=$(cat "$SEEN")
      cutoff=$(date -u -d "-$STALE_DAYS days" +%Y-%m-%dT%H:%M:%SZ)
      found=""; ids=""

      for app in "sonarr:8989:$SONARR_API_KEY" "radarr:7878:$RADARR_API_KEY"; do
        name="''${app%%:*}"; rest="''${app#*:}"; port="''${rest%%:*}"; key="''${rest#*:}"
        q=$(curl -sS --max-time 20 -H "X-Api-Key: $key" \
              "http://127.0.0.1:$port/api/v3/queue?pageSize=200" 2>/dev/null || true)
        printf '%s' "$q" | jq -e '.records|type=="array"' >/dev/null 2>&1 || continue

        # One line per stuck downloadId: finished downloading, not importing,
        # and older than the cutoff.
        rows=$(printf '%s' "$q" | jq -r --arg cut "$cutoff" --arg app "$name" '
          [ .records[]
            | select(.status == "completed")
            | select(.trackedDownloadState == "importPending" or .trackedDownloadState == "importBlocked")
            | select(.added < $cut)
            | { id: .downloadId, added: .added,
                msg: ([.statusMessages[]?.messages[]?] | unique | .[0] // "no message") }
          ] | unique_by(.id) | .[]
          | "\(.id)\t\($app)\t\(.added[0:10])\t\(.msg)"' 2>/dev/null || true)

        while IFS=$'\t' read -r id a added msg; do
          [ -n "$id" ] || continue
          printf '%s' "$seen" | jq -e --arg i "$id" 'index($i)' >/dev/null 2>&1 && continue
          found="$found
  [$a] stuck since $added — ''${msg:0:90}"
          ids="$ids $id"
        done <<< "$rows"
      done

      if [ -n "$found" ]; then
        for id in $ids; do
          seen=$(printf '%s' "$seen" | jq --arg i "$id" '. + [$i]')
        done
        # Keep the ack list from growing without bound; ids are 40-char hashes
        # and only the recent ones can still be in a queue.
        printf '%s' "$seen" | jq '.[-200:]' > "$SEEN.tmp" && mv "$SEEN.tmp" "$SEEN"
        n=$(printf '%s' "$ids" | wc -w)
        echo "$n download(s) finished but stuck un-imported for over $STALE_DAYS days (each blocks re-search for its episode):$found"
        exit 0   # fire
      fi
      exit 1     # all good
    '';
  };

  # enp3s0 does not hold a link speed — it renegotiates at every link event and
  # has landed on 100 Mb as often as on gigabit. Reads /sys directly, so it is
  # instant and does not depend on Prometheus being up.
  nicSpeedCheck = pkgs.writeShellApplication {
    name = "sentinel-check-nic-speed";
    text = ''
      # exit 0 = FIRE, exit 1 = all clear (sentinel's command-check convention).
      dev=enp3s0
      alt=enp6s0u1
      # Overridable ONLY so both branches can be exercised against a fixture
      # tree. The fire path is the one that matters and a gigabit link cannot
      # demonstrate it, so without this the check could only ever be tested in
      # the state where it does nothing.
      net="''${SENTINEL_NET_SYSFS:-/sys/class/net}"

      if [ ! -e "$net/$dev/speed" ]; then
        echo "nic-link-speed: $dev has no speed attribute. The LAN interface was renamed or is absent."
        exit 0
      fi

      carrier=$(cat "$net/$dev/carrier" 2>/dev/null || echo 0)
      speed=$(cat "$net/$dev/speed" 2>/dev/null || echo "")

      # A DOWN link is deliberately NOT this check's business. It reports speed
      # -1, which would read as "degraded" and mask the real fault, and with the
      # LAN down nothing could deliver the notification anyway.
      [ "$carrier" = "1" ] || exit 1

      # Carrier up but no usable number: mid-negotiation, or the attribute went
      # unreadable. Reported as itself rather than folded into the degraded
      # path, which would announce "negotiated -1Mb" — a nonsense alert.
      #
      # Re-read once after a pause before believing it. This check now runs with
      # minConsecutive = 1, so there is no longer a second poll to absorb a
      # transient — the settling has to happen inside the check. A PHY mid-retrain
      # shows carrier up with speed -1 for well under a second.
      case "$speed" in
        ""|*[!0-9]*)
          sleep 3
          speed=$(cat "$net/$dev/speed" 2>/dev/null || echo "")
          carrier=$(cat "$net/$dev/carrier" 2>/dev/null || echo 0)
          [ "$carrier" = "1" ] || exit 1
          ;;
      esac
      case "$speed" in
        ""|*[!0-9]*)
          echo "nic-link-speed: $dev has carrier but its speed still reads '$speed' after a retry, not a number. Cannot determine link speed."
          exit 0
          ;;
      esac

      [ "$speed" -lt 1000 ] || exit 1

      echo "nic-link-speed: $dev negotiated ''${speed}Mb, not 1000. Every LAN transfer off gromit is capped near 11 MiB/s. Test cable-vs-port NOW, while it is degraded (see evidence)."
      echo
      echo "The negotiated speed is already a Prometheus series, so this needs no"
      echo "inferring from average throughput:"
      echo '  node_network_speed_bytes{device="enp3s0"} * 8 / 1e6'
      echo
      echo "Cable vs port. Run this WHILE it is degraded, which is now:"
      echo "  Swap the cables on the switch, or move this cable to a DIFFERENT"
      echo "  switch port on the USW-Lite-16-PoE, and re-read:"
      echo "    cat /sys/class/net/$dev/speed"
      echo "  Fault follows the cable -> it is the cable or the in-wall run."
      echo "  Fault stays on the port  -> it is that switch port."
      echo
      echo "  ⚠️ DO NOT move this cable to $alt. That advice was correct when this"
      echo "  check was written (2026-10-31) and became WRONG on 2026-11-01: $alt is"
      echo "  now the isolated Kindle segment (192.168.50.0/24 on switch VLAN 3,"
      echo "  gromit serving DHCP, fail-closed kindle-fwd chain). flakes #471"
      echo "  retired its standby-LAN-NIC role deliberately. Moving the main LAN"
      echo "  cable there would strand the main LAN on an isolated VLAN AND break"
      echo "  the Kindle segment. The failover plan it replaced needs rethinking"
      echo "  from scratch, not reusing."
      echo
      if [ -e "$net/$alt/carrier" ] && [ "$(cat "$net/$alt/carrier" 2>/dev/null || echo 0)" = "1" ]; then
        echo "  FYI $alt (Kindle segment, switch Port 4) is up at $(cat "$net/$alt/speed" 2>/dev/null)Mb."
        echo "  It is a useful CONTROL, not a destination: both NICs share this switch,"
        echo "  so if Port 4 holds while Port 13 flaps, the switch itself is exonerated."
      fi
      exit 0   # fire
    '';
  };

  # The REVERSE watcher. Everything else here watches gromit from gromit, which
  # cannot cover gromit falling off the network — that is what the lock3 VPS
  # aggregator is for. This is the other half of the loop: gromit checking that
  # the external watcher is still there, so a dead aggregator cannot look like
  # "no news is good news".
  #
  # ⚠️ Checks the PUBLIC endpoint deliberately, not the tailnet one. The tailnet
  # path and the public path fail independently, and the public path is the one
  # the aggregator's own notifications depend on. (Measured 2026-10-31: lock3 is
  # reachable from gromit over BOTH tailnet and public, but wallace<->lock3 is
  # blocked in both directions — so tailnet reachability here would prove less
  # than it appears to.)
  lock3WatchCheck = pkgs.writeShellApplication {
    name = "sentinel-check-lock3";
    runtimeInputs = [ pkgs.curl ];
    text = ''
      # exit 0 = FIRE, exit 1 = all clear.
      url="''${LOCK3_HEALTH_URL:-https://lock3.net/}"

      # Two attempts, 5 s apart. A single failed fetch across the open internet
      # is not evidence of anything; the sentinel's own debounce adds a second
      # opinion 2 min later, and this adds one 5 s later for the common case of
      # a momentary blip.
      code=""
      for _ in 1 2; do
        # ⚠️ NO `|| echo 000` here. curl's own -w '%{http_code}' ALREADY prints
        # 000 when it never got a response, so the fallback concatenates into
        # "000000", which fails the = "000" test below and misreports a dead
        # host as "answers but unhealthy". Caught in testing 2026-10-31; it is
        # the documented curl-httpcode trap. `|| true` only stops set -e from
        # aborting on curl's non-zero exit — it adds no output of its own.
        code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 "$url" 2>/dev/null || true)
        [ -n "$code" ] || code=000
        case "$code" in 2*|3*) exit 1 ;; esac
        sleep 5
      done

      # ⚠️ 000 is curl's "never got an answer" and is NOT an http code — do not
      # report it as one. The distinction matters: a 5xx means the VPS is up and
      # its web stack is broken; 000 means nothing answered at all.
      if [ "$code" = "000" ]; then
        echo "lock3 watcher: no answer from $url (DNS, routing, or the VPS is down). The EXTERNAL watcher that covers gromit going offline is itself unreachable, so gromit is currently unwatched from outside."
      else
        echo "lock3 watcher: $url returned HTTP $code. The VPS answers but its web stack is unhealthy, so the external watcher that covers gromit going offline may not be able to notify."
      fi
      exit 0   # fire
    '';
  };

  sentinelConfig = {
    enabled = true;
    pollSec = 120;          # informational; the systemd timer drives the cadence
    debounce = 2;           # a condition must persist this many checks before it escalates
    # ⚠️ This does NOT mean "re-escalate every 2 h". It is the floor between two
    # SEPARATE edges of the same check; a condition that never clears never
    # reaches it at all (see the `active` gate in the watcher). Per-check
    # `reescalateSec` is the knob that actually re-notifies a standing problem.
    cooldownSec = 7200;     # minimum gap between two escalations of one check
    maxPerHour = 6;         # global rate limits (cost + anti-storm guard)
    maxPerDay = 30;
    ntfyServer = "http://127.0.0.1:8090";
    ntfyTopic = "gromit-alerts";

    # Phase 2: checks flagged `agent = true` get a read-only `claude -p`
    # diagnosis (per /etc/sentinel/playbook.md) after the detection notice.
    # agentEnabled is the master kill-switch for that layer (false => Phase-1
    # notify-only behaviour for every check).
    agentEnabled = true;
    agentTimeout = 300;     # seconds; claude -p is killed past this

    # Phase 3: checks flagged `act = true` (and only when agent = true) MAY take
    # one bounded corrective action (whitelisted restart or a Chris-gated fix
    # PR). actEnabled is the master kill-switch for ACTING (false => diagnose +
    # notify only, even for act-flagged checks). Acting is further bounded by a
    # daily cap and a per-incident action cooldown (don't re-act on a recurrence).
    actEnabled = true;
    maxActionsPerDay = 5;
    actionCooldownSec = 86400;   # after acting on a check, won't act again on it for 24 h (recurrence => escalate)

    # Units to retry ONCE when the network comes back.
    #
    # ⚠️ This is the half that actually fixes what Chris experienced. Suppression
    # stops the alert storm, but a unit that failed during the outage stays
    # failed — systemd keeps it that way — so he still wakes to a stale alarm
    # for a cause that lasted minutes. 2026-11-04: gyb-backup died at 01:40:31
    # on getaddrinfo, 38 minutes into a 49-minute outage, and would not have
    # retried until 01:40 the NEXT night. Both failed-units and backup-health
    # were still reporting it five hours later.
    #
    # Only units whose failure mode is "the network was gone". Each is retried
    # only if it is ACTUALLY in the failed state, once per recovery.
    retryUnitsAfterNetwork = [
      "gyb-backup.service"            # Gmail backup; getaddrinfo at 01:40 on 11-04
      "pim-sync-nextcloud.service"    # calendar sync
      "homelab-heartbeat.service"     # would self-clear in 60s, but clear it now
      "lock3-deploy.service"          # idempotent: re-runs and says "nothing to do"
    ];

    checks = [
      # Any systemd unit in the failed state (excluding known-noisy ones).
      # notifyDetection = false: Grafana's SystemdUnitFailed alert already pings
      # detection, so we skip the duplicate notice and only send the diagnosis/action.
      { id = "failed-units"; type = "failed-units"; severity = "warning"; exclude = [ ]; agent = true; act = true; notifyDetection = false; }

      # comin couldn't build/eval/deploy/fetch — gromit silently stuck on the old gen.
      # (Grafana's CominDeployFailed already pings detection — skip the duplicate.)
      { id = "comin-deploy"; type = "comin"; severity = "warning"; agent = true; act = true; notifyDetection = false; }

      # Disk/pool space — the root fs + both mergerfs pools (node_exporter sees
      # them). Fires when any is >90% used. Diagnose (act off — escalate; the
      # agent shouldn't auto-delete to free space).
      { id = "disk-space"; type = "metric"; severity = "warning"; agent = true; act = false;
        expr = "100 - (node_filesystem_avail_bytes{mountpoint=~\"/|/mnt/fusion|/mnt/backup/all\"} * 100 / node_filesystem_size_bytes{mountpoint=~\"/|/mnt/fusion|/mnt/backup/all\"})";
        op = ">"; threshold = 90; reescalateSec = 86400; }

      # ⚠️ A SECOND BAND, because one threshold cannot say how urgent it is.
      # `disk-space` fires at >90% and — being edge-triggered — says it once.
      # 91% on a 449 G root is 40 G free and a this-month problem; 98% is 9 G
      # free and tonight's. On 2026-10-21 root crossed from the first to the
      # second over fifteen days and never produced a second word about it.
      #
      # Deliberately in FREE BYTES, not percent, and only for `/`. What breaks
      # is ENOSPC, and ENOSPC arrives at an absolute number: 10 GB free kills
      # postgres's checkpointer whether the disk is 449 G or 4 T. Percent is
      # also the wrong unit for the pools — 97% of 28 TB is still 840 G free,
      # which is nobody's emergency — so they stay on the percentage check.
      #
      # This is a separate check id, so it carries its OWN `active` flag:
      # crossing 10 GB is a fresh edge and notifies even though `disk-space`
      # has been standing (and silent) for days. That is the existing
      # edge-trigger used correctly rather than fought.
      #
      # Verified against live Prometheus before shipping: the division keeps the
      # mountpoint label, so `detail` reads `disk-critical: /=24.6886` —
      #   node_filesystem_avail_bytes{mountpoint="/"} / 1e9
      #   => {"mountpoint":"/", ...} value 24.688644096   (2026-10-21 20:19)
      { id = "disk-critical"; type = "metric"; severity = "critical"; agent = true; act = false;
        expr = "node_filesystem_avail_bytes{mountpoint=\"/\"} / 1e9";
        op = "<"; threshold = 10; reescalateSec = 86400; }

      # Backup health — fires if any key backup unit's last run did not succeed.
      # (NOTE: catches FAILED runs; staleness/never-ran is a future refinement.)
      { id = "backup-health"; type = "command"; severity = "warning"; agent = true; act = false;
        cmd = "${backupCheck}/bin/sentinel-check-backups"; }

      # Fires at 7 days out, so there is a week of notice rather than a morning
      # of mystery failures. agent = false: there is nothing to diagnose and
      # nothing the agent can do — only an interactive login fixes it.
      { id = "claude-login"; type = "command"; severity = "warning"; agent = false; act = false;
        cmd = "${claudeLoginCheck}/bin/sentinel-check-claude-login"; }

      # Kernel OOM-kills in the last 10 min (cert renewal failures are already
      # covered by failed-units, so no separate cert check).
      { id = "oom"; type = "command"; severity = "warning"; agent = true; act = false;
        cmd = "journalctl -k --since -10min --no-pager | grep -iE 'out of memory|oom-kill|killed process'"; }

      # Swap HEADROOM — the gap the 2026-09-25 investigation exposed. `oom` above
      # only greps for kills that have ALREADY happened, so it is a post-mortem,
      # not a warning: gromit ran with 0 free swap from 09-14 to 09-25 (11 days)
      # and nothing fired, because nothing was ever killed. Chris noticed by feel.
      # This is the leading indicator that was missing.
      #
      # Fires under 10% free swap. Warning, not critical, and act = false: the box
      # is not necessarily in distress when swap is full (on 09-25 the swap held
      # cold pages from idle services, PSI full stall was 0.1% of wall clock and
      # falling), so this means "the shock absorber is spent, go look" — exactly
      # the agent-diagnose case. Critical would make it a false alarm generator.
      { id = "swap-headroom"; type = "metric"; severity = "warning"; agent = true; act = false;
        expr = "node_memory_SwapFree_bytes * 100 / node_memory_SwapTotal_bytes";
        op = "<"; threshold = 10; }

      # Drive FAILURE — the real thing (Chris 2026-08-10: only wants to know if a
      # drive is actually failing, not just transiently slow). Fed by the SMART
      # health attributes drive-temps.nix now exports. Two signals:
      #   (a) SMART overall-health self-assessment = FAILED (definitive), and
      #   (b) reallocated / pending / offline-uncorrectable sectors appearing
      #       (>0) — developing failure, the early warning. CRC (attr 199) is a
      #       cable/link signal, tracked but not alerted (it's not drive death).
      # Labels by device so the ntfy names the failing drive.
      { id = "drive-smart-failed"; type = "metric"; severity = "critical"; agent = true; act = false;
        expr = "gromit_drive_smart_ok"; op = "<"; threshold = 1; }
      { id = "drive-bad-sectors"; type = "metric"; severity = "warning"; agent = true; act = false;
        expr = "gromit_drive_reallocated_sectors + gromit_drive_pending_sectors + gromit_drive_offline_uncorrectable";
        op = ">"; threshold = 0; }

      # A POOL MEMBER IS DOWN. Deliberately NOT a new detector — pool-autoremount
      # already finds this, tries to remount it, and exports the gauge this reads
      # (`pool_member_healthy{pool,member}`, 1 = mounted and answering real I/O).
      # This exists purely for the RE-NOTIFICATION that pool-autoremount lacks:
      # its escalation is `if [ "$n" -eq 4 ]`, which fires once at the fourth
      # consecutive failed recovery and then never again.
      #
      # 2026-10-29 showed why that is not enough. After the 23:37 reboot, fusion
      # D1 and D3 did not come back. pool-autoremount noticed within minutes,
      # notified once at failure 4, and by 08:33 was at **177 consecutive failed
      # recoveries** having said nothing further for nine hours. Chris found it by
      # eye, not by alert, and the pool sat degraded with ~7 TB invisible and the
      # weekly mirror gated off the whole time.
      #
      # So the one thing added here is `reescalateSec` — the knob documented above
      # as "what actually re-notifies a standing problem", and the same fix the
      # disk-space check needed for the identical reason. Daily, because a missing
      # drive needs hands and a 2-minute reminder would just train him to mute it.
      #
      # ⚠️ Note what the sibling drive checks CANNOT do here: `gromit_drive_smart_ok`
      # and the bad-sector counters are per-drive series, so a drive that is ABSENT
      # exports nothing and no threshold can be breached — the series count fell
      # from 6 to 4 and stayed quiet. `pool_member_healthy` is keyed on the MOUNT,
      # which is always present in the gauge, so 0 is observable where an absent
      # series is not. And `disk-space` gets quieter, not louder: losing D1 and D3
      # took /mnt/fusion from 71% to 69% full.
      #
      # act = false: pool-autoremount owns the remount attempt, and a physically
      # absent disk is not something any action here could clear. agent = true is
      # worth it — the diagnosis can read `journalctl -k` and distinguish a masked
      # AHCI port (`ata3: DUMMY`, firmware) from a link-down (cable/drive), which
      # is the first question asked on a site visit.
      # ⚠️ The label_join is LOAD-BEARING — do not simplify it to a bare
      # `pool_member_healthy`. check_metric names a firing series with the first
      # of mountpoint / device / instance / __name__ that exists, and this gauge
      # carries only `pool` and `member`. A bare expr therefore fires correctly
      # and then reports `127.0.0.1:9100=0, 127.0.0.1:9100=0` — an alert that
      # tells you a drive is down but not WHICH, which is the only fact the
      # message needed to carry. Joining pool+member into `device` renders
      # `fusion/D1, fusion/D3`. Verified against live Prometheus.
      { id = "pool-member-down"; type = "metric"; severity = "warning"; agent = true; act = false;
        expr = "label_join(pool_member_healthy, \"device\", \"/\", \"pool\", \"member\")";
        op = "<"; threshold = 1; reescalateSec = 86400; }

      # Container-level silent failures (error-spam + dead HTTP backends) —
      # see containerCheck above for the two proven incident modes. Diagnose
      # only (act = false); 60s timeout covers the per-container journal scans.
      { id = "container-errors"; type = "command"; severity = "warning"; agent = true; act = false;
        cmd = "${containerCheck}/bin/sentinel-check-containers"; timeout = 60; }

      # API-content health (see apiCheck above). Catches the mode where the
      # frontend serves 200 while the backend API is dead or frozen — the
      # 17-day mempool cookie outage. Diagnose only (act = false): the fix is
      # usually a credential re-stage, which the agent can now do via its
      # Seeding health (see seedingCheck above). New 2026-08-10: with four private
      # trackers live, silent seeding downtime now costs account standing —
      # DarkPeers issues a Warning after 3 days disconnected, 3 Warnings = 14-day
      # download ban, fully automated. act = false deliberately for now: the known
      # fix is `systemctl restart docker-qbittorrent` (which IS in the agent's
      # sudo scope), but I want to see this fire correctly on a real incident
      # before letting it restart the client unattended.
      # ⚠️ A BORDERLINE ONE, flagged on the verdict rather than the probe. Its
      # probe is local (qBittorrent's API on 127.0.0.1:8085), but the signature it
      # reports — connection_status = "firewalled" — cannot mean anything other
      # than "no inbound from the internet" while the WAN is down. It is
      # guaranteed true and carries no information in that window.
      #
      # The rule used everywhere else here is to gate on whether the PROBE leaves
      # the box: api-content and container-errors both probe 127.0.0.1 and are
      # deliberately NOT gated, because they can still catch a genuine local fault
      # during an outage. This one is the exception, and the exception is the
      # verdict being a restatement of the network state.
      { id = "seeding-health"; type = "command"; severity = "warning"; agent = true; act = false;
        requiresNetwork = true;
        cmd = "${seedingCheck}/bin/sentinel-check-seeding"; timeout = 45; }

      # Pre-air grab — indexer bait, caught at grab time rather than after the
      # download finishes. agent = true so the diagnosis names the indexer and
      # the release; act = false because removing a queue item and blocklisting
      # a release is not in the whitelisted-action set.
      { id = "preair-grab"; type = "command"; severity = "warning"; agent = true; act = false;
        cmd = "${preAirGrabCheck}/bin/sentinel-check-preair-grab"; timeout = 45; }

      # A finished download that never imported. Reports each downloadId once
      # (see stuckImportCheck) — some are only human-clearable and a repeating
      # alarm against those just teaches you to ignore the topic.
      { id = "stuck-import"; type = "command"; severity = "warning"; agent = true; act = false;
        cmd = "${stuckImportCheck}/bin/sentinel-check-stuck-import"; timeout = 60; }

      # scoped sudo, but it should say what it found before touching anything.
      { id = "api-content"; type = "command"; severity = "warning"; agent = true; act = false;
        cmd = "${apiCheck}/bin/sentinel-check-apis"; timeout = 60; }

      # mempool-api's RBF cache dump freezing silently (see rbfCacheCheck above).
      { id = "mempool-rbfcache"; type = "command"; severity = "warning"; agent = true; act = false;
        cmd = "${rbfCacheCheck}/bin/sentinel-check-mempool-rbfcache"; timeout = 15; }

      # Is the EXTERNAL watcher still there (see lock3WatchCheck above)?
      #
      # Chris asked for this explicitly: "we should also have a reverse watcher
      # that monitors uptime kuma from gromit. If it can't see the lock 3 VPS
      # then I should get a notification through ntfy."
      #
      # severity = warning and NOT critical: per the never-wake-for-network rule
      # this is a monitoring-coverage gap, not an outage of anything Chris uses.
      # agent = false — nothing on gromit can fix a VPS being unreachable.
      #
      # reescalateSec = 86400 rather than the default edge-trigger: being
      # unwatched from outside is a standing condition, and a condition that
      # only announces itself once is how gromit ended up unwatched in the first
      # place. Daily is the right nag for "your safety net is down".
      #
      # ⚠️ Deliberately NOT minConsecutive = 1. Unlike nic-link-speed, there is
      # no settling step that can make a single reading trustworthy here: the
      # path crosses the open internet. Two polls 2 min apart, each already
      # retrying once internally, is the cheapest honest confirmation.
      { id = "lock3-watcher"; type = "command"; severity = "warning"; agent = false; act = false;
        cmd = "${lock3WatchCheck}/bin/sentinel-check-lock3"; timeout = 40;
        reescalateSec = 86400;
        # Its entire probe is an HTTPS fetch across the open internet, so with
        # the WAN down it can only ever say "cannot reach" — which is a restatement
        # of the outage, not news about lock3.
        requiresNetwork = true; }

      # The LAN link renegotiating down to 100 Mb (see nicSpeedCheck above).
      # From node_network_speed_bytes over 2026-08-01..10-31: SIX transitions,
      # and 44.8 of those 90 days spent at 100 Mb — including one unbroken
      # 40-day run from 09-20 18:50 to the 10-30 19:40 reboot. Nothing detected
      # any of it. Chris found it by hand on 10-28 while sizing the Wallace copy,
      # and the flake comments until now recorded it as "stuck since 08-25",
      # which the series disproves: it returned to gigabit on its own on 08-27,
      # 08-28, 09-05 and 10-30.
      #
      # This REPLACES the weekly `nic-cable-test` daily-reminder, deleted in this
      # change. That reminder fired every Saturday regardless of the link state,
      # so it kept asking for a cable-vs-port test at moments when the link was
      # at gigabit and the test could prove nothing — which is what happened on
      # 10-31. An intermittent fault has to be measured while it is present, and
      # only a condition-triggered check can say "now".
      #
      # reescalateSec = 604800: a 40-day degraded run is exactly the chronic
      # shape the `active` gate silences, and a week matches the cadence the
      # deleted reminder had. agent = false because the fix is physical — there
      # is nothing to diagnose and nothing the agent can do. severity = warning,
      # never critical: a degraded LAN link is not worth waking Chris for.
      #
      # minConsecutive = 1 (the default is debounce = 2). Paired with the udev
      # trigger below this makes the notification near-immediate instead of
      # 2-4 min: a link event starts a sentinel run within seconds, and that one
      # run escalates. Safe here only because the check settles a transient
      # itself (the retry above) rather than relying on a second poll — Chris
      # wants to know within seconds of bumping the cable, and 2 min of silence
      # after touching it is 2 min of assuming you got away with it.
      { id = "nic-link-speed"; type = "command"; severity = "warning"; agent = false; act = false;
        cmd = "${nicSpeedCheck}/bin/sentinel-check-nic-speed"; reescalateSec = 604800;
        minConsecutive = 1; }

      # Is the front door open at all (see vhostCheck above). Distinct from
      # api-content, which watches ONE backend's freshness behind nginx and was
      # therefore blind to nginx itself being down for 2h46m on 2026-09-05.
      #
      # severity = "warning", matching every other service check: a web outage is
      # a network event, and network events do not get to pierce quiet hours.
      # It will be waiting in the morning, which is the intended behaviour.
      #
      # act = false. The remedy on the day was a config change, and the one time
      # an agent DID auto-fix nginx unattended it was the agent's own change that
      # had broken it. Diagnose and say so; never restart the front door
      # unattended.
      # requiresNetwork: it samples vhosts BY NAME, so a DNS or WAN failure makes
      # all of them fail at once. On 2026-11-04 it reported exactly that — "all 4
      # sampled vhosts fail BY NAME but 127.0.0.1 answers (200) — DNS resolution
      # is broken" — which was an accurate and well-reasoned message about the
      # OUTAGE, filed under a service-health check. Gating it keeps the diagnosis
      # without the misfiling.
      { id = "vhost-health"; type = "command"; severity = "warning"; agent = true; act = false;
        requiresNetwork = true;
        cmd = "${vhostCheck}/bin/sentinel-check-vhosts"; timeout = 90; }

      # DOW forum health — backup freshness + Discourse version drift (see
      # discourseCheck above). New 2026-09-01: forum.driveonwood.com is a
      # PRODUCTION service with ~12 years of irreplaceable content and nothing
      # watched it; it drifted 4 releases behind unnoticed because Discourse's
      # own update checker is not reporting. Self-throttles to one network probe
      # per 6 h, so the 2-min tick costs nothing in between.
      # act = false and stays that way: the remedies are a forum upgrade and a
      # backup investigation on a host the agent has no shell on. Diagnose and
      # say so; never touch it.
      #
      # ⚠️ minConsecutive = 1 IS LOad-BEARING, NOT A TUNING CHOICE. The global
      # debounce = 2 requires a check to fire on two CONSECUTIVE ticks. This
      # check self-throttles to one network probe per 6 h and exits "no
      # incident" on every intervening 2-min tick — so `consecutive` resets to 0
      # between probes and can never reach 2. With the default debounce this
      # monitor fires internally and escalates NEVER, while looking perfectly
      # healthy. Caught 2026-09-01 on the first live run (state file proved the
      # check had run and read both versions, yet no incident existed).
      # Any self-throttled check added here needs the same treatment.
      { id = "dow-forum"; type = "command"; severity = "warning"; agent = true; act = false;
        minConsecutive = 1;
        cmd = "${discourseCheck}/bin/sentinel-check-discourse"; timeout = 90; }

      # Built-in self-test (notify path only — no agent): fires when the marker
      # exists, then clears it. The "trigger on demand" hook for the pipeline.
      { id = "selftest"; type = "marker"; path = "/run/sentinel/fire-test";
        minConsecutive = 1; clearAfter = true; severity = "test"; agent = false;
        message = "Synthetic sentinel self-test — pipeline is working, nothing is wrong."; }

      # Agent diagnosis-path self-test (agent on, act OFF): verifies claude -p
      # diagnoses AND that it does NOT act when acting isn't permitted.
      # `touch /run/sentinel/fire-agenttest`.
      { id = "agenttest"; type = "marker"; path = "/run/sentinel/fire-agenttest";
        minConsecutive = 1; clearAfter = true; severity = "test"; agent = true; act = false;
        message = "Synthetic AGENT-path test — exercise claude -p DIAGNOSIS only; do not act; nothing is wrong."; }

      # Action-path drill (agent on, act ON): exercises the Phase-3 act path with
      # a safe, reversible, Chris-gated action. `touch /run/sentinel/fire-acttest`.
      { id = "acttest"; type = "marker"; path = "/run/sentinel/fire-acttest";
        minConsecutive = 1; clearAfter = true; severity = "test"; agent = true; act = true;
        message = "DRILL — Phase-3 action-path test. Perform EXACTLY ONE safe action: in the ww4/flakes repo (~/flakes locally) open a Chris-gated PR — branch, append one timestamped line to SENTINEL-DRILLS.md at the repo root (create it if missing), push, open the PR via the ww4-bot Forgejo API, request `chris` as reviewer, and do NOT merge it — titled '[sentinel drill] action-path test'. Report the PR number. Nothing is actually wrong; take no other action."; }
    ];
  };
  # ─────────────────────────────────────────────────────────────────

  watcher = pkgs.writers.writePython3Bin "gromit-sentinel" {
    flakeIgnore = [ "E501" "W503" "W504" ];
  } ''
    import html
    import json
    import os
    import subprocess
    import sys
    import time
    import urllib.parse
    import urllib.request

    CONFIG = os.environ.get("SENTINEL_CONFIG", "/etc/sentinel/config.json")
    STATE = os.environ.get("SENTINEL_STATE", "/var/lib/sentinel/state.json")
    INCIDENT_DIR = os.environ.get("SENTINEL_INCIDENTS", "/var/lib/sentinel/incidents")


    def load_json(path, default):
        try:
            with open(path) as f:
                return json.load(f)
        except (FileNotFoundError, ValueError):
            return default


    def save_json(path, data):
        tmp = path + ".tmp"
        with open(tmp, "w") as f:
            json.dump(data, f, indent=2)
        os.replace(tmp, path)


    def http_get(url, timeout=5):
        with urllib.request.urlopen(url, timeout=timeout) as r:
            return r.read().decode()


    def sh(cmd, timeout=15):
        try:
            return subprocess.run(cmd, shell=isinstance(cmd, str), capture_output=True, text=True, timeout=timeout)
        except (subprocess.TimeoutExpired, OSError):
            return None


    def _cert_days_left(domain):
        # Read the cert nginx actually serves for `domain` over TLS. Uses only a
        # localhost handshake — no access to the root-only /var/lib/acme files.
        # Returns days-remaining as a float, or None if it can't be determined.
        r = sh("echo | ${pkgs.openssl}/bin/openssl s_client -connect 127.0.0.1:443 "
               "-servername %s 2>/dev/null | ${pkgs.openssl}/bin/openssl x509 "
               "-enddate -noout" % domain, timeout=10)
        if not r or not r.stdout or "notAfter=" not in r.stdout:
            return None
        s = r.stdout.split("notAfter=", 1)[1].strip()
        try:                                            # e.g. "Aug 22 13:23:51 2026 GMT"
            exp = time.mktime(time.strptime(s, "%b %d %H:%M:%S %Y %Z"))
        except ValueError:
            return None
        return (exp - time.time()) / 86400.0


    def _acme_false_alarm(unit):
        # A NixOS `acme-order-renew-<domain>.service` exits 11 to mean "cert is
        # still valid, nothing renewed" — but systemd records that as failed, so
        # it shows up in `systemctl --failed` (bit us 07-24 on grafana +
        # qbittorrent). Suppress it ONLY when it's genuinely benign: exit == 11
        # AND the served cert still has comfortable runway. Any other exit code
        # (a real renewal failure), or a cert actually nearing expiry, is NOT
        # suppressed — so a true problem still alerts, with days of headroom.
        prefix, suffix = "acme-order-renew-", ".service"
        if not (unit.startswith(prefix) and unit.endswith(suffix)):
            return False
        r = sh(["systemctl", "show", unit, "-p", "ExecMainStatus", "--value"])
        if not (r and r.stdout.strip() == "11"):
            return False
        domain = unit[len(prefix):-len(suffix)]
        days = _cert_days_left(domain)
        return days is not None and days > 20


    def check_failed_units(c):
        exclude = set(c.get("exclude", []))
        r = sh(["systemctl", "--failed", "--no-legend", "--plain", "--no-pager"])
        lines = r.stdout.splitlines() if (r and r.stdout) else []
        units = [ln.split()[0] for ln in lines if ln.split()]
        units = [u for u in units if u not in exclude and not _acme_false_alarm(u)]
        return (len(units) > 0, "failed: " + ", ".join(units))


    def check_comin(c):
        try:
            text = http_get("http://127.0.0.1:4243/metrics")
        except Exception:
            return (False, "")
        bad = []
        for line in text.splitlines():
            if line.startswith("comin_last_") and "_failed" in line:
                try:
                    val = float(line.rsplit(None, 1)[1])
                except (ValueError, IndexError):
                    continue
                if val >= 1:
                    bad.append(line.split("{")[0].split()[0])
        return (len(bad) > 0, "comin: " + ", ".join(sorted(set(bad))))


    def check_metric(c):
        op = c.get("op", ">")
        thr = float(c.get("threshold", 0))
        url = "http://localhost:9090/api/v1/query?query=" + urllib.parse.quote(c["expr"])
        try:
            data = json.loads(http_get(url))
        except Exception:
            return (False, "")
        hits = []
        for s in data.get("data", {}).get("result", []):
            try:
                v = float(s["value"][1])
            except (KeyError, IndexError, ValueError):
                continue
            ok = {">": v > thr, "<": v < thr, ">=": v >= thr, "<=": v <= thr, "==": v == thr}.get(op, False)
            if ok:
                m = s.get("metric", {})
                tag = m.get("mountpoint") or m.get("device") or m.get("instance") or m.get("__name__") or ""
                hits.append(("%s=%g" % (tag, v)).strip("="))
        return (len(hits) > 0, "%s: %s" % (c["id"], ", ".join(hits)))


    def check_command(c):
        r = sh(c["cmd"], timeout=int(c.get("timeout", 15)))
        if r is None:
            return (False, "")
        fired = (r.returncode == int(c.get("fireOnExit", 0)))
        out = (r.stdout or r.stderr or "").strip().splitlines()
        return (fired, (out[0][:200] if out else c.get("message", c["id"])) if fired else "")


    def check_marker(c):
        if os.path.exists(c["path"]):
            if c.get("clearAfter", True):
                try:
                    os.remove(c["path"])
                except OSError:
                    pass
            return (True, c.get("message", "synthetic test trigger"))
        return (False, "")


    DISPATCH = {
        "failed-units": check_failed_units,
        "comin": check_comin,
        "metric": check_metric,
        "command": check_command,
        "marker": check_marker,
    }


    def gather_evidence(c, detail):
        t = c["type"]
        lines = ["[%s] %s" % (c["id"], detail), ""]
        if t == "failed-units":
            for u in detail.replace("failed: ", "").split(", "):
                if not u:
                    continue
                s = sh(["systemctl", "status", u, "--no-pager", "-l", "-n", "20"])
                lines += ["### systemctl status %s" % u, (s.stdout if s else "")[:2000], ""]
        elif t == "comin":
            s = sh(["journalctl", "-u", "comin", "-n", "40", "--no-pager"])
            lines += ["### comin log tail", (s.stdout if s else "")[-2000:]]
        elif t == "command":
            r = sh(c["cmd"])
            lines += ["### command output", ((r.stdout or "") if r else "")[:2000]]
        elif t == "metric":
            lines += ["Prometheus: %s  %s %s" % (c.get("expr"), c.get("op", ">"), c.get("threshold"))]
        elif t == "marker":
            lines += ["Synthetic test incident. The detect -> debounce -> handler -> ntfy pipeline is working; nothing is actually wrong."]
        return "\n".join(lines)


    def ntfy(cfg, title, body, priority, tags):
        server = cfg.get("ntfyServer", "http://127.0.0.1:8090")
        topic = cfg.get("ntfyTopic", "gromit-alerts")
        # HTTP headers are latin-1, so the Title must be ASCII — emoji belong in
        # the Tags field (ntfy renders tag names as icons). Strip any stray
        # non-ASCII defensively so a notification can never fail to send.
        safe_title = title.encode("ascii", "ignore").decode().strip() or "Sentinel"
        req = urllib.request.Request(
            "%s/%s" % (server, topic), data=body.encode(),
            headers={"Title": safe_title, "Priority": str(priority), "Tags": tags})
        # Log EVERY send, success included (2026-09-06). Previously only the
        # failure path printed, so a delivered alert and a silently dropped one
        # looked identical in the journal afterwards — the exact question that
        # could not be answered when several newsdesk editions seemed to go
        # missing. Title only, never the body: sentinel bodies carry diagnoses,
        # device names and addresses, and the journal is a wider audience than
        # the phone.
        try:
            resp = urllib.request.urlopen(req, timeout=10)
            print("ntfy: sent topic=%s priority=%s tags=%s bytes=%d http=%s title=%r"
                  % (topic, priority, tags or "-", len(body), resp.status, safe_title))
        except Exception as e:
            print("ntfy: FAILED topic=%s priority=%s title=%r err=%r"
                  % (topic, priority, safe_title, e), file=sys.stderr)


    PRI = {"test": 2, "info": 2, "warning": 3, "critical": 4}
    TAG = {"test": "test_tube", "info": "information_source", "warning": "warning", "critical": "rotating_light"}


    def run_agent(cid, c, detail, path, cfg, act_permitted, recently_acted):
        # Phase 3: hand the incident to a headless `claude -p`. It diagnoses and,
        # only when act_permitted, may take ONE bounded action (whitelisted
        # restart or a Chris-gated PR) per the playbook. Returns the reply text,
        # or "" on timeout/failure (caller falls back to a plain notice).
        timeout = int(c.get("agentTimeout", cfg.get("agentTimeout", 300)))
        if act_permitted:
            permit = "ACTING IS PERMITTED for this incident (you may take ONE bounded action per the playbook, or escalate)."
        elif recently_acted:
            permit = "ACTING IS NOT PERMITTED: you acted on this within the last day and it has recurred — do NOT act again; diagnose and escalate to Chris."
        else:
            permit = "ACTING IS NOT PERMITTED for this incident — diagnose only and recommend any fix for Chris."
        prompt = (
            "You are gromit-sentinel's incident handler. Read /etc/sentinel/playbook.md "
            "and follow it EXACTLY.\n%s\n"
            "Incident:\n  check: %s (type %s, severity %s)\n  detail: %s\n  evidence file: %s\n"
            "Read the evidence file first, investigate read-only, then act-or-escalate per "
            "the playbook and reply in the required format (first line must be the ACTION: line)."
            % (permit, cid, c.get("type"), c.get("severity", "warning"), detail, path)
        )
        r = sh(["claude", "-p", prompt], timeout=timeout)
        if r is None or r.returncode != 0:
            return ""
        return (r.stdout or "").strip()


    PAGE_STYLE = ("body{max-width:60rem;margin:2rem auto;padding:0 1rem;font:15px/1.55 system-ui,-apple-system,sans-serif;color:#e6e6e6;background:#181818}"
                  "h1{font-size:1.5rem}.t{color:#888;font-size:.85em}"
                  ".inc{border:1px solid #444;border-radius:8px;padding:.6em .9em;margin:.9em 0;background:#1f1f1f}"
                  ".b{display:inline-block;font-size:.72em;font-weight:600;padding:.1em .5em;border-radius:4px;margin-left:.5em;vertical-align:middle}"
                  ".acted{background:#3a2f00;color:#ffcf5a}.diag{background:#0d2a3a;color:#6cb6ff}.det{background:#333;color:#ccc}"
                  "pre{white-space:pre-wrap;background:#2c2c2c;padding:.6em;border-radius:6px;font-size:.85em;margin:.5em 0 0}a{color:#6cb6ff}")


    SPACE_LOG_DIR = "/var/lib/silverbullet/System/Sentinel"


    def append_space_log(cid, ts, sev, detail, report):
        # Mirror the incident onto a monthly markdown page in the SilverBullet
        # space (System/Sentinel/YYYY-MM) — searchable/linkable durable record;
        # the HTML log below stays the no-login quick view. Newest last.
        # Decided with Chris 2026-07-09 (space = source of truth for reports).
        try:
            os.makedirs(SPACE_LOG_DIR, exist_ok=True)
            month = time.strftime("%Y-%m", time.localtime(ts))
            page = os.path.join(SPACE_LOG_DIR, "%s.md" % month)
            new = not os.path.exists(page)
            first = (report.splitlines() or [""])[0].strip().upper() if report else ""
            if first.startswith("ACTION:") and "NONE" not in first:
                verb = "ACTED"
            elif report:
                verb = "diagnosed"
            else:
                verb = "detected"
            with open(page, "a") as f:
                if new:
                    f.write("# Sentinel incidents — %s\n\nAppended by the watcher, newest last. No-login view: https://digest.rosemaryacres.com/sentinel/\n" % month)
                f.write("\n## %s `%s` — %s (%s)\n%s\n" % (
                    time.strftime("%Y-%m-%d %H:%M", time.localtime(ts)), cid, verb, sev, detail))
                if report:
                    f.write("```\n%s\n```\n" % report)
        except OSError:
            pass


    def render_page():
        # Rebuild the browsable incident log served at digest.rosemaryacres.com/sentinel.
        web = "/var/lib/sentinel/web"
        try:
            os.makedirs(web, exist_ok=True)
            names = [n for n in os.listdir(INCIDENT_DIR) if n.endswith(".txt")]
        except OSError:
            return

        def ts_of(n):
            try:
                return int(n.rsplit("-", 1)[1][:-4])
            except (IndexError, ValueError):
                return 0
        names.sort(key=ts_of, reverse=True)

        cards = []
        for n in names[:50]:
            cid = n.rsplit("-", 1)[0]
            ts = ts_of(n)
            when = time.strftime("%Y-%m-%d %H:%M", time.localtime(ts)) if ts else "?"
            try:
                with open(os.path.join(INCIDENT_DIR, n)) as f:
                    content = f.read()
            except OSError:
                continue
            detail = (content.splitlines() or [""])[0]
            report = content.split("=== agent report ===", 1)[1].strip() if "=== agent report ===" in content else ""
            first = (report.splitlines() or [""])[0].strip().upper() if report else ""
            if first.startswith("ACTION:") and "NONE" not in first:
                badge = '<span class="b acted">ACTED</span>'
            elif report:
                badge = '<span class="b diag">diagnosed</span>'
            else:
                badge = '<span class="b det">detected</span>'
            cards.append(
                '<div class="inc"><div class="t">%s</div><strong>%s</strong>%s<div>%s</div><pre>%s</pre></div>'
                % (when, html.escape(cid), badge, html.escape(detail), html.escape(report or "(detection only — no agent run)"))
            )

        page = (
            '<!doctype html><html><head><meta charset="utf-8">'
            '<meta name="viewport" content="width=device-width,initial-scale=1">'
            '<title>gromit-sentinel log</title><style>%s</style></head><body>'
            '<h1>gromit-sentinel &mdash; incident log</h1>'
            '<p class="t">What the watchdog detected, diagnosed, and did. Newest first; last 50.</p>'
            '%s<hr><p class="t">Generated %s.</p></body></html>'
            % (PAGE_STYLE, "".join(cards) or "<p>No incidents recorded yet.</p>", time.strftime("%Y-%m-%d %H:%M %Z"))
        )
        tmp = os.path.join(web, "index.html.tmp")
        try:
            with open(tmp, "w") as f:
                f.write(page)
            os.replace(tmp, os.path.join(web, "index.html"))
            os.chmod(os.path.join(web, "index.html"), 0o644)
        except OSError:
            pass


    # ── Local network state ──────────────────────────────────────────────────
    #
    # ⚠️ MUST BE COMPUTED LOCALLY. The lock3 correlator already decides
    # "house_offline" far more authoritatively — it is outside the house and can
    # probe the WAN address directly — but gromit cannot ASK it during an
    # outage, which is exactly when the answer is needed. A gate that depends on
    # the network to tell you the network is down is no gate at all.
    #
    # Deliberately DNS-free for the reachability leg: TCP to literal addresses,
    # so a DNS failure does not masquerade as a WAN failure. DNS is probed
    # separately because the two have different remedies, and on 2026-11-04 the
    # vhost-health check distinguished them correctly on its own ("fail BY NAME
    # but 127.0.0.1 answers") — worth keeping that resolution.
    def network_state():
        import socket as _s

        def tcp(host, port, t=2.0):
            try:
                with _s.create_connection((host, port), timeout=t):
                    return True
            except OSError:
                return False

        dev, gw = None, None
        try:
            r = sh(["ip", "-o", "route", "show", "default"], timeout=5)
            if r and r.stdout:
                parts = r.stdout.split()
                if "via" in parts:
                    gw = parts[parts.index("via") + 1]
                if "dev" in parts:
                    dev = parts[parts.index("dev") + 1]
        except Exception:
            pass

        carrier = None
        if dev:
            try:
                with open("/sys/class/net/%s/carrier" % dev) as fh:
                    carrier = fh.read().strip() == "1"
            except OSError:
                carrier = None

        gw_ok = bool(gw) and tcp(gw, 53, 1.5)
        if gw and not gw_ok:
            r = sh(["ping", "-c", "1", "-W", "1", gw], timeout=4)
            gw_ok = bool(r) and r.returncode == 0

        # Two anchors, different operators: one being down is not an outage.
        wan_ok = tcp("1.1.1.1", 443) or tcp("9.9.9.9", 443)

        dns_ok = False
        try:
            _s.setdefaulttimeout(3)
            _s.getaddrinfo("one.one.one.one", 443)
            dns_ok = True
        except Exception:
            dns_ok = False
        finally:
            _s.setdefaulttimeout(None)

        return {
            "ok": bool(wan_ok),
            "dev": dev, "gw": gw,
            "carrier": carrier, "gw_ok": gw_ok,
            "wan_ok": wan_ok, "dns_ok": dns_ok,
        }


    def main():
        cfg = load_json(CONFIG, {})
        if not cfg.get("enabled", True):
            return
        now = time.time()
        debounce = int(cfg.get("debounce", 2))
        cooldown = int(cfg.get("cooldownSec", 7200))
        max_hour = int(cfg.get("maxPerHour", 6))
        max_day = int(cfg.get("maxPerDay", 30))
        max_actions = int(cfg.get("maxActionsPerDay", 5))
        act_cooldown = int(cfg.get("actionCooldownSec", 86400))

        state = load_json(STATE, {"checks": {}, "escalations": [], "actions": []})
        cstate = state.setdefault("checks", {})
        state["escalations"] = [t for t in state.get("escalations", []) if now - t < 86400]
        state["actions"] = [t for t in state.get("actions", []) if now - t < 86400]
        esc_hour = sum(1 for t in state["escalations"] if now - t < 3600)
        esc_day = len(state["escalations"])
        acts_today = len(state["actions"])

        os.makedirs(INCIDENT_DIR, exist_ok=True)

        # ── The network gate ────────────────────────────────────────────────
        net = network_state()
        nstate = state.setdefault("network", {"ok": True, "since": now})
        was_ok = bool(nstate.get("ok", True))

        if was_ok and not net["ok"]:
            nstate.update({"ok": False, "since": now})
            ntfy(cfg,
                 "Sentinel: network DOWN",
                 "No route to either anchor (1.1.1.1, 9.9.9.9).\n"
                 "carrier=%s gw=%s gw_ok=%s dns_ok=%s dev=%s\n\n"
                 "Checks that need the internet are SUPPRESSED until it returns; "
                 "they will report then, not now. Local checks still fire."
                 % (net["carrier"], net["gw"], net["gw_ok"], net["dns_ok"], net["dev"]),
                 3, "warning")
        elif not was_ok and net["ok"]:
            downfor = int(now - float(nstate.get("since", now)))
            nstate.update({"ok": True, "since": now})
            ntfy(cfg,
                 "Sentinel: network recovered",
                 "Back after %d min %d s.\n\nThis is the single story for any alert "
                 "storm in that window." % (downfor // 60, downfor % 60),
                 2, "white_check_mark")

            # ⚠️ Suppression alone is NOT enough, and this is the part that
            # matters. A unit that failed during the outage stays failed
            # forever — systemd keeps it that way — so Chris still wakes to a
            # stale alarm for a cause that lasted minutes. 2026-11-04:
            # gyb-backup died at 01:40:31 on getaddrinfo inside a 49-minute
            # outage, and would not have retried until 01:40 the NEXT night.
            # So: retry the whitelisted network-dependent units, once, on
            # recovery. Bounded to a config list and only if actually failed.
            for unit in cfg.get("retryUnitsAfterNetwork", []):
                r = sh(["systemctl", "is-failed", unit], timeout=10)
                if r and (r.stdout or "").strip() == "failed":
                    print("network recovered: retrying %s" % unit, file=sys.stderr)
                    sh(["systemctl", "reset-failed", unit], timeout=10)
                    sh(["systemctl", "start", "--no-block", unit], timeout=15)
        else:
            nstate["ok"] = net["ok"]

        for c in cfg.get("checks", []):
            if not c.get("enabled", True):
                continue
            fn = DISPATCH.get(c.get("type"))
            if fn is None:
                continue
            cid = c["id"]
            st = cstate.setdefault(cid, {"consecutive": 0, "active": False, "last_escalated": 0})

            # ⚠️ Skipped BEFORE the check runs, not after. Running it would be
            # worse than useless in both directions: it could fire (an alert
            # about the internet, not about this service) or it could fail to
            # fire and reach the `not fired` branch, which would send a
            # "resolved" — a false all-clear for something still unknown.
            # Unknowable is not healthy.
            if c.get("requiresNetwork") and not net["ok"]:
                st["skipped_network_at"] = int(now)
                continue

            try:
                fired, detail = fn(c)
            except Exception as e:
                print("check %s errored: %r" % (cid, e), file=sys.stderr)
                continue

            if not fired:
                if st.get("active"):
                    st["active"] = False
                    ntfy(cfg, "Sentinel resolved: %s" % cid, "%s cleared." % cid, 2, "white_check_mark")
                st["consecutive"] = 0
                continue

            st["consecutive"] = st.get("consecutive", 0) + 1
            # ⚠️ THIS GATE IS WHY A CHRONIC PROBLEM GOES SILENT. `active` is set
            # when we escalate and cleared ONLY in the `not fired` branch above,
            # so for a condition that never clears this `continue` short-circuits
            # every later detection — before the cooldownSec check below is ever
            # reached. The watcher is therefore EDGE-TRIGGERED: one ntfy on the
            # way in, one on the way out, and nothing in between however much
            # worse it gets. Demonstrated on 2026-10-21, from state.json:
            # `disk-space` = {"consecutive": 10965, "active": true,
            # "last_escalated": <2026-10-06 11:36>} — root sat above 90% for
            # FIFTEEN DAYS, was detected 10,965 consecutive times, and was
            # reported exactly once, on day one, at 90.89%. It then filled to
            # 100% (382 MB free) and took out postgresql, paperless and Fulcrum,
            # whose RocksDB corrupted beyond repair. `claude-login` has the same
            # shape (11,671 consecutive, one escalation). `swap-headroom` and
            # `failed-units` re-notify only because they OSCILLATE, so each dip
            # below threshold manufactures a fresh edge — the checks that behave
            # are the ones whose problem keeps going away.
            #
            # Edge-triggered stays the DEFAULT (the polite-polling ethos: a
            # condition nobody can clear tonight should not nag all night). But
            # a check may now opt into a reminder with `reescalateSec`, and the
            # two disk checks do, at 24 h. Unset = exactly today's behaviour,
            # so the other seventeen checks are untouched.
            if st.get("active"):
                reesc = int(c.get("reescalateSec", 0))
                if not reesc or (now - st.get("last_escalated", 0)) < reesc:
                    continue
            if st["consecutive"] < int(c.get("minConsecutive", debounce)):
                continue
            if now - st.get("last_escalated", 0) < int(c.get("cooldownSec", cooldown)):
                continue
            if esc_hour >= max_hour or esc_day >= max_day:
                print("rate-limited, skipping %s" % cid, file=sys.stderr)
                continue

            # ── ESCALATE ──
            evidence = gather_evidence(c, detail)
            ts = int(now)
            path = os.path.join(INCIDENT_DIR, "%s-%d.txt" % (cid, ts))
            try:
                with open(path, "w") as f:
                    f.write(evidence)
            except OSError:
                path = "(could not write evidence file)"
            sev = c.get("severity", "warning")
            # 1) Immediate detection notice — don't make Chris wait on the agent.
            #    Skipped when notifyDetection=false (e.g. checks Grafana already
            #    alerts on) so we don't double-ping; the diagnosis/action still sends.
            if c.get("notifyDetection", True):
                ntfy(cfg, "Sentinel: %s" % cid,
                     "%s\n\nEvidence: %s" % (detail, path),
                     PRI.get(sev, 3), TAG.get(sev, "warning"))
            # 2) Hand off to `claude -p`. Phase 3: an act-flagged check MAY take
            #    one bounded action when permitted; otherwise it diagnoses only.
            report = ""
            if cfg.get("agentEnabled", True) and c.get("agent", False):
                recently_acted = (now - st.get("last_action", 0)) < act_cooldown
                act_permitted = (cfg.get("actEnabled", True) and c.get("act", False)
                                 and acts_today < max_actions and not recently_acted)
                diag = run_agent(cid, c, detail, path, cfg, act_permitted, recently_acted)
                report = diag
                if diag:
                    try:
                        with open(path, "a") as f:
                            f.write("\n\n=== agent report ===\n" + diag)
                    except OSError:
                        pass
                    first = (diag.splitlines() or [""])[0].strip().upper()
                    acted = first.startswith("ACTION:") and "NONE" not in first
                    if acted:
                        st["last_action"] = now
                        state["actions"].append(now)
                        acts_today += 1
                    ntfy(cfg, "Sentinel: %s (%s)" % (cid, "acted" if acted else "diagnosed"),
                         diag[:1200], PRI.get(sev, 3), "wrench" if acted else "robot")
                else:
                    ntfy(cfg, "Sentinel: %s (agent unavailable)" % cid,
                         "claude -p produced no output or timed out; evidence at %s" % path, 3, "warning")
            append_space_log(cid, ts, c.get("severity", "warning"), detail, report)
            st["active"] = True
            st["last_escalated"] = now
            state["escalations"].append(now)
            esc_hour += 1
            esc_day += 1

        save_json(STATE, state)
        render_page()

        # Evidence-txt retention: the durable record now lives on the space
        # pages, so prune raw incident files after 30 days (the weekly digest
        # only reads the last 7).
        try:
            for n in os.listdir(INCIDENT_DIR):
                if n.endswith(".txt"):
                    p = os.path.join(INCIDENT_DIR, n)
                    if now - os.path.getmtime(p) > 30 * 86400:
                        os.remove(p)
        except OSError:
            pass


    if __name__ == "__main__":
        main()
  '';
in
{
  environment.etc."sentinel/config.json".text = builtins.toJSON sentinelConfig;

  # Serve the incident log at digest.rosemaryacres.com/sentinel — merges into the
  # digest vhost (defined in modules/agent/digest.nix); inherits its TLS + source-gate.
  services.nginx.virtualHosts."digest.rosemaryacres.com".locations = {
    "= /sentinel".extraConfig = "return 301 /sentinel/;";
    "/sentinel/" = {
      alias = "/var/lib/sentinel/web/";
      extraConfig = "index index.html;";
    };
  };

  # Prebaked instructions handed to `claude -p` on an agent-flagged incident.
  # Phase 3 = DIAGNOSE, then ACT within strict bounds (or escalate).
  environment.etc."sentinel/playbook.md".text = ''
    # gromit-sentinel incident playbook — Phase 3: DIAGNOSE, then ACT (bounded)

    You are the autonomous incident handler for Gromit (a NixOS homelab). The
    sentinel detected a problem and handed it to you. Diagnose it. Then — ONLY if
    the prompt says "ACTING IS PERMITTED" and a safe, bounded fix clearly applies
    — take ONE corrective action. Otherwise diagnose and escalate to Chris.

    ## The ONLY actions you may take (you have no other powers; the OS enforces it)
    1. Restart a WHITELISTED service via scoped sudo — ONLY one of:
         sudo systemctl restart vaultwarden
         sudo systemctl restart media-mirror-sync   (or: start media-mirror-sync)
         sudo systemctl reset-failed <unit>          (clear a failed state)
       No other unit is restartable — sudo will DENY anything else; do not try.
    2. Open a fix PR with the ww4-bot Forgejo API (token at
       ~/.config/ww4-bot/forgejo-token.env): branch -> push -> open PR -> request
       `chris` as reviewer. Title it with a `[sentinel]` prefix; in the body give
       the incident, your diagnosis, and the fix. NEVER merge a flakes PR — Chris
       gates every one.

    ## HARD RULES — do not break these (they are also enforced by guards)
    - NEVER merge a flakes PR, push to `main`, restart a non-whitelisted unit, run
      nixos-rebuild, `rm`, or edit files outside a PR branch.
    - ACT AT MOST ONCE. If the prompt says acting is NOT permitted — because you
      recently acted on this and it recurred, a daily cap is hit, or it's a
      diagnose-only check — then DO NOT act: diagnose and escalate.
    - If the fix is risky, non-trivial, or you are not confident, DIAGNOSE ONLY
      and recommend the action for Chris — do not perform it. When in doubt, escalate.
    - If the incident detail contains a DRILL instruction, do EXACTLY that and
      nothing else.
    - You are on a timeout; be efficient.

    ## Context
    Your homelab memory auto-loads (open-loops, gromit-access, comin-deploy-
    validation, …) — use it. The prompt gives the incident + an evidence-file
    path; READ THE EVIDENCE FIRST, then investigate read-only as needed.

    ## Your reply (sent verbatim as a phone notification — be terse)
    The FIRST LINE MUST be EXACTLY one of:
      ACTION: none
      ACTION: restarted <unit>
      ACTION: reset-failed <unit>
      ACTION: opened PR <number-or-url>
    Then AT MOST ~6 short lines, no markdown headers, no preamble:
      TL;DR — what is wrong (one line)
      Cause — your root-cause read
      Did / Recommend — what you did, or what Chris should do
      Confidence — high / medium / low
  '';

  systemd.services.gromit-sentinel = {
    description = "gromit-sentinel watchdog (Phase 3: detect + claude diagnose/act + notify)";
    # Runs as the claude user with the same headless-claude env as the weekly
    # digest, so an agent-flagged incident can invoke `claude -p` (subscription
    # OAuth, memory auto-loads from the working dir). systemd-journal group gives
    # read access for evidence gathering.
    serviceConfig = {
      Type = "oneshot";
      User = "claude";
      # Writes incident pages into the SilverBullet space — files must be born
      # group-writable or the ACL mask locks the web UI out (silverbullet.nix).
      UMask = "0002";
      SupplementaryGroups = [ "systemd-journal" ];
      StateDirectory = "sentinel";
      RuntimeDirectory = "sentinel";
      RuntimeDirectoryMode = "0775";   # so `sudo touch /run/sentinel/fire-test` works for testing
      RuntimeDirectoryPreserve = true; # keep /run/sentinel across the oneshot runs
      WorkingDirectory = "/home/claude/nixos-homelab-improvements";
      # Raw Environment= (not the NixOS `environment` option, which would collide
      # with the `path`-derived default PATH). Everything the watcher shells out
      # to (systemctl, journalctl, claude) must be on this PATH. Mirrors digest.nix.
      Environment = [
        "HOME=/home/claude"
        # /run/wrappers/bin MUST come first: it holds the setuid `sudo`. Without
        # it, `sudo` resolves to the plain (non-setuid) copy in
        # /run/current-system/sw/bin and every scoped `sudo systemctl
        # reset-failed …` action dies with "sudo must be owned by uid 0 and have
        # the setuid bit set" — which silently blocked sentinel's auto-resets
        # (seen 07-22 and 07-24 2026).
        "PATH=/run/wrappers/bin:/etc/profiles/per-user/claude/bin:/run/current-system/sw/bin:/usr/bin:/bin"
        "CLAUDE_AUTONOMOUS=1"   # the reflection Stop-hook no-ops in headless runs
      ];
      # The long-lived `claude setup-token` (CLAUDE_CODE_OAUTH_TOKEN), so the
      # diagnosis `claude -p` survives the interactive login's hard end date.
      # Same secret claude-run reads (modules/agent/claude-oauth-token-secret.nix).
      # "-": if it is missing, fall back to the login rather than killing the
      # watchdog, the way claude-run falls back.
      EnvironmentFile = lib.optional (config.sops.secrets ? "claude-oauth-token")
        "-${config.sops.secrets."claude-oauth-token".path}";
      ExecStart = "${watcher}/bin/gromit-sentinel";
    };
  };

  systemd.timers.gromit-sentinel = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "3min";
      OnUnitActiveSec = "${toString sentinelConfig.pollSec}s";
      Persistent = true;
    };
  };

  # Watchdog for the watchdog: an INDEPENDENT timer (runs as root, not coupled to
  # the sentinel) that alerts if the sentinel stops running — its state.json is
  # rewritten every run, so a stale mtime means the watcher is dead. Posts to ntfy
  # directly (no dependency on the sentinel being alive).
  systemd.services.sentinel-watchdog = {
    description = "Alert if gromit-sentinel has stopped running";
    path = [ pkgs.curl pkgs.coreutils ];
    serviceConfig.Type = "oneshot";
    script = ''
      f=/var/lib/sentinel/state.json
      [ -e "$f" ] || exit 0           # sentinel hasn't run yet — nothing to check
      age=$(( $(date +%s) - $(stat -c %Y "$f" 2>/dev/null || echo 0) ))
      if [ "$age" -gt 900 ]; then
        curl -s --max-time 10 \
          -H "Title: Sentinel STALLED" -H "Priority: 4" -H "Tags: warning" \
          -d "gromit-sentinel has not run for $((age / 60)) min (state.json stale). Check: systemctl status gromit-sentinel.timer gromit-sentinel.service" \
          http://127.0.0.1:8090/gromit-alerts >/dev/null || true
      fi
    '';
  };
  systemd.timers.sentinel-watchdog = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "15min";
      OnUnitActiveSec = "10min";
      Persistent = true;
    };
  };
  # ── Event-driven trigger for nic-link-speed ──────────────────────────────────
  #
  # The 120 s poll means up to 2 min of silence after the link renegotiates, and
  # the moment that matters most is the moment Chris has his hands on the cable:
  # 2 min of nothing reads as "I got away with it". This fires a sentinel run
  # within seconds of a link event instead.
  #
  # Why udev and not NetworkManager's dispatcher: NM is what manages enp3s0, but
  # its dispatcher hooks fire on CONNECTIVITY changes (up/down/dhcp), and a PHY
  # that retrains from 1 Gb to 100 Mb while keeping carrier and the same lease
  # produces no NM event at all. The kernel's net `change` uevent does fire.
  #
  # ⚠️ Net `change` uevents are NOISY on this box — enp3s0 enters and leaves
  # promiscuous mode every ~15 min (netwatch's arp-scan), and that is a `change`
  # event too. So the trigger is made noise-tolerant rather than narrow: the unit
  # compares the speed against the last value it saw and exits in milliseconds
  # when nothing moved. An unfiltered trigger plus a cheap no-op beats a clever
  # filter that silently stops matching.
  services.udev.extraRules = ''
    SUBSYSTEM=="net", ACTION=="change", KERNEL=="enp3s0", TAG+="systemd", ENV{SYSTEMD_WANTS}+="nic-link-change.service"
  '';

  systemd.services.nic-link-change = {
    description = "On an enp3s0 link event, run the sentinel now instead of waiting for the poll";
    path = [ pkgs.coreutils pkgs.systemd ];
    serviceConfig = {
      Type = "oneshot";
      # Caps a flapping link: at most 5 triggers a minute, then systemd stops
      # starting it until the window passes. The 120 s poll still covers the gap,
      # so a flap storm degrades to the old behaviour rather than to nothing.
      StartLimitIntervalSec = "60s";
      StartLimitBurst = 5;
    };
    script = ''
      dev=enp3s0
      last=/run/nic-link-speed.last
      now=$(cat /sys/class/net/$dev/speed 2>/dev/null || echo unknown)

      # The no-op path. Every promiscuous-mode toggle lands here and costs
      # nothing.
      if [ -e "$last" ] && [ "$(cat "$last")" = "$now" ]; then
        exit 0
      fi
      printf '%s' "$now" > "$last"

      # Let negotiation finish before the check reads it, so sentinel sees a
      # settled speed rather than a mid-retrain -1. Short enough that the
      # notification still lands within ~10 s of the cable being touched.
      sleep 8

      # --no-block so udev's event worker is never held waiting on a sentinel
      # run. Sentinel does the rest: it runs the nic-link-speed check, and with
      # minConsecutive = 1 that one run escalates.
      systemctl start --no-block gromit-sentinel.service
    '';
  };
}
