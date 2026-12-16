# dns-intercept — put gromit INLINE between the ONT and the Spectrum router as
# a transparent bridge, then (optionally) answer the router's own upstream DNS
# from Blocky. A TEST harness for the 2026-12-15 offline-DNS work: nothing here
# runs at boot, and every step has an inverse. See ../dns-intercept.nix.
#
#   dns-intercept bridge-up      VLAN ifaces + bridge; pure pass-through
#   dns-intercept intercept-on   answer the router's :53 from Blocky
#   dns-intercept intercept-off  back to pass-through
#   dns-intercept outage [MIN]   cut the ONT side for MIN minutes (default 5),
#                                probing DNS every 15 s; RESTORES ITSELF
#   dns-intercept restore        end an outage now
#   dns-intercept off            tear everything down (bridge too)
#   dns-intercept status         what is up, counters, a live probe
#
# Environment (defaults are gromit's; the sandbox test overrides them):
#   DNSX_PARENT     NIC carrying both tagged VLANs     (enp6s0u1)
#   DNSX_VID_ONT    VLAN the ONT sits on               (4000)
#   DNSX_VID_ASKEY  VLAN the router's WAN is moved to  (4001)
#   DNSX_ONT / DNSX_ASKEY  pre-existing port names; when set, no VLANs are made
#   DNSX_SERVER     where intercepted queries go      (127.0.0.1:53 = Blocky)
#   DNSX_ROUTER     router LAN address to probe       (192.168.1.1)
#   DNSX_NOUNITS=1  run the forwarder/restore inline instead of as systemd units
#   DNSX_RUN        state dir (/run/dns-intercept)
set -euo pipefail

PARENT=${DNSX_PARENT:-enp6s0u1}
VID_ONT=${DNSX_VID_ONT:-4000}
VID_ASKEY=${DNSX_VID_ASKEY:-4001}
ONT=${DNSX_ONT:-dnsx-ont}
ASKEY=${DNSX_ASKEY:-dnsx-askey}
MAKE_VLANS=1; [ -n "${DNSX_ONT:-}" ] && MAKE_VLANS=0
SERVER=${DNSX_SERVER:-127.0.0.1:53}
ROUTER=${DNSX_ROUTER:-192.168.1.1}
BR=br-dnsx
LOCAL=192.0.2.53     # TEST-NET-1: the address intercepted queries are redirected to
PORT=5300            # the forwarder listens here, bound to $LOCAL only (Blocky owns *:53)
TABLE=153
RUN=${DNSX_RUN:-/run/dns-intercept}
SELF=$(readlink -f "$0")   # absolute, so a timer can call it back
PROBE_NAMES="jellyfin.rosemaryacres.com google.com"

say() { printf '[dns-intercept] %s\n' "$*"; }
die() { say "ERROR: $*"; exit 1; }
have() { ip link show "$1" >/dev/null 2>&1; }
noipv6() { sysctl -qw "net.ipv6.conf.$1.disable_ipv6=1" 2>/dev/null || true; }
# Insert a rule only if it is not already there (idempotent).
ipt() { local t=$1; shift; local c=$1; shift; iptables -t "$t" -C "$c" "$@" 2>/dev/null || iptables -t "$t" -I "$c" 1 "$@"; }
ip6t() { local c=$1; shift; ip6tables -C "$c" "$@" 2>/dev/null || ip6tables -I "$c" 1 "$@"; }
iptd() { local t=$1; shift; while iptables -t "$t" -D "$@" 2>/dev/null; do :; done; }
ip6td() { while ip6tables -D "$@" 2>/dev/null; do :; done; }

probe() {
  local n ans
  for n in $PROBE_NAMES; do
    ans=$(dig +time=3 +tries=1 +short "@$ROUTER" "$n" A 2>&1 | head -3 | tr '\n' ' ') || true
    printf '%s  @%s  %-28s -> %s\n' "$(date '+%H:%M:%S')" "$ROUTER" "$n" "${ans:-(no answer)}"
  done
}

bridge_up() {
  if [ "$MAKE_VLANS" = 1 ]; then
    have "$PARENT" || die "parent NIC $PARENT not found"
    have "$ONT"   || ip link add link "$PARENT" name "$ONT"   type vlan id "$VID_ONT"
    have "$ASKEY" || ip link add link "$PARENT" name "$ASKEY" type vlan id "$VID_ASKEY"
  fi
  have "$BR" || ip link add "$BR" type bridge stp_state 0 forward_delay 0
  # gromit must be INVISIBLE on these wires: no v6 autoconf, no RS, no DAD.
  noipv6 "$ONT"; noipv6 "$ASKEY"; noipv6 "$BR"
  ip link set "$ONT" master "$BR"; ip link set "$ASKEY" master "$BR"
  ip link set "$ONT" up; ip link set "$ASKEY" up; ip link set "$BR" up
  # br_netfilter is on (docker), so bridged frames traverse FORWARD, whose
  # policy here is docker's DROP. Let the bridge forward, first in the chain.
  ipt filter FORWARD -i "$BR" -o "$BR" -j ACCEPT
  ip6t FORWARD -i "$BR" -o "$BR" -j ACCEPT
  say "bridge up: $ONT (VLAN $VID_ONT) <-> $ASKEY (VLAN $VID_ASKEY), pass-through only"
}

