# Standalone post-install desktop bootstrap

The ISO installs **only a simple Debian base**. It does not invoke this script.
After the base has been installed **and booted**, the operator runs this separate
Git-driven entrypoint from a reviewed, pinned checkout. The selected login user
and its operator-supplied password must already exist. No desktop configuration
is baked into the ISO or applied from its late command.

```sh
sudo sh /opt/xc0/dotfiles/setup/bootstrap.sh --profile stable --user marius --dry-run
sudo sh /opt/xc0/dotfiles/setup/bootstrap.sh --profile stable --user marius
```

Standalone interface:

```text
bootstrap.sh --profile {testing|stable|loki|thor|baldr|generic|qemu} --user USER [--ref REF] [--dry-run] [--nvidia-prepared]
bootstrap.sh --help
```

- Both `--profile` and `--user` are required. The user must already exist, have a
  normal login UID and a real, absolute home directory. Root is not a login user.
- `--ref REF` (optional) selects the `xcloud-gg/dotfiles` commit, tag, or branch
  applied on top of `dms setup` (default: the reviewed commit SHA pinned in
  `setup/bootstrap.sh` and `VERSIONS.md`).
- All host profiles (`loki`, `thor`, `baldr`, `generic`, `qemu`) require Debian 13
  (`trixie`): the Dux/DMS desktop is published for `Debian_13` only (no
  testing/forky target yet). The Hyprland base uses `trixie-backports`; the Dux
  packages use the signed Dux OBS repo. `loki` additionally installs laptop
  power-profile extras (`packages/loki.txt`). Bootstrap does **not** upgrade
  between Debian suites or configure NVIDIA drivers.
- Manual invocation through `sh` is supported:
  `sudo sh /opt/xc0/dotfiles/setup/bootstrap.sh --profile "$PROFILE" --user marius`.
  `stable` selects `trixie` and derives `loki`, `thor`, or `baldr` from the
  hostname, otherwise `generic`. `testing` is preserved as an explicit `forky`
  profile name: on `loki`, `thor`, or `baldr` it is refused as a host/suite
  mismatch, and on any other host preflight explicitly refuses `forky` until
  upstream publishes a `forky` Dux repository. Both aliases still validate
  `os-release`.
- `thor` additionally requires `--nvidia-prepared` and an already-installed Debian
  `nvidia-driver` package. This acknowledges separate driver/kernel preparation;
  it is not a claim that the physical machine or GPU has been validated.
- `--dry-run` validates the host and prints the proposed operations without
  changing packages, files, services, users, or logs. Run it as root, too.
- Success is exit 0. Invalid input, unsupported hosts, package errors, or failed
  configuration return nonzero; the caller must preserve that failure and its log.
- Run directly, with Bash, or with `sh`; a POSIX-compatible initial guard
  re-execs Bash before the implementation's Bash-only syntax is read.

The rest of this document describes the implementation and validation boundaries.

## Thor first run

On Thor, clone the exact full commit printed in `/etc/xc0-next-steps`, then run
the repository-root `FIRST-RUN.sh` as `marius`:

```sh
./FIRST-RUN.sh --check
./FIRST-RUN.sh --apply
```

