# dns-intercept — a TEST harness, run by hand, for answering the house's DNS
# from Blocky by intercepting the Spectrum router's OWN upstream queries.
#
# Why (2026-12-15): the fiber was dark 00:37–07:35 and no local name resolved,
# even though Blocky answered correctly all night. The Spectrum (Askey) router
# hands every client itself as DNS and will not forward to a LAN resolver
# (services/blocky.nix, verified 2026-07-06), so Blocky only ever served the
# two devices set to it by hand. The router WILL forward to whatever its
# upstream appears to be, in plain DNS, across its WAN. So: put gromit in the
# middle of that wire and answer.
#
# How it is wired for the test (switch = USW-Lite-16-PoE, see the HA notes):
#   ONT ── port 11 (VLAN 4000) ──┐
#                                ├── port 4 trunk ── enp6s0u1 (VLAN 3 native = IoT, unchanged)
#   router WAN ── port 12 (VLAN 4001) ┘                 dnsx-ont   (4000, tagged)
#                                                       dnsx-askey (4001, tagged)
#   gromit bridges dnsx-ont <-> dnsx-askey transparently (no IP, no NAT; the
#   router still gets its public lease from Spectrum), then lifts the router's
#   :53 out of the bridge, answers it from Blocky, and lets everything else pass.
#
# NOTHING HERE RUNS ON ITS OWN. Deploying this adds a command, a sudo grant
# and two NetworkManager exclusions; no interface exists until `dns-intercept
# bridge-up`, and a reboot drops everything. Until the switch moves port 12 to
# VLAN 4001, the bridge carries nothing.
#
# Verified before deploy (2026-12-15) in a namespace replica of the path
# (veth "switch", 802.1Q on a parent NIC, br_netfilter on and FORWARD=DROP like
# gromit): pass-through works, interception returns the split-horizon answer,
# answers keep coming with the ONT side dark, the timed outage restores by
# itself, and `off` leaves no rule, route or interface behind.
#
# ⚠️ The one thing a sandbox cannot show: whether the real router keeps
# answering its LAN when it decides it has "no internet". That is the test.
{ config, pkgs, ... }:

let
  dnsIntercept = pkgs.writeShellApplication {
    name = "dns-intercept";
    runtimeInputs = [
      pkgs.iproute2
      config.networking.firewall.package   # same iptables backend as the firewall
      pkgs.nftables
      pkgs.dnsutils
      pkgs.blocky
      pkgs.procps
      pkgs.gawk
      pkgs.gnugrep
      pkgs.coreutils
      pkgs.systemd
    ];
    text = builtins.readFile ./dns-intercept/dns-intercept.sh;
  };
in
{
  environment.systemPackages = [ dnsIntercept ];

  # The test interfaces are created by hand; NetworkManager must never try to
  # DHCP or autoconfigure on them (gromit has to stay invisible on that wire).
  networking.networkmanager.unmanaged = [
    "interface-name:dnsx-*"
    "interface-name:br-dnsx"
  ];
}
