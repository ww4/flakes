# Hyprland desktop for chris@marcus — beginner-friendly, fully declarative
# (Home-Manager). Goal: at least as usable as Plasma for getting work done,
# but lighter and slicker. KDE Plasma 6 stays installed as a fallback session
# you can pick at the SDDM login screen anytime.
#
# What this wires up:
#   - Hyprland compositor config (keybinds, input, looks)   — this file
#   - Waybar      top bar (workspaces, clock, tray, net, battery, volume, brightness)
#   - wofi        app launcher (Super+D / Super+Space)
#   - mako        notifications
#   - hyprlock    lock screen   + hypridle (auto-lock / DPMS / suspend)
#   - hyprpaper   wallpaper (solid Nord background via swaybg, can't break)
#   - kitty       terminal (Super+Return); Konsole/Dolphin from KDE still work
#   - grim/slurp/swappy screenshots; cliphist clipboard history; udiskie automount;
#     polkit-gnome auth agent (GUI password prompts)
#
# The system-level `programs.hyprland.enable` (in configuration.nix) provides the
# session, portals and the SDDM entry; here we set `package = null` so HM only
# manages the *config* and reuses that system Hyprland (no second copy / no skew).
{ config, lib, pkgs, ... }:
let
  # Wallpaper: the NixOS "nineish dark gray" still image (matches the Nord theme).
  # Swap by pointing this at another pkgs.nixos-artwork.wallpapers.<name>, or at
  # your own file (e.g. "${./my-wallpaper.png}").
  wallpaper = "${pkgs.nixos-artwork.wallpapers.nineish-dark-gray}/share/backgrounds/nixos/nix-wallpaper-nineish-dark-gray.png";

  # Waybar custom battery module: emit JSON describing EVERY present battery
  # (BAT0, and BAT1 if/when the firmware accepts the removable cell again), so
  # the bar adapts to whatever's reported. text = per-battery "name pct% arrow";
  # tooltip = per-battery status + watts; class drives warning/critical CSS.
  batteryStatus = pkgs.writeShellScriptBin "waybar-batteries" ''
    text=""
    tip=""
    low=100
    for b in /sys/class/power_supply/BAT*; do
      [ -d "$b" ] || continue
      [ "$(cat "$b/present" 2>/dev/null)" = "1" ] || continue
      name="$(basename "$b")"
      cap="$(cat "$b/capacity" 2>/dev/null || echo 0)"
      status="$(cat "$b/status" 2>/dev/null || echo Unknown)"
      pw_uw="$(cat "$b/power_now" 2>/dev/null || echo 0)"
      pw="$(${pkgs.gawk}/bin/awk "BEGIN{printf \"%.1f\", ''${pw_uw:-0}/1000000}")"
      case "$status" in
        Charging) mark="↑" ;;
        Discharging) mark="↓" ;;
        *) mark="" ;;
      esac
      # Battery glyph by charge level (Font Awesome range, in the Nerd Font).
      if   [ "''${cap:-0}" -ge 90 ]; then ico=$''
      elif [ "''${cap:-0}" -ge 60 ]; then ico=$''
      elif [ "''${cap:-0}" -ge 40 ]; then ico=$''
      elif [ "''${cap:-0}" -ge 20 ]; then ico=$''
      else                                ico=$''; fi
      if [ -n "$text" ]; then text="$text  ·  "; fi
      text="$text''${ico} ''${cap}%''${mark}"
      if [ -n "$tip" ]; then tip="$tip
