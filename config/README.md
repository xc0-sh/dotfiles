# Desktop configuration

Stage-2 desktop parity with `loki` is split cleanly across two repositories, both
applied during `setup/bootstrap.sh`:

- **`xc0-sh/dotfiles` (this repository — packages + greetd + DMS):** installs the
  signed Debian 13 (`trixie`), targeted `trixie-backports`, and Dux OBS packages,
  configures `greetd` + `dms-greeter`, runs
  `dms setup headless --compositor hyprland --terminal kitty --skip-existing` as the
  login user to generate `hypr/dms/*.lua` and DMS's Matugen palette targets, and
  stages system-owned session glue under `/usr/local/share/xc0-desktop`.
- **`xcloud-gg/dotfiles` (personal theme and desktop config):** cloned and verified
  by `setup/bootstrap.sh` as the login user right after `dms setup headless`, applied
  transactionally via `chezmoi` (`hyprland.lua`, `hypr/xcloud/binds.lua`,
  host-rendered `hypr/xcloud/hardware.lua`, `kitty/kitty.conf`, `gtk-3.0`,
  `gtk-4.0`, `qt6ct`, host-rendered `uwsm/env`, and `~/.local/bin/xcloud-dots`), and
  finished with `xcloud-dots theme green` to pin the DMS Matugen seed to `#00FF00`
  (`scheme-vibrant`, Material spec `2025`, plus solid `#00FF00` window borders).

This repository stages only the session files neither DMS nor `xcloud-gg/dotfiles`
owns, copying the entries listed in `manifest.txt` to root-owned
`/usr/local/share/xc0-desktop` and linking each leaf into the selected user's
`.config`:

- `xdg-desktop-portal/hyprland-portals.conf` — portal ordering (GTK for file
  selection, Hyprland for screen sharing).
- `uwsm/env-hyprland` — UWSM Hyprland environment hook inheriting Debian's
  `/etc/default/keyboard` layout (`XKB_DEFAULT_LAYOUT`), sourced alongside
  `xcloud-gg/dotfiles`'s host-rendered `~/.config/uwsm/env`.
- `autostart/*` — NetworkManager applet, Blueman, and the polkit agent, launched
  through XDG autostart.

Conflicting files, directories, and symlinks are moved alongside the destination as
`NAME.xc0-backup[.N]`, never deleted. Unrelated files are left alone. Both the
dotfiles transaction and the link helper refuse symlinked parent directories and run
as the login user, never root. Repeating bootstrap is idempotent: unchanged
`chezmoi` targets and existing links are left alone, and any failed dotfiles staging
or `chezmoi apply` restores the previous `~/.local/share/chezmoi` source checkout.
The `xc0-sh/dotfiles` Git checkout can stay root-owned and need not live in the
user's home; GNU stow is not needed.

UWSM starts the session, propagates its environment and manages native graphical
units and XDG autostart lifetimes. PipeWire supplies its own sockets/services.
Applets and polkit use XDG autostart. The GTK portal handles file selection,
Hyprland handles screen sharing.

## First login

At greetd's `dms-greeter` login screen (vt 7), enter the user's existing credentials;
there is no autologin or default password. The offered session is native Wayland
Hyprland. `Ctrl+Alt+F2` is a rescue TTY. The Dux desktop (DMS bar, `dux-search`
launcher, `kitty` terminal) loads with the `#00FF00` green theme (`generateThemeAtStartup`
in `~/.config/dms/settings.json`), custom Hyprland/xCloud binds (`Super+Alt+H` for
the hotkey cheatsheet), Kitty config, and GTK 3/4 + Qt 6 (`qt6ct`/Fusion) palette
wiring from `xcloud-gg/dotfiles`.

## Repository boundary

Personal dotfiles and theme files are applied from `xcloud-gg/dotfiles` rather than
duplicated in `config/desktop/`, while DMS-generated `hypr/dms/*.lua` and Matugen
color outputs remain owned by DMS so runtime keybind/theme regeneration continues to
work. No ported Arch scripts, secrets, or default passwords are used.
