# internet-usage: how much of the house's (unmetered) Spectrum connection is used,
# and by whom.
#
# THE MODEL (agreed with Chris 2026-11-29):
#
#   total            = the house switch port the ONT plugs into. Every byte of
#                      internet traffic, wired and Spectrum Wi-Fi alike, crosses
#                      it once Chris recables ONT -> switch -> Spectrum router
#                      WAN through an isolated VLAN. Read over SNMP (snmp.nix).
#   gromit self      = this module: bytes between gromit (including its
#                      containers, e.g. qBittorrent behind gluetun) and the
#                      INTERNET, counted on gromit itself.
#   IoT segment      = this module: bytes the IoT segment (enp6s0u1, the Kindle
#                      AP and the mini split) sends to and gets from the
#                      internet THROUGH gromit.
#   everything else  = total - the above. In the dashboard, not here.
#
# WHY COUNT ON THE HOST and not subtract gromit's switch port: that port also
# carries LAN traffic. A phone on the Spectrum Wi-Fi playing Jellyfin from
# gromit crosses gromit's port and the router port, never the internet. Gromit's
# port sent 7.25 TB in the 30 days to 2026-11-29; an unknown share of it is local
# streaming, and subtracting it from the internet total can go negative.
#
# HOW: a separate nftables table holding four named counters and nothing else.
# Its chains have policy accept and no verdicts, so they cannot drop, accept for,
# or reorder anything the real firewall does. The firewall here is iptables
# (nf_tables backend, `iptables -V` 2026-11-29), and a packet must pass EVERY
# base chain on a hook, so an extra accept-only table is invisible to it. This
# is deliberately NOT `networking.nftables.enable`, which would replace the
# iptables firewall that kindle-segment.nix is written against.
#
# Priority -150: after conntrack (-200), so de-NATed replies already carry their
# real addresses, and before the filter chains (0), so a packet the firewall
# later drops is still counted. It crossed the WAN, which is what the total
# measures.
#
# "Internet" = any address outside `nonPublic4` / `nonPublic6`. Tailscale's own
# 100.64.0.0/10 and fd7a:115c:a1e0::/48 are excluded, but WireGuard packets to
# peers' and DERP's PUBLIC addresses are counted, because they are internet
# traffic.
#
# KNOWN SKEW (small): nftables counts IP bytes; the switch counts Ethernet
# frames (+14-18 bytes header/FCS per packet). So "everything else" reads a
# percent or two high. Not worth correcting for a household usage figure.
#
# COUNTERS RESET when the table is reloaded (a boot, or a deploy that changes
# this file). That is a counter reset to Prometheus, which increase()/rate()
# already handle. Same reasoning as user-unit-metrics.nix.
#
# Reusable: Wallace can import this with iotIface = null (class="self" only). Not
# wired there yet: Wallace has no Prometheus scrape from gromit, so its numbers
# would have nowhere to go. That is its own change.
{ config, lib, pkgs, ... }:

let
  cfg = config.services.internetUsage;
  textfileDir = "/var/lib/node-exporter-textfile";
  table = "internet_usage";

  nonPublic4 = [
    "0.0.0.0/8" "10.0.0.0/8" "100.64.0.0/10" "127.0.0.0/8" "169.254.0.0/16"
    "172.16.0.0/12" "192.168.0.0/16" "224.0.0.0/4" "240.0.0.0/4"
  ];
  nonPublic6 = [
    "::/127"              # unspecified + loopback
    "fc00::/7"            # ULA (includes Tailscale's fd7a:115c:a1e0::/48)
    "fe80::/10"           # link-local
    "ff00::/8"            # multicast
  ];

  up = cfg.uplink;
  iot = cfg.iotIface;

  # One rule per family. `${dir}addr != @set` = the far end is on the internet.
  pair = dir: match: counter: ''
        ${match} ip ${dir}addr != @nonpublic4 counter name "${counter}"
        ${match} ip6 ${dir}addr != @nonpublic6 counter name "${counter}"
  '';

  ruleset = pkgs.writeText "internet-usage.nft" ''
    # Idempotent reload: create-if-missing, delete, recreate. One transaction.
    table inet ${table}
    delete table inet ${table}
    table inet ${table} {
      counter self_rx { }
      counter self_tx { }
      ${lib.optionalString (iot != null) ''
      counter iot_rx { }
      counter iot_tx { }
      ''}
      set nonpublic4 {
        type ipv4_addr; flags interval
        elements = { ${lib.concatStringsSep ", " nonPublic4} }
      }
      set nonpublic6 {
        type ipv6_addr; flags interval
        elements = { ${lib.concatStringsSep ", " nonPublic6} }
      }

      # gromit itself.
      chain input {
        type filter hook input priority -150; policy accept;
    ${pair "s" ''iifname "${up}"'' "self_rx"}
      }
      chain output {
        type filter hook output priority -150; policy accept;
    ${pair "d" ''oifname "${up}"'' "self_tx"}
      }

      # Routed through gromit: its containers (docker/podman bridges) count as
      # gromit; the IoT segment is its own class.
      chain forward {
        type filter hook forward priority -150; policy accept;
    ${if iot == null then ''
    ${pair "d" ''oifname "${up}"'' "self_tx"}
    ${pair "s" ''iifname "${up}"'' "self_rx"}
    '' else ''
    ${pair "d" ''iifname "${iot}" oifname "${up}"'' "iot_tx"}
    ${pair "s" ''iifname "${up}" oifname "${iot}"'' "iot_rx"}
    ${pair "d" ''iifname != "${iot}" oifname "${up}"'' "self_tx"}
    ${pair "s" ''iifname "${up}" oifname != "${iot}"'' "self_rx"}
    ''}
      }
    }
  '';

  nft = "${pkgs.nftables}/bin/nft";
  jq = "${pkgs.jq}/bin/jq";

  # Counter name "self_rx" -> {class="self",direction="rx"}.
  exportScript = pkgs.writeShellScript "internet-usage-export" ''
    set -u
    ${pkgs.coreutils}/bin/mkdir -p ${textfileDir}
    # Atomic publish: one malformed .prom file makes node_exporter drop EVERY
    # textfile metric (see qbit-seed-guard.nix / user-unit-metrics.nix).
    tmp=$(${pkgs.coreutils}/bin/mktemp "${textfileDir}/.internet-usage.prom.XXXXXX") || exit 0
    trap '${pkgs.coreutils}/bin/rm -f "$tmp"' EXIT
    {
      echo "# HELP internet_bytes_total Bytes exchanged with internet (non-private) addresses, counted on this host."
      echo "# TYPE internet_bytes_total counter"
      echo "# HELP internet_packets_total Packets exchanged with internet (non-private) addresses, counted on this host."
      echo "# TYPE internet_packets_total counter"
      echo "# HELP internet_usage_table_present 1 if the counting nftables table is loaded."
      echo "# TYPE internet_usage_table_present gauge"
      # A missing table is reported as 0, never as zero bytes: zero bytes would
      # read as "nothing used" when the truth is "nothing counted".
      if json=$(${nft} -j list counters table inet ${table} 2>/dev/null); then
        echo "internet_usage_table_present 1"
        printf '%s' "$json" | ${jq} -r --arg host "${cfg.hostLabel}" '
          .nftables[] | select(.counter) | .counter
          | (.name | split("_")) as $p
          | "internet_bytes_total{host=\"\($host)\",class=\"\($p[0])\",direction=\"\($p[1])\"} \(.bytes)",
            "internet_packets_total{host=\"\($host)\",class=\"\($p[0])\",direction=\"\($p[1])\"} \(.packets)"'
      else
        echo "internet_usage_table_present 0"
      fi
    } > "$tmp"
    ${pkgs.coreutils}/bin/chmod 0644 "$tmp"
    ${pkgs.coreutils}/bin/mv -f "$tmp" "${textfileDir}/internet-usage.prom"
  '';
in
{
  options.services.internetUsage = {
    enable = lib.mkEnableOption "internet-only byte counters (nftables) exported to node_exporter";
    uplink = lib.mkOption {
      type = lib.types.str;
      description = "Interface that leads to the internet (towards the house router).";
      example = "enp3s0";
    };
    iotIface = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Interface of a segment this host routes to the internet; counted as class=\"iot\". null = none.";
    };
    hostLabel = lib.mkOption {
      type = lib.types.str;
      default = config.networking.hostName;
      description = "Value of the host label on the exported series.";
    };
  };

  config = lib.mkIf cfg.enable {
    # Exposed for the build-time check in the PR and for `nft -c -f` by hand.
    system.build.internetUsageRuleset = ruleset;

    systemd.services.internet-usage-counters = {
      description = "internet-usage: load the counting-only nftables table";
      wantedBy = [ "multi-user.target" ];
      # Interface names are matched as strings, so this does not need the
      # interfaces to exist yet.
      after = [ "network-pre.target" ];
      restartTriggers = [ ruleset ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${nft} -f ${ruleset}";
        ExecStop = "-${nft} delete table inet ${table}";
      };
    };

    systemd.services.internet-usage-export = {
      description = "internet-usage: export the counters to the node_exporter textfile collector";
      after = [ "internet-usage-counters.service" ];
      serviceConfig = {
        Type = "oneshot";
        # Reading nftables needs CAP_NET_ADMIN. It only reads, and writes one .prom file.
        User = "root";
        ExecStart = exportScript;
      };
    };

    systemd.timers.internet-usage-export = {
      description = "Export internet-usage counters every minute";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "1min";
        OnUnitActiveSec = "1min";
        # A missed sample is a gap, not an event to catch up on.
        Persistent = false;
      };
    };
  };
}
