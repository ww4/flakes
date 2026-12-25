#!/usr/bin/env bash
# Is a forum upgrade due? Read-only, public sources only. Prints SECURITY, ROUTINE, NONE or CANNOT-TELL.
set -euo pipefail
trap 'echo "CANNOT-TELL (line $LINENO)"' ERR
page=$(curl -fsS -m 30 https://forum.driveonwood.com/)
sha=$(grep -oE 'version [0-9a-f]{40}' <<<"$page" | head -1 | cut -d' ' -f2); [ -n "$sha" ]
built=$(curl -fsS -m 30 "https://api.github.com/repos/discourse/discourse/commits/$sha" | jq -er .commit.committer.date)
adv=$(curl -fsS -m 30 'https://api.github.com/repos/discourse/discourse/security-advisories?per_page=100&sort=published&direction=desc')
n=$(jq -er --arg b "$built" 'if type=="array" then [.[]|select(.published_at>$b)]|length else error("not a list") end' <<<"$adv")
hi=$(jq -r --arg b "$built" '[.[]|select(.published_at>$b and (.severity=="high" or .severity=="critical"))]|length' <<<"$adv")
age=$(( ($(date +%s) - $(date -d "$built" +%s)) / 86400 ))
echo "running build of $built (${age} days old); advisories published since: $n, high or critical: $hi"
if [ "$n" -gt 0 ]; then echo SECURITY; elif [ "$age" -ge 30 ]; then echo ROUTINE; else echo NONE; fi