intercept_on() {
  have "$BR" || die "bridge is not up; run: $SELF bridge-up"
  local mac; mac=$(ip -br link show "$ASKEY" | awk '{print $3}')
  mkdir -p "$RUN"
  ip addr replace "$LOCAL/32" dev "$ASKEY"
  # The router's WAN address has no route via $ASKEY in the main table, so
  # reverse-path filtering would drop its queries. Off on this port only.
  sysctl -qw "net.ipv4.conf.$ASKEY.rp_filter=0"
  # 1. L2: lift the router's DNS out of the bridge into the IP stack. Rewrite
  #    the dst MAC to ours so IP accepts it. Also lift frames already addressed
  #    to us (ARP replies to our own resolution of the router's WAN address),
  #    otherwise they land on the bridge device and the neighbour never resolves.
  nft -f - <<NFT
table bridge dnsx
delete table bridge dnsx
table bridge dnsx {
  chain pre {
    type filter hook prerouting priority -300; policy accept;
    iifname "$ASKEY" ether type ip udp dport 53 meta pkttype set host meta broute set 1 counter
    iifname "$ASKEY" ether type ip tcp dport 53 meta pkttype set host meta broute set 1 counter
    iifname "$ASKEY" ether daddr $mac meta broute set 1 counter
  }
}
NFT
  # 2. L3: redirect to the forwarder on $LOCAL:$PORT, and accept it.
  ipt nat PREROUTING -i "$ASKEY" -p udp --dport 53 -j DNAT --to-destination "$LOCAL:$PORT"
  ipt nat PREROUTING -i "$ASKEY" -p tcp --dport 53 -j DNAT --to-destination "$LOCAL:$PORT"
  ipt filter INPUT -i "$ASKEY" -d "$LOCAL" -p udp --dport "$PORT" -j ACCEPT
  ipt filter INPUT -i "$ASKEY" -d "$LOCAL" -p tcp --dport "$PORT" -j ACCEPT
  # 3. Replies must go back out $ASKEY, not gromit's default route. The
  #    forwarder's socket is bound to $LOCAL, so route by that source address.
  ip rule show | grep -q "lookup $TABLE" || ip rule add from "$LOCAL" table "$TABLE" priority "$TABLE"
  ip route replace default dev "$ASKEY" table "$TABLE"
  # 4. v6 DNS crossing the bridge (the router's v6 resolvers) is refused fast,
  #    so everything falls back to v4 — which is the path we answer.
  ip6t FORWARD -i "$BR" -o "$BR" -p udp --dport 53 -j REJECT
  ip6t FORWARD -i "$BR" -o "$BR" -p tcp --dport 53 -j REJECT --reject-with tcp-reset
  # 5. The answering side: a second, throwaway blocky bound to $LOCAL only (a
  #    bound socket is what makes replies leave with the right source address;
  #    the main Blocky listens on *:53) that hands every query to the main
  #    Blocky. The main Blocky's own upstream is DoT, so it is never
  #    re-intercepted on its way out through the router.
  cat >"$RUN/blocky.yml" <<YML
ports:
  dns: "$LOCAL:$PORT"
upstreams:
  groups:
    default: ["$SERVER"]
  init:
    strategy: fast
caching:
  maxTime: -1m
log:
  level: info
queryLog:
  type: console
YML
  if [ "${DNSX_NOUNITS:-0}" = 1 ]; then
    [ -s "$RUN/fwd.pid" ] && kill "$(cat "$RUN/fwd.pid")" 2>/dev/null || true
    blocky --config "$RUN/blocky.yml" >"$RUN/fwd.log" 2>&1 &
    echo $! >"$RUN/fwd.pid"
  else
    systemctl stop dnsx-forwarder 2>/dev/null || true
    systemd-run --unit=dnsx-forwarder --collect -p DynamicUser=yes -p Restart=on-failure \
      -p ReadOnlyPaths="$RUN" \
      "$(command -v blocky)" --config "$RUN/blocky.yml" >/dev/null
  fi
  sleep 1
  say "intercept ON: router :53 -> $LOCAL:$PORT -> $SERVER"
}

