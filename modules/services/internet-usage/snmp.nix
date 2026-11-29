# internet-usage, part 2: the house TOTAL, from the house switch's port counters.
#
# The house USW-Lite-16-PoE (LLDP from gromit 2026-11-29: SysName
# USW-Lite-16-PoE, MgmtIP 192.168.1.182, gromit on Port 13) is managed by the
# BROADLINC UniFi controller. Chris's part, by hand in that controller:
#   1. a VLAN-only ("Third-party Gateway") network on ports 11 and 12,
#      Native VLAN = that network, Tagged = Block All;
#   2. recable ONT -> port 11, port 12 -> Spectrum router WAN.
#      (Port 15 is Wallace; port 16 is the switch's uplink to the Spectrum
#      router's LAN side; gromit's IoT NIC enp6s0u1 is port 4, native VLAN 3,
#      with the IoT AP on port 3.)
#   3. Settings -> System -> Advanced -> SNMP: enable v1/v2c with a community.
# Until step 3, NOTHING ANSWERS and this job's `up` is 0. That is expected. No
# alert keys on `up` here (Grafana alerting watches unit failures and textfile
# staleness), and snmp_exporter itself stays running whether or not the switch
# answers, so this cannot fail-loop or page anyone.
#
# Port 11's ifHCInOctets = bytes INTO the switch FROM the ONT = DOWNLOAD;
# ifHCOutOctets = UPLOAD. 64-bit HC counters, because a gigabit link wraps the
# 32-bit ifInOctets in about 34 s.
#
# The community string is sops secret `snmp-house-switch`, one line
# `SNMP_COMMUNITY=...`. The encrypted file is committed with the value
# PLACEHOLDER, so setting it is an EDIT (`sops secrets/snmp-house-switch.yaml`),
# not a create. With the placeholder, the exporter asks the switch with the
# wrong community and gets no reply: the same harmless `up 0` as above.
#
# ⚠️ NOT the NixOS module's `environmentFile` + `${SNMP_COMMUNITY}` route.
# snmp_exporter 0.30.1's --config.expand-environment-variables does NOT expand
# the v2c `community` field. Tested 2026-11-29 against a local snmpd: a literal
# community scraped fine; the same config with ${SNMP_COMMUNITY} and the
# variable set timed out, i.e. the switch would have been asked with the
# literal text "${SNMP_COMMUNITY}". So the config is rendered at service start
# instead: the template (community "@COMMUNITY@") is built and dry-run-checked
# here, and ExecStartPre fills the value in from a systemd credential into the
# service's private RuntimeDirectory. The value never reaches the Nix store.
{ config, lib, pkgs, ... }:

