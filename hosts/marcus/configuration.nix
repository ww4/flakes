# MARCUS — Lenovo ThinkPad T480 laptop. Dual-user daily driver (chris + mary),
# intermittently online. KDE Plasma 6 + Hyprland on Wayland, fingerprint unlock
# (T480 06cb:009a sensor via the pinned flake input), CUPS/avahi printing,
# PipeWire, NetworkManager + iwd.
#
# Joined the fleet flake 2026-06-24 — was its own ~/nixos-config flake on
# nixpkgs-25.05; now rides the fleet's nixpkgs pin (nixos-26.05 stable since
# 2026-08-15) alongside gromit/wallace and applies
# `main` via comin GitOps (catches up whenever the laptop is online). Laptop/
# desktop concerns live here; shared infra is imported from ../../modules.
{ config, lib, pkgs, ... }:
{
  imports = [
    ./hardware-configuration.nix
    ./network-tools.nix                       # iwd WiFi backend + network troubleshooting tools
    ../../modules/netdiag                     # network diagnostics (shared with gromit)

    # Shared fleet infra. (Home-Manager for chris is configured inline below so
    # marcus can layer ./hyprland.nix on top of the shared ../../home config.)

    # Scoped Claude agent — same model as gromit (own uid, no wheel, read-only
    # standing access; privileged actions go through comin or the sudo allowlist).
    ../../modules/agent/claude-user.nix
    ../../modules/agent/sudo.nix              # scoped sudoers (gromit-centric rules are inert here)
    ../../modules/agent/claude-agent-profile.nix # harness profile (shared agent-modules flake)
    ../../modules/agent/comin.nix             # GitOps applier — builds nixosConfigurations.marcus
  ];

  # --- Boot (laptop: systemd-boot, unlike gromit/wallace's GRUB) ---
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;
  boot.loader.timeout = 1;                    # don't sit ~5s at the menu every boot

  # --- Networking ---
  networking.hostName = "marcus";
  networking.networkmanager.enable = true;    # iwd backend is set in ./network-tools.nix
  # No cellular/WWAN modem on this T480 — skip the ModemManager daemon NM pulls in.
  systemd.services.ModemManager.enable = false;
  services.tailscale.enable = true;
  networking.firewall.checkReversePath = "loose";   # required for Tailscale exit/subnet routing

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

  # --- Desktop: KDE Plasma 6 + Hyprland (Wayland) ---
  services.displayManager.sddm = {
    enable = true;
    wayland.enable = true;
  };
  services.desktopManager.plasma6.enable = true;
  programs.hyprland = {
    enable = true;
    xwayland.enable = true;
  };
  environment.sessionVariables.NIXOS_OZONE_WL = "1";   # hint Electron/Chromium to use Wayland
  hardware.graphics.enable = true;
  services.xserver.xkb = {
    layout = "us";
    variant = "";
  };

  # --- Printing (CUPS) + mDNS ---
  services.printing.enable = true;
  services.printing.drivers = with pkgs; [ gutenprint brlaser ];
  services.avahi = {
    enable = true;
    nssmdns4 = true;
    openFirewall = true;
  };

  # --- Audio (PipeWire) ---
  services.pulseaudio.enable = false;
  security.rtkit.enable = true;
  services.pipewire = {
    enable = true;
    alsa.enable = true;
    alsa.support32Bit = true;
    pulse.enable = true;
  };

  # --- Users (chris + mary). chris also gets Home-Manager (above) and is the
  # account the scoped agent operates alongside. Passwords stay mutable
  # (set with passwd) — don't lock out a shared physical laptop. ---
  #
  # The shared agent module (claude-user.nix) puts the agent in the `media`
  # group, which gromit defines in modules/users.nix (not imported here).
  # Declare an empty one so activation doesn't fail; it carries nothing on a
  # laptop with no media pool.
  users.groups.media = { };

  # VHS capture testing (./vhs-capture.nix): Chris wants the agent to drive test
  # captures over SSH (he presses play, the agent records). The stick's nodes are
  # root:video / root:audio 0660 and the logind uaccess ACL only covers the
  # seated user, so the agent needs the groups. Marcus-only; this also opens the
  # built-in webcam and microphone to the agent. Chris approved it 2026-12-07.
  users.users.claude.extraGroups = [ "video" "audio" ];

  users.users.chris = {
    isNormalUser = true;
    description = "Chris";
    extraGroups = [ "networkmanager" "wheel" "lp" ];
    openssh.authorizedKeys.keys = [
      # Chris's personal workstation key (same key declared on gromit + wallace).
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFbsMI9lXpM1bi2fR2Ew1DnubEMGcdl3MuFNbqyyn0xI chris@saenzmail.net"
    ];
    packages = with pkgs; [ kdePackages.kate ];
  };
  users.users.mary = {
    isNormalUser = true;
    description = "Mary";
    extraGroups = [ "networkmanager" "wheel" "lp" ];
    packages = with pkgs; [ kdePackages.kate ];
  };
  security.sudo.wheelNeedsPassword = false;   # marcus's existing behavior (physical, single-household)

  # --- VHS capture landing dir (./vhs-capture.nix) ---
  # Lossless tape captures, ~25 GB/hour. chris writes; group `users` (which
  # includes the claude agent) can read, so the agent can check each capture and
  # copy it off to gromit. setgid keeps new files in the group.
  systemd.tmpfiles.rules = [ "d /srv/vhs-capture 2775 chris users - -" ];

  # Home-Manager for chris: the shared fleet home (../../home: shell/git/vscode/
  # packages) PLUS marcus's Hyprland desktop (./hyprland.nix). Mirrors the knobs
  # from modules/home-manager.nix. mary keeps plain KDE (no HM).
  home-manager = {
    useGlobalPkgs = true;
    useUserPackages = true;
    backupFileExtension = "hm-backup";
    users.chris = {
      imports = [ ../../home ./hyprland.nix ./ttyd.nix ./vhs-capture.nix ];

      # ~/bin on PATH. Chris keeps hand-written scripts there (record-meeting);
      # they were only callable by full path. Note this is NOT the same
      # directory as the NixOS `environment.localBinInPath` option, which adds
      # ~/.local/bin and nothing else.
      #
      # The scripts themselves stay imperative and unmanaged — HM is only
      # putting the directory on PATH, not adopting its contents, so a rebuilt
      # marcus would come up with the PATH entry and an empty ~/bin.
      home.sessionPath = [ "$HOME/bin" ];
    };
  };

  programs.firefox.enable = true;
  programs.appimage = {
    enable = true;
    binfmt = true;
  };
  nixpkgs.config.allowUnfree = true;
  services.flatpak.enable = true;

  # --- Fingerprint sensor (ThinkPad T480, 06cb:009a) ---
  # Module comes from the nixos-06cb-009a-fingerprint-sensor flake input (wired
  # into nixosConfigurations.marcus in flake.nix).
  services."06cb-009a-fingerprint-sensor" = {
    enable = true;
    backend = "python-validity";
  };
  security.pam.services.sudo.fprintAuth = true;
  security.pam.services.polkit-1.fprintAuth = true;
  security.pam.services.login.fprintAuth = true;
  security.pam.services.sddm.fprintAuth = true;
  # hyprlock authenticates the PASSWORD through this PAM service. Fingerprint on
  # the lock screen is handled by hyprlock's OWN fprintd backend (auth.fingerprint
  # in hyprland.nix), NOT PAM — so we deliberately do NOT set fprintAuth here, or
  # pam_fprintd and hyprlock's verify loop would fight over the sensor.
  security.pam.services.hyprlock = { };

  # The reverse-engineered python-validity driver for the 06cb:009a sensor gets
  # wedged after a claim+release (the greeter's fprint login, or a suspend), so
  # hyprlock's in-session verify opens a session but the reader never powers on
  # (no LED). Re-arm the driver on resume so wake-from-sleep → fingerprint works.
  # (Session start is re-armed via exec-once in hyprland.nix for the post-boot case.)
  powerManagement.resumeCommands = ''
    ${pkgs.systemd}/bin/systemctl restart python3-validity open-fprintd
  '';

  # --- SSH (Tailscale-reachable; laptop keeps password auth for console parity) ---
  services.openssh.enable = true;

  # --- System packages (shared by both users; chris layers his own via HM) ---
  environment.systemPackages = with pkgs; [
    # GUI applications
    google-chrome
    element-desktop
    veracrypt
    libreoffice-fresh
    vscode-fhs
    vscode-extensions.rooveterinaryinc.roo-cline
    teams-for-linux
    winbox
    transmission_4-qt

    # Hyprland / Wayland session
    polkit_gnome
    xdg-desktop-portal-hyprland
    xdg-desktop-portal-gtk
    wl-clipboard
    cliphist
    wl-clip-persist
    hyprlock
    hypridle
    wlr-randr
    kanshi
    udiskie
    gvfs
    xdg-utils
    trash-cli
    brightnessctl
    playerctl
    grim
    slurp
    wf-recorder
    swappy
    wofi
    mako
    eww
    nwg-panel
    nwg-drawer
    nwg-look
    lxappearance
    papirus-icon-theme
    nordic
    bibata-cursors
    baobab
    gnome-system-monitor
    gnome-calculator
    gnome-calendar
    evince
    flameshot
    kdePackages.kdeconnect-kde
    blueman

    # Terminal utilities
    easyeffects
    byobu
    wget
    tmux
    htop
    lf
    ncdu
    gparted
    fastfetch
    wireshark
    networkmanager
  ];

  # --- Nix daemon: GC + store optimisation (preserved from marcus's own config) ---
  nix = {
    package = pkgs.nixVersions.stable;
    extraOptions = "experimental-features = nix-command flakes";
    optimise = {
      automatic = true;
      dates = [ "03:45" ];
    };
    gc = {
      automatic = true;
      dates = "weekly";
      options = "--delete-older-than 30d";
    };
  };

  # Broadlinc hosts by name: Dell core switch pairs (VLT), Proxmox nodes, VMs.
  # System-wide (/etc/ssh/ssh_config) rather than HM programs.ssh, which would
  # take over ~/.ssh/config and collide with any existing file. Addresses from
  # Chris, 2026-12-01.
  programs.ssh.extraConfig = ''
    Host sw1.core1
        HostName 10.255.2.2
    Host sw2.core1
        HostName 10.255.2.3
    Host sw1.core2
        HostName 10.255.2.10
    Host sw2.core2
        HostName 10.255.2.11

    # Broadlinc Proxmox nodes and backend VMs (Chris, 2026-12-01).
    Host node1
        HostName 10.255.200.11
        User root
    Host node2
        HostName 10.255.200.12
        User root
    Host node3
        HostName 10.255.200.13
        User root
    Host node4
        HostName 10.255.200.14
        User root
    Host agent-vm
        HostName 10.255.200.243
        User claude
    Host mcp-server
        HostName 10.255.200.247
        User chris
    Host buzz
        HostName 10.255.200.239
    Host ansible-ctl
        # Over the tailnet (Chris, 2026-12-01); was LAN 10.255.202.2.
        HostName 100.119.135.69
        User ansible

    # Broadlinc MikroTik routers, core + towers (Chris, 2026-12-01). Port and
    # user are shared, set once in the block after the list.
    Host core1
        HostName 10.255.255.1
    Host core2
        HostName 10.255.255.2
    Host border1
        HostName 10.255.255.3
    Host border2
        HostName 10.255.255.4
    Host rr1
        HostName 10.255.255.5
    Host rr2
        HostName 10.255.255.6
    Host ubiquiti-mikrotik
        HostName 10.255.255.7
    Host new-liberty
        HostName 10.255.255.8
    Host longridge
        HostName 10.255.255.9
    Host elk-creek
        HostName 10.255.255.11
    Host telrad-mikrotik
        HostName 10.255.255.12
    Host browns-bottom
        HostName 10.255.255.13
    Host squiresville
        HostName 10.255.255.14
    Host owen-tower
        HostName 10.255.255.15
    Host bucks-run
        HostName 10.255.255.16
    Host bells-ridge
        HostName 10.255.255.17
    Host hammond
        HostName 10.255.255.18
    Host fairview
        HostName 10.255.255.19
    Host hesler
        HostName 10.255.255.20

    Host core1 core2 border1 border2 rr1 rr2 ubiquiti-mikrotik new-liberty longridge elk-creek telrad-mikrotik browns-bottom squiresville owen-tower bucks-run bells-ridge hammond fairview hesler
        Port 3722
        User ChrisS
  '';

  # NixOS release marcus was first installed from — leave pinned.
  system.stateVersion = "25.05";
}
