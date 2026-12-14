# A PIN for the lock/login screen, so unlocking the kitchen touchscreen does not
# mean typing a full password on the on-screen keyboard (Chris, 2026-12-13).
#
# How: GDM's password service (`gdm-password`) gets one extra `sufficient` rule
# in front of the normal password check. It runs check-pin, which compares what
# was typed against a salted SHA-512 hash in /var/lib/shaun-pin/chris (root
# 0600). A match unlocks; anything else falls through to the ordinary password,
# so the full password ALWAYS still works at the same prompt.
#
# Scope, deliberately narrow:
#   - Only `gdm-password`. sudo, polkit and SSH are untouched: the full password
#     (sudo) and keys (SSH) are still what count there.
#   - Only user chris, and only once a PIN has been set (`sudo set-pin`). No PIN
#     file means the rule fails and the password check runs as before.
#
# ⚠️ Assumed, untested until checked on the machine: that GNOME's lock screen
# (not just the GDM greeter) authenticates through `gdm-password`. Verify by
# locking (Super+L) and unlocking with the PIN after the first deploy.
#
# Trade-off: a 4-8 digit PIN is guessable by someone standing at the screen
# with enough patience (GDM pauses a few seconds per failure). For a kitchen
# browser that is the accepted cost; it buys nothing over the network.
{ config, lib, pkgs, ... }:

let
  pinDir = "/var/lib/shaun-pin";

  # Called by pam_exec with the typed secret on stdin (expose_authtok).
  # Exit 0 = PIN matches.
  checkPin = pkgs.writeShellScript "check-pin" ''
    set -u
    [ "''${PAM_USER:-}" = "chris" ] || exit 1
    f=${pinDir}/chris
    [ -r "$f" ] || exit 1
    IFS= read -r -d "" typed || true
    stored=$(${pkgs.coreutils}/bin/cat "$f")
    salt=$(printf '%s' "$stored" | ${pkgs.coreutils}/bin/cut -d'$' -f3)
    [ -n "$salt" ] && [ -n "$typed" ] || exit 1
    got=$(printf '%s' "$typed" | ${pkgs.mkpasswd}/bin/mkpasswd -s -m sha-512 -S "$salt") || exit 1
    [ "$got" = "$stored" ]
  '';

  # `sudo set-pin`: asks for a new PIN twice (hidden), stores only its hash.
  setPin = pkgs.writeShellScriptBin "set-pin" ''
    set -eu
    if [ "$(${pkgs.coreutils}/bin/id -u)" != 0 ]; then
      echo "Run it with sudo: sudo set-pin" >&2; exit 1
    fi
    read -rsp "New PIN (4-8 digits): " a; echo
    read -rsp "Same PIN again: " b; echo
    if [ "$a" != "$b" ]; then echo "PINs differ. Nothing changed." >&2; exit 1; fi
    case "$a" in
      *[!0-9]*|"") echo "Digits only. Nothing changed." >&2; exit 1 ;;
    esac
    if [ ''${#a} -lt 4 ] || [ ''${#a} -gt 8 ]; then
      echo "4 to 8 digits. Nothing changed." >&2; exit 1
    fi
    h=$(printf '%s' "$a" | ${pkgs.mkpasswd}/bin/mkpasswd -s -m sha-512)
    unset a b
    ${pkgs.coreutils}/bin/install -d -m 0700 -o root -g root ${pinDir}
    printf '%s' "$h" | ${pkgs.coreutils}/bin/install -m 0600 -o root -g root /dev/stdin ${pinDir}/chris
    echo "PIN set. The lock screen now accepts it, or your password."
  '';
in
{
  environment.systemPackages = [ setPin ];

  security.pam.services.gdm-password.rules.auth.pin = {
    # gdm-password has no unix rule of its own: it pulls in `login` as a
    # substack (order 10100). Sit just in front of that.
    order = config.security.pam.services.gdm-password.rules.auth.login.order - 100;
    control = "sufficient";
    modulePath = "${pkgs.linux-pam}/lib/security/pam_exec.so";
    args = [ "quiet" "expose_authtok" "${checkPin}" ];
  };
}