"; fi
      tip="$tip''${name}: ''${cap}%  ''${status}  ''${pw} W"
      if [ "''${cap:-100}" -lt "$low" ]; then low="$cap"; fi
    done
    if [ -z "$text" ]; then
      ${pkgs.jq}/bin/jq -cn '{text:"no batt",tooltip:"No battery present"}'
    else
      cls="good"
      if [ "$low" -lt 30 ]; then cls="warning"; fi
      if [ "$low" -lt 15 ]; then cls="critical"; fi
      ${pkgs.jq}/bin/jq -cn --arg t "$text" --arg tip "$tip" --arg c "$cls" --argjson p "$low" \
        '{text:$t,tooltip:$tip,class:$c,percentage:$p}'
    fi
  '';

  # Keybind cheatsheet overlay (Super+/): read the LIVE Hyprland binds and show
  # them in a searchable wofi list. Because it reads `hyprctl binds`, it never
  # drifts from the actual config — new binds appear automatically.
  cheatsheet = pkgs.writeShellScriptBin "hypr-cheatsheet" ''
    ${pkgs.hyprland}/bin/hyprctl binds -j \
      | ${pkgs.jq}/bin/jq -r '
          def has(m;v): ((m/v)|floor)%2==1;
          .[]
          | ([ (if has(.modmask;64) then "Super" else empty end),
               (if has(.modmask;4)  then "Ctrl"  else empty end),
               (if has(.modmask;8)  then "Alt"   else empty end),
               (if has(.modmask;1)  then "Shift" else empty end) ] | join("+")) as $m
          | (if $m == "" then .key else $m + "+" + .key end) as $combo
          | (if (.description // "") != "" then .description
             else .dispatcher + (if (.arg // "") != "" then " " + .arg else "" end) end) as $act
          | $combo + "   →   " + $act
        ' \
      | ${pkgs.wofi}/bin/wofi --dmenu --insensitive --width 780 --height 660 \
          --prompt "Hyprland keybinds" > /dev/null || true
  '';

  # --- Wired-port static-IP quick switcher (ethswitch) ---
  # Seed profiles (vendor mgmt subnets); merged at runtime with the user's
  # editable ~/.config/ethswitch/profiles (Name|CIDR|GW per line).
  ethSeedFile = pkgs.writeText "ethswitch-seed" ''
    Ubiquiti|192.168.1.22/24|192.168.1.20
    Cambium|169.254.1.3/24|169.254.1.1
    cnPilot|192.168.11.3/24|192.168.11.1
    Telrad|192.168.254.3/24|192.168.254.251
    Tarana|192.168.10.10/24|192.168.10.2
  '';
  ethswitch = pkgs.writeShellApplication {
    name = "ethswitch";
    runtimeInputs = with pkgs; [ networkmanager fzf gawk gnugrep gnused coreutils iproute2 procps ];
    text = ''
      export ETHSWITCH_SEED=${ethSeedFile}
    '' + builtins.readFile ./ethswitch.sh;
  };
  # The monitor defaults, defined ONCE here and consumed by both the declarative
  # `monitor` list below and hypr-display-guard. They were duplicated as a literal
  # in the script; a change-completeness trap waiting to happen.
  edpDefault = "eDP-1,preferred,auto,1.25";   # T480 panel: 1080p/14" is tiny at 1x
  extDefault = ",preferred,auto,1";           # any never-configured external

  # Display guard. Enforces ONE invariant, continuously:
  #
  #   no external output connected  =>  eDP-1 is enabled, whatever any file says
  #
  # nwg-displays (Super+Shift+M) persists monitor rules to
  # ~/.config/hypr/monitors.conf, which hyprland.conf sources LAST and which
  # therefore beats the declarative defaults — including `monitor=eDP-1,disable`.
  # On 2026-10-27 that blacked out the laptop with nothing plugged into HDMI and
  # there was no way back from the console; it cost a working day. Chris's rule:
  # "There's no case in which I want that to be true. I don't care if there's a
  # setting somewhere, we should ignore it."
  #
  # Runs as a daemon from exec-once (event-driven off Hyprland's socket2, so it
  # catches dock, undock AND nwg-displays' Apply), plus Super+Shift+D for an
  # unconditional reset that works with nothing on screen. Post-mortem and the
  # gaps of the earlier startup-only version are in the script header.
  #
  # hyprctl comes from ${pkgs.hyprland} by absolute path, matching `cheatsheet`
  # above — that package is already in this closure, so this adds nothing, and
  # an absolute path beats depending on the session's PATH.
  hyprDisplayGuard = pkgs.writeShellApplication {
    name = "hypr-display-guard";
    runtimeInputs = with pkgs; [ coreutils jq libnotify socat ];
    text = ''
      export HYPRCTL=${pkgs.hyprland}/bin/hyprctl
      export HYPR_EDP_DEFAULT='${edpDefault}'
      export HYPR_EXT_DEFAULT='${extDefault}'
    '' + builtins.readFile ./hypr-display-guard.sh;
  };

  # Single-instance popup launcher for the Waybar IP click (replaces nmtui-toggle;
  # nmtui is now an option *inside* ethswitch).
  ethswitchToggle = pkgs.writeShellScriptBin "ethswitch-toggle" ''
    if ${pkgs.procps}/bin/pgrep -x ethswitch >/dev/null; then
      ${pkgs.procps}/bin/pkill -x ethswitch
    else
      ${pkgs.kitty}/bin/kitty --class ethswitch-popup -e ${ethswitch}/bin/ethswitch
    fi
  '';

  # Waybar address module. Text = "<CIDR>  <suffix>" where suffix is the active
  # ethswitch profile name (when the wired port is on a profile) or "DHCP". When a
  # profile is active the module shows the WIRED interface (that's the point of the
  # tool); otherwise it shows the default-route interface (wifi). Tooltip carries
  # signal/speed + name, DHCP/Static, per-device gateway, a default-route note,
  # and a cumulative traffic snapshot.
  netAddr = pkgs.writeShellScriptBin "waybar-netaddr" ''
    ipc=${pkgs.iproute2}/bin/ip
    nmcli=${pkgs.networkmanager}/bin/nmcli
    awk=${pkgs.gawk}/bin/awk
    jq=${pkgs.jq}/bin/jq
    cat=${pkgs.coreutils}/bin/cat
    numfmt=${pkgs.coreutils}/bin/numfmt
    cut=${pkgs.coreutils}/bin/cut
    sed=${pkgs.gnused}/bin/sed
    state="''${XDG_CACHE_HOME:-$HOME/.cache}/ethswitch/state"
    defdev=$($ipc route show default 2>/dev/null | $awk '/^default/{print $5; exit}')
    ethdev=$($nmcli -t -f NAME,DEVICE connection show --active 2>/dev/null | $awk -F: '$1=="ethswitch"{print $2; exit}')
    prof=""; [ -f "$state" ] && prof=$($sed -n 's/^profile=//p' "$state")
    if [ -n "$ethdev" ] && [ -n "$prof" ]; then
      dev="$ethdev"; suffix="$prof"; name="$prof"
    elif [ -n "$defdev" ]; then
      dev="$defdev"; suffix="DHCP"
      name=$($nmcli -t -f GENERAL.CONNECTION device show "$dev" 2>/dev/null | $cut -d: -f2-)
    else
      $jq -cn '{text:"offline",tooltip:"No network connection"}'; exit 0
    fi
    cidr=$($ipc -o -4 addr show dev "$dev" 2>/dev/null | $awk '{print $4; exit}')
    gw=$($nmcli -t -f IP4.GATEWAY device show "$dev" 2>/dev/null | $cut -d: -f2)
    if $ipc -o -4 addr show dev "$dev" 2>/dev/null | $awk '/dynamic/{f=1} END{exit !f}'; then m="DHCP"; else m="Static"; fi
    if [ -d /sys/class/net/"$dev"/wireless ]; then
      sig=$($nmcli -t -f IN-USE,SIGNAL device wifi 2>/dev/null | $awk -F: '$1=="*"{print $2; exit}')
      left="''${sig:-?}%"
    else
      spd=$($cat /sys/class/net/"$dev"/speed 2>/dev/null)
      case "$spd" in 10000) left="10G";; 1000) left="1G";; 100) left="100M";; 10) left="10M";; *) left="''${spd:-?}M";; esac
    fi
    if [ "$dev" = "$defdev" ]; then droute="default route"; else droute="not default route"; fi
    rx=$($cat /sys/class/net/"$dev"/statistics/rx_bytes 2>/dev/null)
    tx=$($cat /sys/class/net/"$dev"/statistics/tx_bytes 2>/dev/null)
    rxh=$($numfmt --to=iec --suffix=B "''${rx:-0}" 2>/dev/null)
    txh=$($numfmt --to=iec --suffix=B "''${tx:-0}" 2>/dev/null)
    tip=$(printf '%s  %s\n%s  •  gw %s  •  %s\n↓ %s   ↑ %s' "$left" "''${name:-network}" "$m" "''${gw:-—}" "$droute" "''${rxh:-?}" "''${txh:-?}")
    $jq -cn --arg t "''${cidr:-—}  $suffix" --arg tip "$tip" '{text:$t,tooltip:$tip}'
  '';
