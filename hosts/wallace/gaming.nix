# Steam on WALLACE, streamed to a client over the tailnet.
#
# WHY STREAMED, AND WHY WALLACE STAYS WHERE IT IS. Chris already streamed
# games from this box to a MacBook, so the path is proven. It is also the only
# option that costs nothing elsewhere: wallace keeps serving gromit's CPU
# handoffs (the 32B LLM, whisper, Kokoro, Immich ML, the netradio profiler)
# from exactly where it sits. Moving the machine or dual-booting Windows would
# take all of that down to play a LEGO game.
#
# ⚠️ A WINDOWS VM WAS RULED OUT BY HARDWARE, not preference. wallace has one
# GPU and no iGPU — the 5900X is not an APU, and `/sys/class/drm` shows only
# `card1`. Passthrough means binding the RX 580 to vfio-pci, which takes it
# from Linux permanently rather than just while playing. Proton gives the same
# games with none of that: every title Chris named is ProtonDB platinum or
# gold (Skywalker Saga, Complete Saga, Hobbit, Myst/Riven classics and the
# 2021 Myst remake platinum; LEGO LOTR and realMyst gold).
#
# ⚠️ RIVEN (2024 REMAKE) WILL NOT RUN HERE and no configuration fixes it. It
# is UE5 and asks RX 5700XT / GTX 1070 8GB with "at least 6GB VRAM" as its
# MINIMUM; the RX 580 has 4 GB and is two generations older. For contrast
# Skywalker Saga's RECOMMENDED is a GTX 780 / R9 290, which this card beats,
# and LEGO Hobbit's minimum is a Radeon X1950 Pro from 2006.
#
# RESOLUTION. A 4K panel is connected on HDMI-A-2 (it advertises 3840x2160 and
# 2560x1440). Render at 1080p: the RX 580 is comfortable there for all of
# these and would struggle with Skywalker Saga at 4K. gamescope upscales.
{ config, lib, pkgs, ... }:

{
  # Steam is unfree. Same line marcus already carries.
  nixpkgs.config.allowUnfree = true;

  programs.steam = {
    enable = true;
    gamescopeSession.enable = true;
  };

  # ⚠️ capSysNice MUST stay false, and the reason is not obvious from here.
  #
  # Setting it true wraps gamescope with `cap_sys_nice+eip`. That `i` is
  # INHERITABLE, so every child gamescope spawns carries the capability —
  # including Steam, which on NixOS runs inside a bubblewrap FHS sandbox.
  # bwrap deliberately refuses to start when it inherits capabilities from a
  # parent that is not setuid, so the session dies the moment Steam launches:
  #
  #   bwrap: Unexpected capabilities but not setuid, old file caps config?
  #   [gamescope] launch: Primary child shut down!
  #
  # Measured on wallace 2026-11-22, not inferred. gamescope itself came up
  # perfectly every time — Vulkan on the RX 580, Xwayland on :0, pipewire
  # connected — and then exited about a second in, on every boot, with greetd
  # falling back to a greeter nobody could log into (chris had no password).
  # The whole thing reads as "the graphical session is broken" when it is
  # really "Steam refused to start".
  #
  # The known workarounds are worse than the problem. Patching out bwrap's
  # guard circumvents an intentional security mechanism and lets anything
  # launched by steam-run inherit the capability too, and it no longer works
  # anyway: Steam restores its own pressure-vessel srt-bwrap on startup.
  #
  # What we give up is gamescope renicing itself. At 1080p on an RX 580, with
  # LEGO-era titles, that is not the binding constraint. A session that starts
  # is worth more than frame pacing under CPU contention.
  programs.gamescope = {
    enable = true;
    capSysNice = false;
  };

  # Game audio has to reach the stream, and wallace has had no sound stack at
  # all until now — it was built as a headless compute node.

  # Wireless input for the couch. A Logitech Unifying receiver (046d:c52b) is
  # plugged in and already holds ONE K400 Plus; a receiver takes up to six
  # devices, so a second keyboard is another slot, not a replacement.
  #
  # `enable` brings ltunify plus the udev rules; `enableGraphical` adds solaar,
  # which is the one worth having — it has a CLI (`solaar pair`, `solaar show`)
  # so pairing does not need a GUI, which matters because gamescope owns the
  # display and there is nowhere to put a window.
  #
  # ⚠️ The udev rules grant access with TAG+="uaccess" only — the
  # MODE/GROUP="plugdev" line is commented out upstream. uaccess gives an ACL
  # to the user holding an ACTIVE LOCAL SEAT session, i.e. chris at the
  # console. It grants nothing to an SSH session, so the agent reaches the
  # receiver through the scoped sudo rule in agent-access.nix instead.
  #
  # Side benefit: a Unifying receiver speaks HID boot protocol, so these
  # keyboards work in GRUB and BIOS setup, not just once NixOS is up.
  hardware.logitech.wireless = {
    enable = true;
    enableGraphical = true;
  };
  services.pipewire = {
    enable = true;
    alsa.enable = true;
    pulse.enable = true;
  };

  # Streaming to another device is Steam's own Remote Play (the Steam Link app).
  # Sunshine was here for Moonlight until 2026-12-25; it never once started, and
  # Chris uses Steam's. Ports are Valve's list, as in nixpkgs'
  # `programs.steam.remotePlay.openFirewall`, but on the house LAN and the
  # tailnet by name rather than on every interface.
  networking.firewall.interfaces = lib.genAttrs [ "enp42s0" "tailscale0" ] (_: {
    allowedTCPPorts = [ 27036 27037 ];
    allowedUDPPorts = [ 10400 10401 27036 ];
    allowedUDPPortRanges = [ { from = 27031; to = 27035; } ];
  });

  # The games library: sdb1, a 466 GB Samsung 860 that has been sitting
  # unmounted and unreferenced by this flake.
  #
  # ⚠️ MOUNTED, NOT FORMATTED. A note from 2026-06 says it holds only a stale
  # 2022 Nextcloud sync folder (~54 MB) and is "effectively blank" — but that
  # note is five months old and `claude` has no mount rule here, so it could
  # not be re-verified. Mounting without mkfs means whatever is actually there
  # survives and Steam simply writes alongside it. Reclaiming the space is a
  # separate, deliberate step for Chris.
  fileSystems."/games" = {
    device = "/dev/disk/by-uuid/081945cb-04bd-467d-9397-36a230563cd1";
    fsType = "ext4";
    options = [ "nofail" ];
  };

  # ── the session ────────────────────────────────────────────────────────
  # `gamescopeSession` only PROVIDES a session entry; something has to launch it.
  #
  # Since 2026-12-25 this does not start at boot: ./power starts it when called
  # for and stops it when idle.
  #
  # greetd autologins `chris` straight into `steam-gamescope` on the attached
  # panel. That gives one session serving both uses: Big Picture on the 4K
  # screen if Chris sits at the box, and the picture Remote Play sends when he
  # streams.
  services.greetd = {
    enable = true;
    settings = {
      initial_session = {
        command = "steam-gamescope";
        user = "chris";
      };
      # greetd requires a default; agreety is built in, so no extra greeter
      # package. It is the fallback if the autologin session exits.
      default_session = {
        command = "${pkgs.greetd}/bin/agreety --cmd steam-gamescope";
        user = "greeter";
      };
    };
  };

  # So the hardware-encode claim can be CHECKED rather than assumed: Polaris
  # has VCE and `/dev/dri/renderD128` exists, but nothing on this box could
  # report what VAAPI actually offers. `vainfo` answers it in one command.
  environment.systemPackages = with pkgs; [ libva-utils ffmpeg mangohud ];
}
