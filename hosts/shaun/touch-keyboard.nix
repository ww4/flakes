# Make GNOME's on-screen keyboard open when a text field is tapped.
#
# Two separate faults, both found 2026-12-26:
#  1. NixOS's GNOME module turns on IBus and exports GTK_IM_MODULE=ibus. GTK
#     apps then talk to IBus directly instead of using Wayland's text-input
#     protocol, and that protocol is how GNOME learns a field was tapped.
#     waylandFrontend leaves the variable unset. IBus itself still runs.
#  2. Chrome never asks for the keyboard over text-input-v3, the only version
#     GNOME speaks. The osk-on-focus extension opens it on focus instead.
{ pkgs, ... }:

let
  uuid = "osk-on-focus@rosemaryacres.com";
  oskOnFocus = pkgs.runCommandLocal "gnome-shell-extension-osk-on-focus" { } ''
    d="$out/share/gnome-shell/extensions/${uuid}"
    mkdir -p "$d"
    cp ${./osk-on-focus/metadata.json} "$d/metadata.json"
    cp ${./osk-on-focus/extension.js} "$d/extension.js"
  '';
in
{
  i18n.inputMethod.ibus.waylandFrontend = true;

  environment.systemPackages = [ oskOnFocus ];
  programs.dconf.profiles.user.databases = [
    { settings."org/gnome/shell".enabled-extensions = [ uuid ]; }
  ];
}