in
{
  home.packages = with pkgs; [
    cheatsheet       # Super+/ keybind overlay (hypr-cheatsheet)
    ethswitch        # wired-port static-IP profile switcher (TUI)
    ethswitchToggle  # single-instance ethswitch popup for the Waybar IP click
    netAddr          # waybar-netaddr: IP/CIDR custom module
    kitty            # terminal
    swaybg           # wallpaper
    nerd-fonts.jetbrains-mono   # glyphs for the Waybar icons (else they render as boxes)
    pavucontrol      # GUI volume mixer (Waybar volume click target)
    wofi             # launcher (also in system list; harmless)
    brightnessctl    # backlight keys
    playerctl        # media keys
    grim slurp swappy  # screenshots
    cliphist         # clipboard history
    nwg-displays     # monitor arrangement/resolution GUI (Super+Shift+M, or "Displays" in wofi)
    hyprDisplayGuard # undo for the above when it blacks out the panel (Super+Shift+D)
    wl-clipboard     # wl-copy / wl-paste
    udiskie          # USB auto-mount daemon (run with --no-tray)
    upower           # detailed battery readout (the Waybar battery click target)
    libnotify        # notify-send (used by some keybinds/scripts)
  ];

  # --- Cursor + GTK/icon theme (consistent look across GTK apps) ---
  home.pointerCursor = {
    gtk.enable = true;
    package = pkgs.bibata-cursors;
    name = "Bibata-Modern-Classic";
    size = 24;
  };
  gtk = {
    enable = true;
    theme = { name = "Nordic"; package = pkgs.nordic; };
    iconTheme = { name = "Papirus-Dark"; package = pkgs.papirus-icon-theme; };
  };
  # KDE's appearance settings rewrite these GTK files as real files, so HM's
  # backup-on-activation keeps colliding with a stale *.hm-backup from the first
  # run — which FAILS the whole activation (blocking every comin deploy). HM owns
  # these declaratively; force-overwrite instead of backing up. (Cosmetic
  # side-effect: GTK apps use the Nordic theme inside KDE sessions too.)
  gtk.gtk2.force = true;                                  # ~/.gtkrc-2.0 (module's own option)
  xdg.configFile."gtk-3.0/settings.ini".force = true;
  xdg.configFile."gtk-4.0/settings.ini".force = true;

  # --- Terminal (sane defaults so Super+Return "just works") ---
  programs.kitty = {
    enable = true;
    settings = {
      font_family = "monospace";
      font_size = 11;
      background_opacity = "0.95";
      confirm_os_window_close = 0;
      scrollback_lines = 10000;
    };
  };

  # --- Hyprland compositor ---
  wayland.windowManager.hyprland = {
    enable = true;
    package = null;        # reuse the system Hyprland (programs.hyprland.enable)
    portalPackage = null;  # portals come from the system module too
    xwayland.enable = true;
    systemd.enable = true; # binds graphical-session.target so user services start

    # Write hyprland.conf (hyprlang), which the system Hyprland reads. As of HM
    # with home.stateVersion >= 26.05 the configType default FLIPPED to "lua"
    # (writes hyprland.lua, which a standard Hyprland ignores) — our shared home
    # pins 26.05, so without this the entire config silently never applied.
    configType = "hyprlang";

    settings = {
      # Displays. These are only the DEFAULTS for a monitor that has never been
      # configured — arrangement/resolution/scale are set interactively with
      # nwg-displays (Super+Shift+M), whose saved rules live in
      # ~/.config/hypr/monitors.conf and OVERRIDE these (sourced last, below).
      # Values come from edpDefault / extDefault in the let block above, which
      # hypr-display-guard also consumes — one definition, no drift.
      monitor = [ edpDefault extDefault ];

      "$mod" = "SUPER";
      "$terminal" = "kitty";
      "$fileManager" = "dolphin";
      "$menu" = "wofi --show drun";

      # Autostart: bar, notifications, wallpaper, clipboard watcher, automount,
      # polkit agent (GUI auth prompts). NOTE: hypridle is intentionally NOT here
      # — services.hypridle (below) runs it as a systemd user service bound to
      # graphical-session.target; listing it here too would start a second daemon.
      exec-once = [
        # FIRST: if this session came up with zero enabled outputs, nothing below
        # can be seen and no keybind can be found. Self-heals only that state —
        # a session with a working display is left untouched. See the script.
        "${hyprDisplayGuard}/bin/hypr-display-guard --daemon"
        "mako"
        "swaybg -m fill -i ${wallpaper}"
        "wl-paste --watch cliphist store"
        "udiskie --no-tray"   # USB auto-mount, but no tray icon (Chris's preference)
        "nm-applet --indicator"   # NetworkManager tray applet — wifi icon + manage
        "${pkgs.polkit_gnome}/libexec/polkit-gnome/polkit-gnome-authentication-agent-1"
        # Re-arm the validity fingerprint sensor: the greeter's fprint login
        # wedges the python-validity driver, so hyprlock's in-session verify won't
        # engage the reader until it's restarted. (Resume-from-sleep is handled by
        # powerManagement.resumeCommands.) Passwordless sudo on this laptop.
        "sudo systemctl restart python3-validity open-fprintd"
      ];

      env = [
        "XCURSOR_SIZE,24"
        "NIXOS_OZONE_WL,1"
      ];

      input = {
        kb_layout = "us";
        follow_mouse = 1;
        sensitivity = 0;
        touchpad = {
          natural_scroll = false;   # traditional (Windows-style) scroll direction
          tap-to-click = true;
          disable_while_typing = true;
        };
      };

      general = {
        gaps_in = 5;
        gaps_out = 10;
        border_size = 2;
        "col.active_border" = "rgba(88c0d0ee) rgba(5e81acee) 45deg";
        "col.inactive_border" = "rgba(2e3440aa)";
        layout = "dwindle";
        resize_on_border = true;
      };

      decoration = {
        rounding = 8;
        blur = {
          enabled = true;
          size = 6;
          passes = 2;
        };
        shadow = {
          enabled = true;
          range = 12;
          render_power = 3;
        };
      };

      animations = {
        enabled = true;
        bezier = [ "ease, 0.25, 0.1, 0.25, 1.0" ];
        animation = [
          "windows, 1, 4, ease, slide"
          "windowsOut, 1, 4, ease, slide"
          "border, 1, 8, ease"
          "fade, 1, 5, ease"
          "workspaces, 1, 4, ease, slide"
        ];
      };

      dwindle = {
        # `pseudotile` was removed as a dwindle option in Hyprland 0.55 (it's now
        # per-window only — via the `pseudo` dispatcher, bound to $mod+P below).
        preserve_split = true;
      };

      misc = {
        disable_hyprland_logo = true;
        force_default_wallpaper = 0;
      };

      # Hyprland 0.51 replaced the `gestures {}` block with the `gesture` keyword:
      # `gesture = <fingers>, <direction>, <action>`. 3-finger horizontal = workspaces.
      gesture = [ "3, horizontal, workspace" ];

      # --- Keybindings (Super-based, discoverable) ---
      # Ignore app maximize requests (Chrome's title-bar maximize button). Hyprland
      # honours the request but Chrome's restore button never un-maximizes, and a
      # maximized window makes every new window on the workspace stack over it
      # instead of tiling (2026-11-30). Super+Shift+F still maximizes on purpose.
      # 0.53+ syntax; windowrulev2 is a config error on 0.55.
      windowrule = [
        "suppress_event maximize, match:class .*"
        # "Smart gaps": a lone tiled window (w[tv1]) or a maximized one (f[1]) fills
        # the screen below Waybar with no border or rounding. Two or more tiled
        # windows keep the normal gaps + blue border (2026-12-01, Chris).
        "border_size 0, rounding 0, match:float false, match:workspace w[tv1]"
        "border_size 0, rounding 0, match:float false, match:workspace f[1]"
      ];
      workspace = [
        "w[tv1], gapsout:0, gapsin:0"
        "f[1], gapsout:0, gapsin:0"
      ];

      bind = [
        "$mod, Return, exec, $terminal"
        "CTRL ALT, T, exec, $terminal"   # Ubuntu-style terminal shortcut (Super+Return still works)
        "$mod, Q, killactive"
        "$mod, E, exec, $fileManager"
        "$mod, D, exec, $menu"
        "$mod, Space, exec, $menu"
        "$mod, V, togglefloating"
        "$mod, F, fullscreen"
        "$mod SHIFT, F, fullscreen, 1"   # toggle MAXIMIZE (mode 1): a maximized window makes every new window on the workspace stack over it
        "$mod, P, pseudo"
        "$mod, J, layoutmsg, togglesplit"   # togglesplit became a layoutmsg in Hyprland 0.54
        "$mod SHIFT, Q, exit"            # log out of Hyprland (back to SDDM)
        "$mod SHIFT, E, exec, wlogout -b 5 -p layer-shell"   # power/logout menu (single row)
        "$mod, slash, exec, hypr-cheatsheet"            # keybind cheatsheet overlay
        "$mod, L, exec, loginctl lock-session"
        "$mod, B, exec, google-chrome-stable"

        # Move focus (arrows + vim hjkl)
        "$mod, left, movefocus, l"
        "$mod, right, movefocus, r"
        "$mod, up, movefocus, u"
        "$mod, down, movefocus, d"
        "$mod, h, movefocus, l"
        "$mod, l, movefocus, r"
        "$mod, k, movefocus, u"
        "$mod, j, movefocus, d"

        # Workspaces 1-10
        "$mod, 1, workspace, 1"
        "$mod, 2, workspace, 2"
        "$mod, 3, workspace, 3"
        "$mod, 4, workspace, 4"
        "$mod, 5, workspace, 5"
        "$mod, 6, workspace, 6"
        "$mod, 7, workspace, 7"
        "$mod, 8, workspace, 8"
        "$mod, 9, workspace, 9"
        "$mod, 0, workspace, 10"

        # Move active window to workspace
        "$mod SHIFT, 1, movetoworkspace, 1"
        "$mod SHIFT, 2, movetoworkspace, 2"
        "$mod SHIFT, 3, movetoworkspace, 3"
        "$mod SHIFT, 4, movetoworkspace, 4"
        "$mod SHIFT, 5, movetoworkspace, 5"
        "$mod SHIFT, 6, movetoworkspace, 6"
        "$mod SHIFT, 7, movetoworkspace, 7"
        "$mod SHIFT, 8, movetoworkspace, 8"
        "$mod SHIFT, 9, movetoworkspace, 9"
        "$mod SHIFT, 0, movetoworkspace, 10"

        # Scroll through workspaces
        "$mod, mouse_down, workspace, e+1"
        "$mod, mouse_up, workspace, e-1"

        # Screenshots: region to clipboard+editor / full screen
        ", Print, exec, grim -g \"$(slurp)\" - | swappy -f -"
        "$mod, Print, exec, grim - | swappy -f -"

        # Clipboard history picker
        "$mod, C, exec, cliphist list | wofi --dmenu | cliphist decode | wl-copy"

        # Display settings GUI (arrange/resolution/scale for docked monitors)
        "$mod SHIFT, M, exec, nwg-displays"

        # ...and the undo for it. Super+Shift+D moves monitors.conf aside and
        # re-enables eDP-1 live. Deliberately adjacent to Super+Shift+M, because
        # Super+Shift+M is what breaks the display and this is how you get it
        # back. ⚠️ It must be usable with NOTHING visible on screen — that is the
        # whole point — so it is a plain keybind with no menu, no confirmation
        # and no prompt. Do not add one.
        "$mod SHIFT, D, exec, ${hyprDisplayGuard}/bin/hypr-display-guard --reset"
      ];

      # Repeatable binds (held keys): volume + brightness
      bindel = [
        ", XF86AudioRaiseVolume, exec, wpctl set-volume @DEFAULT_AUDIO_SINK@ 5%+"
        ", XF86AudioLowerVolume, exec, wpctl set-volume @DEFAULT_AUDIO_SINK@ 5%-"
        ", XF86MonBrightnessUp, exec, brightnessctl s 10%+"
        ", XF86MonBrightnessDown, exec, brightnessctl s 10%-"
      ];

      # Locked binds (work even on lock screen): mute + media
      bindl = [
        ", XF86AudioMute, exec, wpctl set-mute @DEFAULT_AUDIO_SINK@ toggle"
        ", XF86AudioMicMute, exec, wpctl set-mute @DEFAULT_AUDIO_SOURCE@ toggle"
        ", XF86AudioPlay, exec, playerctl play-pause"
        ", XF86AudioNext, exec, playerctl next"
        ", XF86AudioPrev, exec, playerctl previous"
      ];

      # Mouse: Super+LMB move, Super+RMB resize
      bindm = [
        "$mod, mouse:272, movewindow"
        "$mod, mouse:273, resizewindow"
      ];
    };

    # nwg-displays saves the GUI-configured monitor layout / workspace pinning
    # into these files. extraConfig lands at the END of hyprland.conf, so rules
    # saved there override the declarative `monitor` defaults above. Hyprland
    # watches sourced files too — hitting Apply in the GUI takes effect live.
    #
    # ⚠️ THAT OVERRIDE CAN BLACK OUT THE MACHINE, AND IT IS PERSISTENT.
    # Because these are sourced LAST, a saved rule beats the defaults above —
    # including `monitor=eDP-1,disable`. On 2026-10-21 nwg-displays wrote:
    #
    #     monitor=eDP-1,disable
    #     monitor=HDMI-A-2,1360x768@60.02,1536x0,1.0
    #
    # correct while docked. Six days later Hyprland was started with nothing on
    # HDMI: eDP-1 off, HDMI-A-2 absent, ZERO enabled outputs. Hyprland was
    # fine — it started, logged nothing, took input, ran five minutes — and drew
    # to nowhere. Plasma was unaffected (it never reads this file), which is
    # what made it look like hardware and sent the first diagnosis to the BIOS.
    #
    # Do NOT move these `source` lines above the defaults to "fix" it — that
    # would make the defaults always win and render nwg-displays useless. The
    # override is wanted; what was missing was a way back. That is
    # `hypr-display-guard`: exec-once self-heals a zero-monitor session, and
    # Super+Shift+D resets on demand without needing to see anything.
    extraConfig = ''
      source = ~/.config/hypr/monitors.conf
      source = ~/.config/hypr/workspaces.conf
    '';
  };

  # nwg-displays rewrites those two files at runtime, so HM can't manage them as
  # store symlinks (read-only). Just guarantee they exist so the `source` lines
  # above never trip Hyprland's missing-file config error.
  home.activation.ensureNwgDisplaysFiles = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    run mkdir -p "$HOME/.config/hypr"
    [ -f "$HOME/.config/hypr/monitors.conf" ]   || run touch "$HOME/.config/hypr/monitors.conf"
    [ -f "$HOME/.config/hypr/workspaces.conf" ] || run touch "$HOME/.config/hypr/workspaces.conf"
  '';

  # --- Waybar top bar ---
  programs.waybar = {
    enable = true;
    # Run as a systemd user service (Restart=on-failure) instead of exec-once,
    # so a Waybar crash restarts itself rather than leaving the session barless
    # (2026-11-30). Bound to hyprland-session.target, not graphical-session.target,
    # so it never starts inside the Plasma fallback session.
    systemd = {
      enable = true;
      targets = [ "hyprland-session.target" ];
    };
    settings.mainBar = {
      layer = "top";
      position = "top";
      height = 32;
      spacing = 6;
      modules-left = [ "hyprland/workspaces" "hyprland/window" ];
      modules-center = [ "clock" ];
      # network (just the SSID, no icon) sits right after the tray so it reads as
      # "[wifi tray icon] SSID" — nm-applet provides the wifi icon, the network
      # module provides the name (click → nmtui), no duplicated icon.
      modules-right = [ "pulseaudio" "backlight" "tray" "custom/netaddr" "custom/battery" "custom/power" ];

      "hyprland/workspaces" = {
        on-click = "activate";
        format = "{id}";
        # No persistent workspaces: show only workspaces that actually exist
        # (occupied + the focused one). When you only have one open, that's just
        # a lone "1"; numbers appear as you spread windows across workspaces.
      };
      "hyprland/window" = {
        max-length = 60;
        separate-outputs = true;
      };
      clock = {
        format = "{:%a %b %d  %I:%M %p}";   # American: weekday, month day, 12-hour AM/PM
        tooltip-format = "<tt><small>{calendar}</small></tt>";
      };
      pulseaudio = {
        format = "{icon}";
        format-muted = "";
        format-icons.default = [ "" "" ];
        tooltip-format = "Volume {volume}%";
        on-click = "pavucontrol";
        scroll-step = 5;
      };
      backlight = {
        format = "{icon}";
        format-icons = [ "" ];
        tooltip-format = "Brightness {percent}%";
        on-scroll-up = "brightnessctl s 5%+";
        on-scroll-down = "brightnessctl s 5%-";
      };
      # IP/CIDR + active profile (or DHCP); click opens the ethswitch popup.
      "custom/netaddr" = {
        exec = "waybar-netaddr";
        return-type = "json";
        interval = 5;
        signal = 8;   # ethswitch sends SIGRTMIN+8 to refresh instantly on change
        format = "{}";
        on-click = "ethswitch-toggle";
      };
      # Battery: a CUSTOM module (waybar-batteries, defined in the let block)
      # that reads /sys/class/power_supply/BAT* live and renders ONE entry per
      # present battery — so it shows BAT0 today, and the removable BAT1 will
      # appear on its own if/when the T480 firmware accepts it again (Chris is
      # trying a deep-discharge reset of the aftermarket cell). Per-battery %,
      # status arrow, and discharge/charge rate (W) in the tooltip; click for the
      # full live readout of every battery (upower -d).
      "custom/battery" = {
        exec = "${batteryStatus}/bin/waybar-batteries";
        return-type = "json";
        interval = 30;
        on-click = "kitty --title battery -e watch -n 2 upower -d";
      };
      tray = { spacing = 10; };
      # Power button — opens the same wlogout menu as Super+Shift+E.
      "custom/power" = {
        format = "⏻";
        tooltip-format = "Power menu";
        on-click = "wlogout -b 5 -p layer-shell";
      };
    };
    style = ''
      * {
        font-family: "JetBrainsMono Nerd Font", "Noto Sans", sans-serif;
        font-size: 13px;
      }
      window#waybar {
        /* Solid, matched to Chrome's vertical-tab sidebar (#2b373d, sampled
           2026-12-01) so the bar reads as part of the browser. Was Nord
           rgba(46,52,64,0.92), which rendered #2c323d over the wallpaper. */
        background: #2b373d;
        color: #d8dee9;
      }
      #workspaces button {
        padding: 0 8px;
        color: #d8dee9;
        background: transparent;
      }
      #workspaces button.active {
        background: #5e81ac;
        color: #eceff4;
        border-radius: 6px;
      }
      #clock, #pulseaudio, #backlight, #custom-netaddr, #custom-battery, #custom-power, #tray {
        padding: 0 10px;
      }
      #custom-battery.warning  { color: #ebcb8b; }
      #custom-battery.critical { color: #bf616a; }
      #custom-power { color: #d8dee9; padding: 0 12px; }
      #custom-power:hover { color: #bf616a; }
    '';
  };

  # --- Notifications ---
  services.mako = {
    enable = true;
    settings = {
      background-color = "#2e3440";
      text-color = "#d8dee9";
      border-color = "#5e81ac";
      border-radius = 8;
      default-timeout = 6000;
      font = "Noto Sans 11";
    };
  };

  # --- Lock screen ---
  programs.hyprlock = {
    enable = true;
    settings = {
      general = {
        hide_cursor = true;
        grace = 2;          # 2s grace so a stray keypress doesn't force re-auth
      };
      # Fingerprint unlock. hyprlock talks to fprintd directly (DBus), separate
      # from the password PAM path — so it must be enabled HERE, not just in PAM.
      # Runs a verify loop in the background: touch the sensor any time to unlock.
      auth = {
        fingerprint = {
          enabled = true;
          ready_message = "Scan fingerprint or type password";
          present_message = "Scanning…";
        };
      };
      background = [{
        color = "rgba(46, 52, 64, 1.0)";
      }];
      input-field = [{
        size = "260, 50";
        position = "0, -60";
        halign = "center";
        valign = "center";
        outline_thickness = 2;
        # Keep the field visible even when empty so the password box is always
        # on screen — no "press a key to reveal" step (which used to swallow the
        # first keystroke as a stray space). Tap the fingerprint or just type.
        fade_on_empty = false;
        placeholder_text = "<i>Fingerprint or password…</i>";
      }];
      label = [{
        text = "$TIME";
        font_size = 56;
        position = "0, 120";
        halign = "center";
        valign = "center";
      }];
    };
  };

  # --- Idle behaviour: lock at 5m, screen off at 6m, suspend at 12m ---
  services.hypridle = {
    enable = true;
    settings = {
      general = {
        lock_cmd = "pidof hyprlock || hyprlock";
        before_sleep_cmd = "loginctl lock-session";
        after_sleep_cmd = "hyprctl dispatch dpms on";
      };
      listener = [
        { timeout = 300; on-timeout = "loginctl lock-session"; }
        { timeout = 360; on-timeout = "hyprctl dispatch dpms off"; on-resume = "hyprctl dispatch dpms on"; }
        { timeout = 720; on-timeout = "systemctl suspend"; }
      ];
    };
  };

  # --- Launcher styling (wofi) ---
  programs.wofi.enable = true;

  # --- Power / logout menu (Super+Shift+E) ---
  # Text-button overlay (no icon-path dependency, so it can't render blank).
  # "Logout" uses Hyprland's own exit dispatcher; "Lock" reuses hyprlock.
  programs.wlogout = {
    enable = true;
    layout = [
      { label = "lock";     text = "Lock";     keybind = "l"; action = "loginctl lock-session"; }
      { label = "logout";   text = "Logout";   keybind = "e"; action = "hyprctl dispatch exit"; }
      { label = "suspend";  text = "Suspend";  keybind = "s"; action = "systemctl suspend"; }
      { label = "reboot";   text = "Reboot";   keybind = "r"; action = "systemctl reboot"; }
      { label = "shutdown"; text = "Shutdown"; keybind = "p"; action = "systemctl poweroff"; }
    ];
    style = ''
      * {
        font-family: "JetBrainsMono Nerd Font", sans-serif;
        font-size: 18px;
        color: #d8dee9;
      }
      window { background-color: rgba(46, 52, 64, 0.85); }
      button {
        color: #d8dee9;
        background-color: #3b4252;
        border: 2px solid #434c5e;
        border-radius: 18px;
        margin: 18px;
        background-repeat: no-repeat;
        background-position: center 28%;
        background-size: 40px;
        transition: all 0.2s cubic-bezier(0.4, 0, 0.2, 1);
      }
      button:focus, button:hover {
        background-color: #434c5e;
        border-color: #88c0d0;
        border-width: 3px;
        color: #eceff4;
      }
      #lock     { background-image: image(url("${pkgs.wlogout}/share/wlogout/icons/lock.png")); }
      #logout   { background-image: image(url("${pkgs.wlogout}/share/wlogout/icons/logout.png")); }
      #suspend  { background-image: image(url("${pkgs.wlogout}/share/wlogout/icons/suspend.png")); }
      #reboot   { background-image: image(url("${pkgs.wlogout}/share/wlogout/icons/reboot.png")); }
      #shutdown { background-image: image(url("${pkgs.wlogout}/share/wlogout/icons/shutdown.png")); }
    '';
  };
}