let
  # The switch's management address. From LLDP, not from a DHCP reservation
  # anyone has confirmed: if it moves, `up` drops to 0 and the dashboard shows a
  # gap. Re-read it with `sudo netdiag-priv lldp`.
  switchAddr = "192.168.1.182";
  exporterPort = 9116;

  ifXTable = "1.3.6.1.2.1.31.1.1.1";
  lookups = [
    { labels = [ "ifIndex" ]; labelname = "ifName";  oid = "${ifXTable}.1";  type = "DisplayString"; }
    { labels = [ "ifIndex" ]; labelname = "ifAlias"; oid = "${ifXTable}.18"; type = "DisplayString"; }
  ];
  indexes = [{ labelname = "ifIndex"; type = "gauge"; }];
  metric = name: oid: type: help: { inherit name oid type help indexes lookups; };

  template = pkgs.writeText "snmp-exporter-template.json" (builtins.toJSON snmpConfig);

  # The upstream module's own check needs a store path; ours is rendered at
  # runtime, so check the TEMPLATE here (a placeholder community is valid
  # config) and hang it on system.checks so a bad config fails the build.
  checked = pkgs.runCommand "snmp-exporter-template-checked" {
    nativeBuildInputs = [ pkgs.prometheus-snmp-exporter ];
  } ''
    snmp_exporter --dry-run --config.file ${template}
    touch $out
  '';

  rendered = "/run/prometheus-snmp-exporter/snmp.yml";

  # Runs as the exporter's DynamicUser. Reads the credential systemd copied in,
  # takes the value after SNMP_COMMUNITY=, writes a 0600 config. Fails (so the
  # unit fails, which the unit-failure alert reports) only if the secret is
  # missing or malformed: a real misconfiguration, not the switch being silent.
  render = pkgs.writeShellScript "snmp-exporter-render" ''
    set -eu
    line=$(${pkgs.gnugrep}/bin/grep -m1 '^SNMP_COMMUNITY=' "$CREDENTIALS_DIRECTORY/community")
    value=''${line#SNMP_COMMUNITY=}
    [ -n "$value" ]
    umask 077
    ${pkgs.jq}/bin/jq --arg c "$value" '.auths.house_v2.community = $c' ${template} > ${rendered}.tmp
    ${pkgs.coreutils}/bin/mv -f ${rendered}.tmp ${rendered}
  '';

  snmpConfig = {
      auths.house_v2 = {
        community = "@COMMUNITY@";
        version = 2;
      };
      modules.if_hc = {
        # Short, so an absent switch costs one quick failed scrape, not a hang.
        timeout = "5s";
        retries = 1;
        walk = [
          "${ifXTable}.1" "${ifXTable}.6" "${ifXTable}.10"
          "${ifXTable}.15" "${ifXTable}.18" "1.3.6.1.2.1.2.2.1.8"
        ];
        metrics = [
          (metric "ifHCInOctets"  "${ifXTable}.6"  "counter" "Octets received on the interface (64-bit).")
          (metric "ifHCOutOctets" "${ifXTable}.10" "counter" "Octets sent on the interface (64-bit).")
          (metric "ifHighSpeed"   "${ifXTable}.15" "gauge"   "Interface speed in Mb/s.")
          (metric "ifOperStatus"  "1.3.6.1.2.1.2.2.1.8" "gauge" "Operational status: 1 up, 2 down, 7 lowerLayerDown.")
        ];
      };
  };
in
{
  sops.secrets."snmp-house-switch" = {
    sopsFile = ../../../secrets/snmp-house-switch.yaml;
    key = "snmp-house-switch";
    # Read by systemd (root) for LoadCredential; the exporter runs as a
    # DynamicUser and only sees its private copy.
    owner = "root";
    mode = "0400";
  };

  services.prometheus.exporters.snmp = {
    enable = true;
    listenAddress = "127.0.0.1";
    port = exporterPort;
    configurationPath = rendered;
    # The rendered file only exists at runtime; the template is checked above.
    enableConfigCheck = false;
  };

  systemd.services.prometheus-snmp-exporter = {
    restartTriggers = [ template ];
    serviceConfig = {
      LoadCredential = [ "community:${config.sops.secrets."snmp-house-switch".path}" ];
      RuntimeDirectory = "prometheus-snmp-exporter";
      RuntimeDirectoryMode = "0700";
      ExecStartPre = [ render ];
    };
  };

  system.checks = [ checked ];

  services.prometheus.scrapeConfigs = [{
    job_name = "snmp-house-switch";
    scrape_interval = "1m";
    scrape_timeout = "20s";
    metrics_path = "/snmp";
    params = { module = [ "if_hc" ]; auth = [ "house_v2" ]; };
    static_configs = [{
      targets = [ switchAddr ];
      labels.device = "house-switch";
    }];
    relabel_configs = [
      { source_labels = [ "__address__" ]; target_label = "__param_target"; }
      { source_labels = [ "__param_target" ]; target_label = "instance"; }
      { target_label = "__address__"; replacement = "127.0.0.1:${toString exporterPort}"; }
    ];
  }];

  # The dashboard combines this job with the host counters from default.nix.
  # A named folder, not General: provisioned dashboards in General can't be
  # embedded anonymously (see homelab-modules monitoring/default.nix).
  services.grafana.provision.dashboards.settings.providers = [{
    name = "internet-usage";
    type = "file";
    folder = "Network";
    disableDeletion = true;
    options.path = pkgs.runCommand "internet-usage-dashboards" { } ''
      mkdir -p $out
      ln -s ${./dashboard.json} $out/internet-usage.json
    '';
  }];
}
