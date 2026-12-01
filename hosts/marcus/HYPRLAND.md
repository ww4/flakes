# Marcus — Hyprland quick start

Beginner cheatsheet for the Hyprland desktop configured in `hyprland.nix`.
KDE Plasma 6 is still installed — at the **SDDM login screen**, click the
session menu (bottom-left) and pick **Hyprland** or **Plasma** anytime.

`Super` = the Windows/Meta key.

> **Forget a shortcut? Press `Super` + `/`** to pop up a searchable on-screen
> list of every keybind (generated live from the running config).

## Essentials
| Keys | Action |
|------|--------|
| `Super` + `/` | **Show all keybinds** (searchable overlay) |
| `Super` + `Return` | Open terminal (kitty) |
| `Ctrl` + `Alt` + `T` | Terminal (Ubuntu-style; same as Super+Return) |
| `Super` + `Shift` + `Return` | Terminal in a new Chrome tab (byobu via ttyd) |
| `Super` + `D` (or `Space`) | App launcher (wofi) |
| `Super` + `E` | File manager (Dolphin) |
| `Super` + `B` | Browser (Chrome) |
| `Super` + `Q` | Close focused window |
| `Super` + `L` | Lock screen (fingerprint or password) |
| `Super` + `Shift` + `E` | Power menu — Lock / Logout / Suspend / Reboot / Shutdown |
| `Super` + `Shift` + `Q` | Log out of Hyprland (back to SDDM → switch user / pick Plasma) |

## Windows & workspaces
| Keys | Action |
|------|--------|
| `Super` + arrows / `h j k l` | Move focus |
| `Super` + `1`–`0` | Switch to workspace 1–10 |
| `Super` + `Shift` + `1`–`0` | Move window to workspace |
| `Super` + scroll | Cycle workspaces |
| `Super` + `F` | Fullscreen |
| `Super` + `Shift` + `F` | Toggle maximize. If new windows stack on top of each other instead of tiling, a window is maximized; press this on it |
| `Super` + `V` | Toggle floating |
| `Super` + `J` | Toggle split direction |
| `Super` + drag (LMB/RMB) | Move / resize window |

## Media, screenshots, clipboard
| Keys | Action |
|------|--------|
| Volume / brightness keys | Adjust (held = repeat) |
| Play/Next/Prev keys | Media control (playerctl) |
| `Print` | Screenshot a region → edit (swappy) |
| `Super` + `Print` | Screenshot whole screen → edit |
| `Super` + `C` | Clipboard history picker |
| `Super` + `Shift` + `M` | Display arrangement GUI (nwg-displays) |
| `Super` + `Shift` + `D` | **Reset displays** — re-enable the laptop panel (works blind) |

## Monitors & docking
Press **`Super` + `Shift` + `M`** (or launch **Displays** from wofi) to open
**nwg-displays** — a GUI where you drag monitors to arrange them and set each
one's resolution, refresh rate, scale, and rotation. Hit **Apply** and it takes
effect immediately.

- Settings persist across replug/reboot: the GUI saves to
  `~/.config/hypr/monitors.conf`, which Hyprland loads on every start.
- Saved settings **override** the defaults in `hyprland.nix` (laptop panel at
  1.25× scale; a never-configured external comes up at native resolution, 1×).
- The GUI can also pin workspaces to specific monitors (saved to
  `~/.config/hypr/workspaces.conf`).

### The laptop panel can never be left dark

**`Super` + `Shift` + `D`** resets the display: it moves `monitors.conf` aside
(timestamped, never deleted) and re-enables the laptop panel immediately. It is a
plain keybind with no menu and no confirmation **so that it works when you cannot
see anything** — that is the entire point of it.

You should rarely need it, because `hypr-display-guard` runs for the whole session
and enforces one rule:

> **No external display connected ⇒ the laptop panel is on, whatever
> `monitors.conf` says.** With an external connected your saved layout is
> honoured, including switching the panel off.

It reacts to dock, undock, and to hitting **Apply** in nwg-displays, so turning the
panel off while undocked simply will not stick. Your docked layout is *overridden*,
never edited, so it comes back as soon as you dock again.

