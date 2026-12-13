{ config, ... }:
# Home Wi-Fi (rosemary-modem), declared once for every host that imports it.
#
# The password lives sops-encrypted in secrets/wifi-home.yaml as one dotenv line
# (WIFI_PSK=...). Each host decrypts it at activation with its own SSH host key
# (modules/sops.nix), and NetworkManager substitutes $WIFI_PSK into the profile
# below. The profile is system-wide, so:
#   - it connects at boot, before anyone logs in
#   - the password never goes into a user's GNOME keyring (no unlock prompts)
#   - nothing secret reaches the Nix store or the repo in plain text
#
# Adding a host: put its age key (ssh-to-age of its ssh_host_ed25519_key.pub)
# in the wifi-home rule in .sops.yaml, run `sops updatekeys
# secrets/wifi-home.yaml` (needs Chris's admin key), and import this module
# plus sops-nix and modules/sops.nix on that host.
{
  sops.secrets."wifi-home" = {
    sopsFile = ../secrets/wifi-home.yaml;
    owner = "root";
    mode = "0400";
  };

  networking.networkmanager.ensureProfiles = {
    environmentFiles = [ config.sops.secrets."wifi-home".path ];
    profiles.rosemary-modem = {
      connection = {
        id = "rosemary-modem";
        type = "wifi";
        autoconnect = true;
      };
      wifi = {
        ssid = "rosemary-modem";
        mode = "infrastructure";
      };
      wifi-security = {
        key-mgmt = "wpa-psk";
        psk = "$WIFI_PSK";
      };
      ipv4.method = "auto";
      ipv6.method = "auto";
    };
  };
}
