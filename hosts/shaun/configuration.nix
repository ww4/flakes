# SHAUN — the kitchen PC. Lenovo ThinkCentre M920z all-in-one (i5-9400, 8 GB,
# 256 GB NVMe) with a Melfas/LG in-cell TOUCHSCREEN. Bought for $25 at a library
# sale. Installed 2026-12-13 from the stock NixOS 26.11 graphical ISO
# (Calamares, GNOME), replacing Windows 11 Pro.
#
# Its job today: a touch-only kitchen browser. Later: the kids' school machine
# (old Windows edutainment under Wine/DOSBox, with a keyboard and mouse), and a
# permanent Bluetooth listener for Home Assistant.
#
# The Windows 11 Pro key is an OEM key in the firmware's ACPI MSDM table
# (/sys/firmware/acpi/tables/MSDM), so Windows can be reinstalled from stock
# media and will activate on its own. Nothing about this config touches it.
#
# This file started as the installer's generated configuration.nix; the
# touchscreen, auto-login and no-suspend settings below are what was added.
{ config, lib, pkgs, ... }:

{
  imports = [
    ./agent-access.nix # scoped `claude` agent login, same rules as wallace
    ./pin-unlock.nix   # PIN at the lock screen; `sudo set-pin`
    ./touch-keyboard.nix # on-screen keyboard opens when a text field is tapped
    ../../modules/services/ble-proxy.nix
    ../../modules/kids-programs.nix
  ];

  # --- Boot (systemd-boot, as the installer set it up) ---
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;

  # --- Networking ---
  networking.hostName = "shaun";
  # NetworkManager owns Wi-Fi. The Ethernet cable is install-day only (it runs
  # across the kitchen); steady state is Wi-Fi. The Wi-Fi password is entered
  # once in GNOME and lives in /etc/NetworkManager/system-connections (root
  # only), never in this repo or the Nix store.
  networking.networkmanager.enable = true;
  services.tailscale.enable = true;

  services.openssh = {
    enable = true;
    settings.PermitRootLogin = "no";
    settings.PasswordAuthentication = false;
  };

  time.timeZone = "America/New_York";
  i18n.defaultLocale = "en_US.UTF-8";
  i18n.extraLocaleSettings = {
    LC_ADDRESS = "en_US.UTF-8";
    LC_IDENTIFICATION = "en_US.UTF-8";
    LC_MEASUREMENT = "en_US.UTF-8";
    LC_MONETARY = "en_US.UTF-8";
    LC_NAME = "en_US.UTF-8";
    LC_NUMERIC = "en_US.UTF-8";
    LC_PAPER = "en_US.UTF-8";
    LC_TELEPHONE = "en_US.UTF-8";
    LC_TIME = "en_US.UTF-8";
  };

  # --- Desktop: GNOME on Wayland ---
  # Chosen for touch: GNOME's on-screen keyboard pops up by itself when a text
  # field is tapped, and Wayland gives touch scrolling, pinch-zoom and swipe
  # gestures in Firefox without extra setup.
  services.displayManager.gdm.enable = true;
  services.desktopManager.gnome.enable = true;
  services.xserver.xkb = {
    layout = "us";
    variant = "";
  };

  # Auto-login (Chris, 2026-12-13): it's a shared kitchen screen, and after a
  # power cut nobody should have to type a password on the touchscreen. sudo
  # still asks for chris's password.
  services.displayManager.autoLogin = {
    enable = true;
    user = "chris";
  };
  # GNOME auto-login races getty on tty1 without this (NixOS wiki, GNOME).
  systemd.services."getty@tty1".enable = false;
  systemd.services."autovt@tty1".enable = false;

  # GNOME defaults, set system-wide so a fresh profile gets them too. They are
  # defaults, not locks: anyone at the screen can still change them in Settings.
  programs.dconf.profiles.user.databases = [
    {
      settings = {
        # On-screen keyboard always available, not only after a touch event.
        "org/gnome/desktop/a11y/applications".screen-keyboard-enabled = true;

        # Never suspend. GNOME suspends an idle machine on AC after 15 minutes,
        # which would take down SSH, Tailscale and (later) the Bluetooth
        # listener. The screen still blanks on idle.
        "org/gnome/settings-daemon/plugins/power" = {
          sleep-inactive-ac-type = "nothing";
          sleep-inactive-battery-type = "nothing";
          # The power button does nothing. GNOME's default ("interactive")
          # opens a "power off in 60 seconds" dialog, so a press meant to wake
          # the screen would shut the PC down if nobody tapped Cancel. Touch is
          # the way to wake the screen. Holding the button still forces
          # power-off in firmware.
          power-button-action = "nothing";
        };

        # No lock screen when the display blanks. With auto-login, a lock
        # screen would just mean typing a password on the touchscreen to get
        # back to the browser.
        "org/gnome/desktop/screensaver".lock-enabled = false;

        # Blank the screen after an hour idle (GNOME default: 5 minutes).
        # With no mouse or keyboard plugged in, mutter switches the built-in
        # touchscreen OFF while the display is blanked (meta-input-mapper.c,
        # input_mapper_power_save_mode_changed_cb), so a tap cannot wake it.
        # Only the power button or a key does. Chris (2026-12-13): an hour,
        # waking it once is fine, waking it repeatedly while cooking is not.
        "org/gnome/desktop/session".idle-delay = lib.gvariant.mkUint32 3600;
      };
    }
  ];
  # The login screen has its own suspend timer; turn that off too.
  services.displayManager.gdm.autoSuspend = false;

  # Belt and braces: make suspend impossible at the systemd level. The dconf
  # setting above only reaches a GNOME session that started after the profile
  # existed, and on 2026-12-13 the session that predated the first switch
  # suspended the box anyway. A suspended shaun goes fully dark, drops off
  # Tailscale, and doesn't wake on touch. With these targets off, nothing
  # (GNOME idle, the power menu, logind) can put it to sleep. The screen
  # still blanks.
  systemd.targets.sleep.enable = false;
  systemd.targets.suspend.enable = false;
  systemd.targets.hibernate.enable = false;
  systemd.targets.hybrid-sleep.enable = false;

  # Bluetooth on (Intel AC 9560 combo card): GNOME's Bluetooth panel, and the
  # Home Assistant proxy below.
  hardware.bluetooth.enable = true;

  # Home Assistant Bluetooth proxy (2026-12-14). Chris decided 12-13 that this
  # box becomes a permanent BLE listener for HA instead of buying a second
  # ESP32. It sits on the kitchen's west wall, near the laundry room: a scan
  # from here on 12-13 heard the laundry sensor at about -67 dBm, against
  # -87 to -93 at the playroom ATOM. HA (gromit) connects over Tailscale.
  services.ble-proxy = {
    enable = true;
    mac = "38:68:93:B7:5E:39";        # hci0, from `bluetoothctl show`
    allowFrom = [ "100.82.117.116" ]; # gromit's tailnet address
  };

  # The kids' learning programs, from the CDs copied 2026-12-28. Left out:
  # JumpStart Toddlers and Music Ace (not working yet) and StartWrite (needs its
  # serial number).
  services.kids-programs.titles = [
    "jumpstart-kindergarten"
    "jumpstart-1st-grade"
    "jumpstart-kindergarten-reading"
    "jumpstart-artist"
    "mathblaster"
    "readingblaster"
    "richard-scarry"
    "world-discovery"
    "getty-dubay"
  ];

  # --- Printing + audio (installer defaults) ---
  services.printing.enable = true;
  services.pulseaudio.enable = false;
  security.rtkit.enable = true;
  services.pipewire = {
    enable = true;
    alsa.enable = true;
    alsa.support32Bit = true;
    pulse.enable = true;
  };

  # --- Users ---
  # Passwords stay mutable (set at install / with passwd), as on marcus.
  users.users.chris = {
    isNormalUser = true;
    description = "Chris";
    extraGroups = [ "networkmanager" "wheel" ];
    openssh.authorizedKeys.keys = [
      # The same keys chris has on wallace: workstation, then phone (JuiceSSH).
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFbsMI9lXpM1bi2fR2Ew1DnubEMGcdl3MuFNbqyyn0xI chris@saenzmail.net"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILF2EQv1KPMtUNRokROqzzM7BsrlByKfo+o5l4D3jdHg JuiceSSH"
    ];
  };

  programs.firefox.enable = true;
  nixpkgs.config.allowUnfree = true;

  # Google Chrome, Chris's browser of choice (unfree, hence allowUnfree above).
  # --password-store=basic: Chrome keeps its saved-password key in its own
  # profile instead of the GNOME keyring. With auto-login the keyring is never
  # unlocked, so otherwise Chrome nags for the keyring password on every start.
  # Trade-off: saved passwords are protected only by file permissions on
  # ~/.config/google-chrome, which is what the auto-login keyring gave anyway.
  environment.systemPackages = [
    # --wayland-text-input-version=3: GNOME (mutter) speaks only the v3 Wayland
    # text-input protocol, and Chrome defaults to v1. touch-keyboard.nix needs
    # this: it is how GNOME learns that a Chrome text field has focus.
    # (NIXOS_OZONE_WL already adds --enable-wayland-ime.)
    (pkgs.google-chrome.override {
      commandLineArgs = "--password-store=basic --wayland-text-input-version=3";
    })

    # The kids' old Windows/DOS learning software (JumpStart, Reading Blaster,
    # Richard Scarry), run from their CDs. Several titles are 16-bit Windows
    # programs, which 64-bit Windows 11 could not run at all; Wine can.
    pkgs.wineWow64Packages.stable
    pkgs.dosbox-staging
    pkgs.cdrdao # copies discs that mix data and audio tracks, which an ISO can't hold
  ];
  # Run Chromium-based apps as native Wayland clients under GNOME, not through
  # XWayland. On this touchscreen that gives real touch events (pinch-zoom,
  # touch scrolling), and makes the on-screen keyboard pop up in text fields.
  environment.sessionVariables.NIXOS_OZONE_WL = "1";

  nix.settings.experimental-features = [ "nix-command" "flakes" ];

  # The release this machine was INSTALLED with. Never change it.
  system.stateVersion = "26.11";
}
