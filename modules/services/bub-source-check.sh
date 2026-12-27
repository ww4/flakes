#!/usr/bin/env bash
# bub-source-check — is there really something to mirror on bub?
#
# An empty /mnt/fusion on bub (its pool not mounted, say) makes both passes of
# bub-mirror succeed in two seconds with nothing done. That went unnoticed from
# 2026-11-15 to 2026-12-24. Read-only: lists two directories, changes nothing.
#
#   bub-source-check USER HOST PORT PATH SSH_KEY
#
# Prints one line saying what it found. Exit status:
#   0  every expected folder exists and has something in it
#   2  no usable answer: could not connect, log in, or finish the listing
#   3  connected fine, but PATH is missing, empty, or lacks an expected folder
user=${1:?user} host=${2:?host} port=${3:?port} path=${4:?path} key=${5:?ssh key}

# %q-quoted so the path survives the remote shell. The remote side reports in
# words and always exits 0, so a non-zero status can only mean ssh or timeout
# trouble, never "the folder is empty".
remote="cd $(printf '%q' "$path") 2>/dev/null || { echo NODIR; exit 0; }
[ -n \"\$(ls -A . 2>/dev/null | head -n 1)\" ] || { echo EMPTY; exit 0; }
for d in Movies 'TV Shows'; do
  [ -n \"\$(ls -A \"\$d\" 2>/dev/null | head -n 1)\" ] || { echo \"LACKS \$d\"; exit 0; }
done
echo OK"

# timeout covers what ConnectTimeout does not: a hung filesystem on the far end.
rc=0
answer=$(timeout 120 ssh -i "$key" -p "$port" \
  -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 \
  "$user@$host" "$remote") || rc=$?

if [ "$rc" -ne 0 ]; then
  echo "could not check $host:$path (ssh exit $rc; 255 = connect or login failed, 124 = timed out)"
  exit 2
fi
case "$answer" in
  OK) echo "$host:$path has content" ;;
  NODIR) echo "connected to $host, but $path does not exist or cannot be opened"; exit 3 ;;
  EMPTY) echo "connected to $host, but $path is empty"; exit 3 ;;
  "LACKS "*) echo "connected to $host, but $path has no files under '${answer#LACKS }'"; exit 3 ;;
  *) echo "could not check $host:$path (unexpected answer from the remote shell)"; exit 2 ;;
esac