**Why this exists.** On 2026-10-21 nwg-displays saved `monitor=eDP-1,disable`
alongside a 1360x768 HDMI display — correct while docked. Six days later Hyprland
started with nothing on HDMI: panel off, HDMI-A-2 absent, **zero enabled outputs**.
Hyprland was entirely healthy — it started, logged nothing, accepted keyboard
input and ran for five minutes — and drew to nowhere. Plasma was unaffected
because Plasma never reads that file, which is what made it look like a hardware
or BIOS fault. It cost a working day.

## Top bar (Waybar) — clickable bits
The items along the top respond to clicks:
| Click | Does |
|-------|------|
| **⏻** (far right) | Power menu (same as `Super` + `Shift` + `E`) |
| Volume icon | Open the mixer (pavucontrol); **scroll** the icon to adjust |
| Brightness icon | **scroll** to adjust |
| Wifi tray icon | NetworkManager applet (connect / manage wifi) |
| **IP address** (e.g. `10.240.0.29/22`) | Open **ethswitch** (below) |

## ethswitch — quick wired-port IP
Click the **IP address** on the bar to pop up `ethswitch` — a menu that sets the
**wired ethernet** port to a vendor's management subnet in one step (for
configuring gear in the field). Arrow/type to a row, Enter applies:
- **A vendor profile** (Ubiquiti, Cambium, cnPilot, Telrad, Tarana, …) → sets the
  wired NIC to that IP + gateway instantly. The bar then shows that IP + the name.
- **+ New** → add your own (name / IP-CIDR / gateway); saved to
  `~/.config/ethswitch/profiles` so it persists and appears next time.
- **↻ DHCP** → revert the wired port to automatic.
- **⇄ Default route via wired [ON/OFF]** → toggle whether the wired port becomes
  your internet route. OFF = management-only (wifi stays your internet); ON = wired takes over.
- **⚙ nmtui** → the full NetworkManager text UI.

The IP tooltip shows signal/speed, DHCP/Static, gateway, whether it's the default
route, and a traffic counter. Seed profiles live in `hyprland.nix` (`ethSeedFile`);
your own go in the user file above.

## Auto behaviour
- **Lock screen** (sleep/idle) accepts your **fingerprint** or password; the
  password box stays visible so you can just start typing (no "press a key to
  reveal" step).
- Touchpad uses **traditional** scroll direction (content moves with the scroll
  keys, Windows-style) — flip `input.touchpad.natural_scroll` to change it.
- **Lock** after 5 min idle, **screen off** at 6 min, **suspend** at 12 min (hypridle).
- Wallpaper is a solid Nord background (swaybg) — swap for an image via hyprpaper later.
- USB drives automount (udiskie tray icon); GUI password prompts work (polkit agent).

## Tweaking
Everything is declarative. Edit `hosts/marcus/hyprland.nix`, open a flake PR,
and after merge comin applies it. Common first tweaks:
- **Monitor layout/resolution/scale:** no editing needed — use `Super` + `Shift` + `M` (nwg-displays); `Super` + `Shift` + `D` resets it if the screen goes dark.
- **Idle timeouts:** the `listener` blocks in `services.hypridle.settings`.
- **Bar contents:** `programs.waybar.settings.mainBar.modules-*`.

## Terminals in Chrome tabs

Open **http://localhost:7681** in Chrome, or press **Super+Shift+Return** (opens it as a new tab in your Chrome window). Each tab is a byobu session (served by
`ttyd`, a user service; see `ttyd.nix`). It is reachable from marcus itself only.

- **Closing or reloading a tab doesn't kill anything.** The session detaches,
  and the next tab you open resumes it. Type `exit` to end a session for good.
- If every session is already open in a tab, a new tab starts a new session.
- Chrome keeps **Ctrl+W** (closes the tab; the session survives), Ctrl+T, Ctrl+N
  and **F5** (reload) for itself. Byobu's other F-keys (F2 new window, F3/F4
  switch) work.
- Copy/paste: Ctrl+Shift+C / Ctrl+Shift+V, the same as kitty.
