# Stage 2 tests

Run from the repository root, as the normal user:

```sh
bash -n FIRST-RUN.sh setup/bootstrap.sh setup/link-config.sh setup/session.sh tests/bootstrap/container-smoke.sh
shellcheck FIRST-RUN.sh setup/bootstrap.sh setup/link-config.sh setup/session.sh config/desktop/uwsm/env-hyprland tests/bootstrap/container-smoke.sh
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s tests/bootstrap -v
```

The Python suites (`test_bootstrap.py` and `test_first_run.py`) use temporary
fixtures (preferring `/tmp/opencode`) and source functions without running their
host entrypoints. Root-required operations are mocked. Tests cover argument, user,
and Debian 13 (`trixie`) suite validation, host/suite mismatch and explicit
`forky` refusal guards, read-only stock networking, rejection of unsafe custom
networking, scoped Hyprland backports + Dux OBS package plans, APT origin and
`duxlabs.gpg` signature pinning, dry-run nonmutation, fatal apt errors, exact
service-policy restoration including symlinks, atomic system-file preservation,
user-config backup/idempotence, refusal of symlinked home-config parents, and
`FIRST-RUN.sh` Snapper/archive/signature gates. No host package manager, service,
user, desktop, or configuration is changed.

## Optional real-package smoke check

Requires **rootless** Podman and an already cached, digest-pinned Debian 13
(`trixie`) base image. This test refuses host root, mutable image tags, and
unknown profiles. It does not pull images. Both `generic` and `loki` run on
`trixie`.

```sh
bash tests/bootstrap/container-smoke.sh DEBIAN_13_IMAGE@sha256:DIGEST generic
bash tests/bootstrap/container-smoke.sh DEBIAN_13_IMAGE@sha256:DIGEST loki
```

Only the source repository is mounted, **read-only**. No devices, system bus,
home directory, or other host paths are exposed. The disposable container is
limited to 2 GB RAM, two CPUs, and 512 PIDs. Signed apt downloads require network
access and container disk space. It adds the init/base commands that OCI slim
images omit but d-i installs, then runs a real dry-run and two installations.
Source is copied to an immutable container-local test snapshot before execution,
so concurrent repository edits cannot invalidate Bash's open-script read offset.
`SYS_NICE` is included in the container's capability bounding set so Debian's
file-capability-bearing Hyprland executable can run its parser in a rootless user
namespace with `no-new-privileges`.

Assertions: `dms setup headless` generates `~/.config/hypr/hyprland.lua` and
Hyprland `--verify-config` succeeds as an unprivileged user; package operations
succeed; original config and site policy survive; rerunning creates no second
user-config backup; ifupdown is masked and `greetd` / NetworkManager / Bluetooth
are enabled offline (`power-profiles-daemon` on `loki`); PipeWire is not a
backport and no kernel image was pulled in. The last line must be:

```text
CONTAINER SMOKE OK (package/config checks only; no graphical session was started)
```

The container has no running systemd/login/Wayland session. It cannot test PAM
login, XDG autostart execution, rendering, lock authentication, actual session
cleanup, portal interaction, reconnection after reboot, suspend, or hardware.
Those are integration / QEMU / physical-machine tests, not inferred successes.