The check requires a working root Snapper configuration and APT hook. Thor's
595 NVIDIA branch pin, open DKMS module, Secure Boot MOK enrollment, and reboot
remain manual hardware steps; the script verifies them but does not perform them.
The desktop bootstrap validates APT origins against Debian plus the pinned Dux OBS
repository; any other third-party repository (such as NVIDIA's) visible to
`apt-cache policy` still stops the script rather than being silently tolerated.
It installs xccode only from an explicit signed release selected at run time,
after authenticated `gh` download and an out-of-band-confirmed signing-key
fingerprint. Install xccode before adding the NVIDIA repository, as the host
install order specifies. xccode provider secrets remain operator-entered. The
desktop bootstrap still has its own dry-run and explicit apply confirmation.
After manual NVIDIA preparation, rerun with `--no-xccode`; if its NVIDIA APT
source is visible to `apt-cache policy`, prepare the approved Debian/Dux-only
APT configuration manually and rerun. FIRST-RUN never disables or edits
repository definitions.

## Package policy and session

Signed Debian repositories plus the pinned Dux OBS repository are used. Before
installation, apt's loaded origin/codename metadata must match this profile's Debian
base, updates, security, backports, and the `home:duxlabs-dev` OBS origin (signed by
the bundled `duxlabs.gpg`). Any other origin (including other OBS projects or
NVIDIA's repository) is rejected. Base installation owns the base/security sources;
this script does not replace them or run a distribution/full upgrade. An apt update
warning/failure is fatal; installation uses `--no-install-recommends --no-remove`
and never suppresses an apt/dpkg failure.

Only `hyprland`, `uwsm`, `xdg-desktop-portal-hyprland`, and `hyprland-guiutils`
are selected from `trixie-backports` (persistent preference 990; `libxkbcommon0`
and matching ABI deps are also preferred at 990). The Dux desktop — `dms`,
`dux-greeter`, `dux-search`, `matugen`, `dgop`, `quickshell` — comes from the Dux
OBS `Debian_13` repo (`packages/dux.txt`). `quickshell` is taken from Dux OBS
rather than `trixie-backports` so its `libcpptrace` ABI matches `libdux-qt-runtime0`
(backports `quickshell` depends on conflicting `libcpptrace1`); `dux-pin.pref`
keeps non-allowlisted OBS packages at priority 100 and blocks `*-git` snapshots
at `-1`. This does not backport PipeWire, replace the kernel, add a foreign
architecture, or change GPU drivers.

`packages/common.txt` is a deliberately reduced core: greetd, Kitty, Thunar,
Firefox ESR, Xwayland, Qt Wayland support, NetworkManager and its applet,
Bluetooth/Blueman, PipeWire, polkit, GTK/Hyprland portals, fonts and
clipboard/screenshot tools. No Rust/compiler stack or downloaded rice binaries.
`packages/upstream.txt` lists **deferred**, not installed, cosmetic extras.

greetd + `dms-greeter` is the login manager (vt 7), running as a dedicated
unprivileged `greeter` account with a private `/var/cache/dms-greeter`. It
authenticates the real user through PAM; there is no default password or autologin.
The offered session is native Wayland Hyprland. Desktop responsibilities are split
between two repositories: `xc0-sh/dotfiles` owns packages, `greetd` + `dms-greeter`,
DMS base generation, and system session glue, while `xcloud-gg/dotfiles` owns the
operator's personal theme and desktop config. As the target login user, bootstrap
runs `dms setup headless --compositor hyprland --terminal kitty --skip-existing` to
generate `hypr/dms/*.lua` and palette targets, clones and verifies
`https://github.com/xcloud-gg/dotfiles.git` into `~/.local/share/chezmoi` inside a
rollback-guarded source transaction, applies it with `chezmoi` (installing the
SHA256-pinned `chezmoi` binary into `~/.local/bin/chezmoi` when not preinstalled),
runs `xcloud-dots theme green` to pin the `#00FF00` green theme, verifies the final
`~/.config/hypr/hyprland.lua` with `Hyprland --verify-config`, and links the staged
manifest (`hyprland-portals.conf`, `uwsm/env-hyprland`, XDG autostart). UWSM owns
the session environment, portal activation, native graphical-session units and XDG
autostart lifecycle; bootstrap never runs `systemctl --user` as root or connects to
a user's existing bus. A rescue login remains on Ctrl+Alt+F2. See
[the configuration guide](../config/README.md).

The exact session filename is `xc0-hyprland.desktop`, installed in
`/usr/share/wayland-sessions/` (and staged in
`/usr/local/share/xc0-desktop/wayland-sessions/`) — a UWSM launcher, not an
unmanaged upstream launcher. Bootstrap never configures greetd autologin or a
default password.

## Network handoff (next reboot, not during script execution)

Stock d-i DHCP Ethernet and IPv6-auto interfaces, and ordinary `wpa-ssid` /
`wpa-psk` Wi-Fi stanzas, are retained verbatim in `/etc/network/interfaces`.
NetworkManager's Debian ifupdown plugin is enabled with `managed=true` so it
imports those connections on the next boot. Existing Wi-Fi credentials are
neither printed nor copied into this repository. Imported connections are
read-only in NM; new/edited profiles belong in its normal keyfile store.

Bootstrap masks **both** `networking.service` and udev's `ifup@.service` using
offline `systemctl --root=/`, then enables NetworkManager for the next boot.
It does not call ifdown, restart networking, rewrite resolv.conf, or stop the
current base-system connection. During apt installation, a temporary `policy-rc.d`
returns 101 to prevent maintainer scripts from starting services; any previous
site policy (even a symlink) is restored on success or failure.

Static IPs, bridges, external includes, hook commands, enterprise Wi-Fi and
nonempty `/etc/network/interfaces.d` are deliberately refused before any package
or file change. Prepare tested NM profiles and leave only loopback in interfaces
before retrying such hosts. The migration is not an unattended replacement for
an existing server's custom networking. Validate Wi-Fi/DNS after the first reboot;
the code/unit/container checks do not establish real network reconnection.

## Preservation, reruns and logs

- Run before the first graphical login. Bootstrap enables next-boot services but
  does not restart an existing session or reboot the machine. Existing alternative
  display managers are refused, not silently replaced.
- System files are atomically replaced only when different, with previous data
  retained under root-only `/var/backups/xc0-bootstrap-XXXXXXXX/`.
- Managed configuration is staged in root-owned `/usr/local/share/xc0-desktop`,
  not linked to an editable Git working tree. All home-directory operations
  (`dms setup`, `xcloud-gg/dotfiles` staging/`chezmoi apply`/`xcloud-dots theme green`,
  `Hyprland --verify-config`, and the home-link helper) run as the selected user,
  never root. Any failure during dotfiles replacement, `chezmoi apply`, or theme
  pinning restores the previous `~/.local/share/chezmoi` source checkout.
  Conflicting manifest leaves are moved to `NAME.xc0-backup[.N]`; unrelated data is
  preserved. Correct links and unchanged `chezmoi` targets are left unchanged on
  subsequent runs.
- A real run takes an exclusive lock and writes a root-readable log under
  `/var/log/xc0-bootstrap/`. Errors include the stage and exit status. A previous
  `last-success` is historical, not proof that a later failed run succeeded.
- Exact installed versions (including dependencies) are recorded in
  `/var/lib/xc0-bootstrap/packages.tsv`; selected apt policies and successful
  profile/user metadata are adjacent. Apt repositories intentionally track signed
  security/maintenance updates: the Git pin does **not** pin all Debian packages
  forever. Because Debian 13 (`trixie`) does not package `chezmoi`, bootstrap
  installs the SHA256-pinned `chezmoi` release into the login user's
  `~/.local/bin/chezmoi` when `chezmoi` is not already available.

Bootstrap rejects non-Debian systems, including the Arch build workstation.
Do not try to run it there. `--help`, lint and deterministic fixture tests are safe
without invoking the host bootstrap. See [tests/bootstrap](../tests/bootstrap/README.md).

## Validation limits

The optional container test installs actual Debian packages twice, verifies Lua
parsing, checks policy/config preservation and inspects offline enablement in a
2 GB memory limit. It is not a graphical boot test, a measured 2 GB desktop RAM
budget, or proof of lock/suspend, audio, Wi-Fi, Bluetooth, portals, touch/pen,
multi-monitor, or NVIDIA correctness. Those require a booted VM / actual hardware.
Thor's proprietary driver and kernel compatibility, Steam/i386 compatibility,
and a physical Wayland session remain separate prerequisites and validation work.