intercept_off() {
  if [ "${DNSX_NOUNITS:-0}" = 1 ]; then
    [ -s "$RUN/fwd.pid" ] && kill "$(cat "$RUN/fwd.pid")" 2>/dev/null || true
  else
    systemctl stop dnsx-forwarder 2>/dev/null || true
  fi
  nft delete table bridge dnsx 2>/dev/null || true
  iptd nat PREROUTING -i "$ASKEY" -p udp --dport 53 -j DNAT --to-destination "$LOCAL:$PORT"
  iptd nat PREROUTING -i "$ASKEY" -p tcp --dport 53 -j DNAT --to-destination "$LOCAL:$PORT"
  iptd filter INPUT -i "$ASKEY" -d "$LOCAL" -p udp --dport "$PORT" -j ACCEPT
  iptd filter INPUT -i "$ASKEY" -d "$LOCAL" -p tcp --dport "$PORT" -j ACCEPT
  while ip rule del from "$LOCAL" table "$TABLE" 2>/dev/null; do :; done
  ip route flush table "$TABLE" 2>/dev/null || true
  ip6td FORWARD -i "$BR" -o "$BR" -p udp --dport 53 -j REJECT
  ip6td FORWARD -i "$BR" -o "$BR" -p tcp --dport 53 -j REJECT --reject-with tcp-reset
  have "$ASKEY" && ip addr del "$LOCAL/32" dev "$ASKEY" 2>/dev/null || true
  say "intercept OFF (bridge, if up, is still passing traffic)"
}

outage() {
  local min=${1:-5}
  case "$min" in ''|*[!0-9]*) die "minutes must be a number";; esac
  [ "$min" -ge 1 ] && [ "$min" -le 30 ] || die "1-30 minutes only"
  have "$ONT" || die "$ONT not up"
  # Arm the restore FIRST, so nothing after this line can leave the house cut.
  if [ "${DNSX_NOUNITS:-0}" = 1 ]; then
    ( sleep "$((min * 60))"; "$SELF" restore ) >/dev/null 2>&1 &
  else
    systemctl stop dnsx-restore.timer dnsx-restore.service 2>/dev/null || true
    systemd-run --unit=dnsx-restore --on-active="${min}m" --timer-property=AccuracySec=1s "$SELF" restore >/dev/null
  fi
  ip link set "$ONT" down
  say "OUTAGE: ONT side DOWN for ${min} min (auto-restore armed). The router keeps its link; it just hears nothing, like 12-15."
  local end=$(( $(date +%s) + min * 60 ))
  while [ "$(date +%s)" -lt "$end" ] && ! ip link show "$ONT" | grep -q 'state UP\|,UP'; do
    probe; sleep 15
  done
}

restore() {
  have "$ONT" && ip link set "$ONT" up
  [ "${DNSX_NOUNITS:-0}" = 1 ] || systemctl stop dnsx-restore.timer 2>/dev/null || true
  say "ONT side UP"
}

off() {
  intercept_off
  restore >/dev/null 2>&1 || true
  iptd filter FORWARD -i "$BR" -o "$BR" -j ACCEPT
  ip6td FORWARD -i "$BR" -o "$BR" -j ACCEPT
  have "$BR" && ip link del "$BR"
  if [ "$MAKE_VLANS" = 1 ]; then
    have "$ONT" && ip link del "$ONT"
    have "$ASKEY" && ip link del "$ASKEY"
  fi
  say "all OFF. If the switch still has the router's WAN on VLAN $VID_ASKEY, the house is OFFLINE until it is moved back to $VID_ONT."
}

status() {
  echo "== links"; for i in "$ONT" "$ASKEY" "$BR"; do ip -br link show "$i" 2>/dev/null || echo "$i: absent"; done
  echo "== bridge fdb (MACs seen per side)"; bridge fdb show br "$BR" 2>/dev/null | grep -v permanent | awk '{print $3, $1}' | sort | uniq -c | head || true
  echo "== intercept"; nft list table bridge dnsx 2>/dev/null | grep counter || echo "off"
  iptables -t nat -L PREROUTING -v -n 2>/dev/null | grep -F "$LOCAL" || true
  echo "== probe"; probe
}

case "${1:-status}" in
  bridge-up) bridge_up ;;
  intercept-on) intercept_on ;;
  intercept-off) intercept_off ;;
  outage) outage "${2:-5}" ;;
  restore) restore ;;
  off) off ;;
  status) status ;;
  probe) probe ;;
  *) die "usage: $SELF {bridge-up|intercept-on|intercept-off|outage [MIN]|restore|off|status|probe}" ;;
esac
