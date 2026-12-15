# ble-proxy: makes an ordinary Linux PC a Home Assistant Bluetooth proxy by
# speaking the ESPHome native API (passive scanning, raw advertisements).
# Vendored here while it proves itself on shaun; Chris (2026-12-14): if it
# works well it gets published as a homelab module.
{ writers, python3Packages }:

writers.writePython3Bin "ble-proxy" {
  libraries = [ python3Packages.aioesphomeapi python3Packages.bleak ];
  flakeIgnore = [ "E501" "E203" "W503" "W504" ];
} (builtins.readFile ./ble_proxy.py)
