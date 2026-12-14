# Wake-on-LAN for wallace, so gromit (or anything on the house LAN) can wake it
# from sleep with a magic packet, and Chris can let it sleep when it's idle.
#
# Why (2026-12-13): the Refoss clamp on the network-closet circuit measured
# wallace idling at ~153 W (a Steam/gamescope session holding the RX 580's
# memory clock up). Asleep it's a few watts. Sleep was impractical only
# because nothing could wake it remotely: enp42s0 had WoL off
# (/sys/class/net/enp42s0/device/power/wakeup = disabled).
#
# Two layers, because NetworkManager owns this interface:
#   - the systemd .link file (networking.interfaces.*.wakeOnLan) sets WoL when
#     udev brings the NIC up;
#   - NetworkManager's per-connection default re-applies "magic" whenever it
#     activates the wired connection. (That NM would otherwise reset the
#     udev setting is assumed, untested; this layer is cheap insurance.)
#
# Wake it from gromit:  nix run nixpkgs#wakeonlan -- d8:bb:c1:0d:19:c7
#
# Waking from full power-off (S5) also needs the BIOS option, usually named
# "Wake on LAN" / "Power On By PCI-E", and ErP off. Sleep (S3) normally works
# without it. Not verified on this board yet.
{ ... }:
{
  networking.interfaces."enp42s0".wakeOnLan.enable = true;

  # NM's [connection] defaults; 64 = magic packet (NM_SETTING_WIRED_WAKE_ON_LAN_MAGIC).
  networking.networkmanager.settings.connection."ethernet.wake-on-lan" = 64;
}
