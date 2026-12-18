"""Deterministic, unprivileged tests. Never run bootstrap against the host."""

import configparser
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
BOOTSTRAP = ROOT / "setup/bootstrap.sh"
LINKER = ROOT / "setup/link-config.sh"
TEMP_ROOT = Path("/tmp/opencode")
if not TEMP_ROOT.is_dir():
    TEMP_ROOT = Path(tempfile.gettempdir())


class BootstrapTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="bootstrap-test-", dir=TEMP_ROOT)
        self.addCleanup(self.temp.cleanup)
        self.work = Path(self.temp.name)

    def bash(self, body, *args, source=BOOTSTRAP, ok=True):
        result = subprocess.run(
            ["bash", "-c", 'source "$1"; shift; ' + body, "test", str(source), *map(str, args)],
            text=True, capture_output=True, cwd=ROOT,
            env={**os.environ, "PYTHONDONTWRITEBYTECODE": "1"},
        )
        if ok:
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        else:
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        return result

    def os_release(self, contents):
        path = self.work / "os-release"
        path.write_text(contents)
        return path

    def config_fixture(self):
        source = self.work / "staged"
        home = self.work / "home"
        (source / "desktop/app").mkdir(parents=True)
        home.mkdir()
        (source / "desktop/app/config").write_text("managed\n")
        (source / "manifest.txt").write_text("# comment\napp/config\n")
        return source, home

    def test_help_is_unprivileged_and_side_effect_free(self):
        for shell in ("bash", "sh"):
            result = subprocess.run([shell, str(BOOTSTRAP), "--help"], text=True, capture_output=True)
            self.assertEqual(result.returncode, 0)
            self.assertIn("--profile PROFILE --user USER", result.stdout)
            self.assertIn("13/trixie", result.stdout)

    def test_bad_arguments(self):
        cases = [[], ["--profile", "generic"], ["--profile", "../loki", "--user", "alice"],
                 ["--profile", "generic", "--user", "root"], ["--profile", "generic", "--user", "-bad"],
                 ["--profile", "generic", "--user", "alice;id"], ["--profile"], ["--user"],
                 ["--profile", "qemu", "--profile", "loki", "--user", "alice"],
                 ["--profile", "qemu", "--user", "alice", "--nvidia-prepared"],
                 ["--profile", "loki", "--user", "alice", "--nvidia-prepared"],
                 ["--profile", "qemu", "--user", "alice", "--unknown"]]
        for case in cases:
            with self.subTest(args=case):
                self.bash('parse_args "$@"', *case, ok=False)

    def test_all_host_profiles_map_to_trixie(self):
        for profile in ("loki", "thor", "baldr", "generic", "qemu"):
            result = self.bash('parse_args --profile "$1" --user marius; printf "%s" "$SUITE"', profile)
            self.assertEqual(result.stdout, "trixie")

    def test_profile_aliases_derive_host_and_enforce_host_suite_guard(self):
        for alias, host, profile, suite in (("stable", "loki", "loki", "trixie"),
                                             ("stable", "baldr", "baldr", "trixie"),
                                             ("stable", "vm-test", "generic", "trixie"),
                                             ("stable", "thor", "thor", "trixie"),
                                             ("testing", "vm-test", "testing", "forky")):
            with self.subTest(alias=alias, host=host):
                result = self.bash('host=$2; hostname() { echo "$host"; }; '
                                   'if [[ $host == thor ]]; then extra=--nvidia-prepared; else extra=""; fi; '
                                   'parse_args --profile "$1" --user marius ${extra:+"$extra"}; '
                                   'printf "%s %s" "$PROFILE" "$SUITE"', alias, host)
                self.assertEqual(result.stdout, f"{profile} {suite}")
        for trixie_host in ("loki", "thor", "baldr"):
            with self.subTest(trixie_host=trixie_host):
                result = self.bash(
                    'host=$1; hostname() { echo "$host"; }; parse_args --profile testing --user marius',
                    trixie_host, ok=False,
                )
                self.assertIn(f"{trixie_host} requires the stable (trixie) profile", result.stderr)

    def test_forky_suite_is_explicitly_guarded_in_preflight_and_configure_apt(self):
        for call in (
            'hostname() { echo vm-test; }; parse_args --profile testing --user marius; check_suite_support',
            'hostname() { echo vm-test; }; id() { echo 0; }; parse_args --profile testing --user marius; preflight',
            'PROFILE=testing SUITE=forky DRY_RUN=1; configure_apt',
        ):
            with self.subTest(call=call):
                result = self.bash(call, ok=False)
                self.assertIn("Debian 13 (trixie) only", result.stderr)

    def test_thor_requires_acknowledgement_and_prepared_debian_driver(self):
        self.bash('PROFILE=thor; check_nvidia_preparation', ok=False)
        self.bash('PROFILE=thor; NVIDIA_PREPARED=1; dpkg-query() { echo missing; }; check_nvidia_preparation', ok=False)
        self.bash('PROFILE=thor; NVIDIA_PREPARED=1; dpkg-query() { echo installed; }; check_nvidia_preparation')

    def test_debian_suite_guard(self):
        fixtures = [("debian", "trixie", "13", "generic", True),
                    ("debian", "trixie", "13.8", "loki", True),
                    ("arch", "", "", "loki", False),
                    ("ubuntu", "trixie", "13", "generic", False),
                    ("debian", "forky", "", "generic", False),
                    ("debian", "forky", "", "loki", False),
                    ("debian", "trixie", "12", "generic", False)]
        for os_id, codename, version, profile, ok in fixtures:
            with self.subTest(os_id=os_id, codename=codename, profile=profile):
                path = self.os_release(f'ID="{os_id}"\nVERSION_CODENAME={codename}\nVERSION_ID="{version}"\n')
                self.bash('parse_args --profile "$1" --user marius; check_os_release "$2"', profile, path, ok=ok)

    def test_os_release_is_not_executed(self):
        marker = self.work / "executed"
        path = self.os_release(f'ID=$(touch {marker})\nVERSION_CODENAME=trixie\nVERSION_ID=13\n')
        self.bash('SUITE=trixie; check_os_release "$1"', path, ok=False)
        self.assertFalse(marker.exists())

    def test_normal_user_validation_and_bad_homes(self):
        home = self.work / "marius"
        home.mkdir()
        prefix = 'TARGET_USER=marius; getent() { printf "marius:x:%s:1001::%s:/bin/bash\\n" "$uid" "$home"; }; stat() { printf "%s\\n" "$owner"; }; '
        for uid, owner, valid in ((1000, 1000, True), (1001, 1001, True), (0, 0, False), (999, 999, False),
                                  (65534, 65534, False), (1001, 0, False)):
            with self.subTest(uid=uid, owner=owner):
                self.bash('uid=$1; owner=$2; home=$3; ' + prefix + 'check_user', uid, owner, home, ok=valid)
        self.bash('uid=1001; owner=1001; home=/; ' + prefix + 'check_user', ok=False)

    def test_stock_ifupdown_and_wifi_are_read_only(self):
        path = self.work / "interfaces"
        text = ('source /etc/network/interfaces.d/*\nauto lo\niface lo inet loopback\n'
                'allow-hotplug wlan0\niface wlan0 inet dhcp\n'
                '    wpa-ssid a network name\n    wpa-psk this-is-test-data\niface wlan0 inet6 auto\n')
        path.write_text(text)
        self.bash('check_ifupdown "$1"', path)
        self.assertEqual(path.read_text(), text)

    def test_custom_ifupdown_rejected_without_logging_secrets(self):
        path = self.work / "interfaces"
        for text in ('iface eth0 inet static\n address 192.0.2.1\n',
                     'iface eth0 inet dhcp\n post-up do-not-log-this\n',
                     'source /root/secret\n', 'iface wlan0 inet dhcp\n wpa-conf /private/path\n'):
            path.write_text(text)
            result = self.bash('check_ifupdown "$1"', path, ok=False)
            self.assertNotIn("do-not-log-this", result.stdout + result.stderr)
            self.assertNotIn("/private/path", result.stdout + result.stderr)
            self.assertEqual(path.read_text(), text)

    def test_package_selection_is_scoped_for_dux_desktop(self):
        for profile in ("loki", "generic", "thor"):
            args = ["--profile", profile, "--user", "marius"]
            if profile == "thor":
                args.append("--nvidia-prepared")
            result = self.bash('parse_args "$@"; plan_packages; printf "%s\\n" "${INSTALL_PACKAGES[@]}"', *args)
            packages = result.stdout.splitlines()
            self.assertEqual(len(packages), len(set(packages)))
            for expected in ("greetd", "kitty", "pipewire-audio", "xwayland",
                             "hyprland/trixie-backports", "uwsm/trixie-backports",
                             "xdg-desktop-portal-hyprland/trixie-backports",
                             "hyprland-guiutils/trixie-backports",
                             "dms", "dux-greeter", "dux-search", "matugen", "dgop", "quickshell"):
                self.assertIn(expected, packages)
            self.assertNotIn("quickshell/trixie-backports", packages)
            self.assertEqual("power-profiles-daemon" in packages, profile == "loki")
            selected_backports = [p.split("/")[0] for p in packages if "/" in p]
            self.assertEqual(selected_backports, ["hyprland", "uwsm", "xdg-desktop-portal-hyprland", "hyprland-guiutils"])
            self.assertNotIn("pipewire-audio", selected_backports)
            self.assertFalse(any(p.startswith("linux-image") or p.startswith("nvidia") for p in packages))

    def test_malformed_package_entries_rejected(self):
        path = self.work / "packages"
        for text in ("--allow-unauthenticated\n", "kitty unexpected\n", "$(id)\n", "kitty/trixie-backports\n", "# empty\n"):
            path.write_text(text)
            self.bash('load_packages "$1" COMMON_PACKAGES', path, ok=False)

    def test_apt_suite_guard_allows_dux_obs_and_rejects_unapproved_repositories(self):
        debian_and_dux = (
            '     release a=now\n'
            '     release o=Debian,a=stable,n=trixie,l=Debian\n'
            '     origin deb.debian.org\n'
            '     release o=Debian,a=stable-security,n=trixie-security\n'
            '     origin security.debian.org\n'
            '     release o=Debian Backports,a=stable-backports,n=trixie-backports\n'
            '     origin deb.debian.org\n'
            '     release o=obs://build.opensuse.org/home:duxlabs-dev:dms/Debian_13,n=Debian_13,l=home:duxlabs-dev:dms,c=\n'
            '     origin download.opensuse.org\n'
            '     release o=obs://build.opensuse.org/home:duxlabs-dev:dux-repo/Debian_13,n=Debian_13,l=home:duxlabs-dev:dux-repo,c=\n'
            '     origin download.opensuse.org\n'
        )
        self.bash('SUITE=trixie; check_apt_suites <<< "$1"', debian_and_dux)
        bad_inputs = (
            debian_and_dux + '     release o=Debian,n=sid\n',
            debian_and_dux + '     release o=NVIDIA,n=debian13\n',
            debian_and_dux + '     release c=\n     origin developer.download.nvidia.com\n',
            debian_and_dux + '     release o=obs://build.opensuse.org/home:other-user:pkg/Debian_13,n=Debian_13\n     origin download.opensuse.org\n',
            debian_and_dux.replace('origin download.opensuse.org', 'origin evil.example.invalid', 1),
            '     release a=now\n',
        )
        for bad in bad_inputs:
            with self.subTest(bad=bad.splitlines()[-1]):
                self.bash('SUITE=trixie; check_apt_suites <<< "$1"', bad, ok=False)
        self.bash('SUITE=forky; check_apt_suites <<< "$1"', debian_and_dux, ok=False)

    def test_dry_run_fixture_cannot_execute_mutations(self):
        marker = self.work / "mutated"
        fixture = self.os_release('ID=debian\nVERSION_CODENAME=trixie\nVERSION_ID=13\n')
        for profile in ("generic", "loki"):
            with self.subTest(profile=profile):
                result = self.bash(
                    'fixture=$1; marker=$2; profile=$3; '
                    'preflight() { check_suite_support; check_os_release "$fixture"; }; '
                    'archive_keyring() { echo /fixture/debian-keyring.gpg; }; '
                    'apt-get() { touch "$marker"; }; '
                    'groupadd() { touch "$marker"; }; useradd() { touch "$marker"; }; usermod() { touch "$marker"; }; '
                    'install() { touch "$marker"; }; '
                    'runuser() { touch "$marker"; }; systemctl() { touch "$marker"; }; '
                    'main --profile "$profile" --user marius --dry-run',
                    fixture, marker, profile,
                )
                self.assertIn("hyprland/trixie-backports", result.stdout)
                self.assertIn("dms", result.stdout)
                self.assertIn("dux-greeter", result.stdout)
                self.assertIn("greetd.service", result.stdout)
                self.assertEqual("power-profiles-daemon.service" in result.stdout, profile == "loki")
                self.assertIn("dry-run complete; nothing changed", result.stdout)
                self.assertFalse(marker.exists())
                self.assertNotIn("-t trixie-backports", result.stdout)

    def test_failed_apt_update_does_not_continue(self):
        trace = self.work / "trace"
        result = self.bash('trace=$1; apt-get() { echo apt >> "$trace"; return 42; }; '
                           'block_service_starts() { echo policy >> "$trace"; }; '
                           'install_packages; echo unexpected >> "$trace"', trace, ok=False)
        self.assertEqual(result.returncode, 42)
        self.assertEqual(trace.read_text(), "apt\n")

    def test_failed_install_is_propagated_and_cleanup_restores_policy(self):
        trace = self.work / "trace"
        result = self.bash('trace=$1; SUITE=trixie; '
                           'apt-get() { echo apt >> "$trace"; [[ " $* " != *" install "* ]] || return 43; }; '
                           'apt-cache() { echo "release o=Debian,n=trixie"; }; '
                           'block_service_starts() { echo blocked >> "$trace"; }; '
                           'restore_service_policy() { echo restored >> "$trace"; }; '
                           'trap cleanup EXIT; install_packages; echo unexpected >> "$trace"', trace, ok=False)
        self.assertEqual(result.returncode, 43)
        self.assertEqual(trace.read_text(), "apt\nblocked\napt\nrestored\n")
        self.assertIn("--no-remove", result.stdout)

    def test_service_policy_symlink_preserved_exactly(self):
        original = self.work / "original"
        original.write_text("original-policy\n")
        path = self.work / "policy-rc.d"
        path.symlink_to(original)
        self.bash('POLICY_PATH=$1; block_service_starts "$2"; '
                  '[[ ! -L $POLICY_PATH ]]; restore_service_policy', path, self.work)
        self.assertTrue(path.is_symlink())
        self.assertEqual(path.readlink(), original)
        self.assertEqual(original.read_text(), "original-policy\n")
        self.assertEqual(list(self.work.glob("xc0-policy.*")), [])

    def test_service_policy_absence_restored(self):
        path = self.work / "policy-rc.d"
        self.bash('POLICY_PATH=$1; block_service_starts "$2"; restore_service_policy', path, self.work)
        self.assertFalse(path.exists())

    def test_policy_restore_failure_retains_backup(self):
        path = self.work / "policy-rc.d"
        path.write_text("original\n")
        self.bash('POLICY_PATH=$1; block_service_starts "$2"; mv() { return 5; }; '
                  'if restore_service_policy; then exit 99; fi; '
                  '[[ -f $POLICY_DIR/original ]]; grep -qx original "$POLICY_DIR/original"', path, self.work)

    def test_system_config_preserved_and_idempotent(self):
        source = self.work / "source"
        source.write_text("new config\n")
        dest = self.work / "etc/app.conf"
        dest.parent.mkdir()
        dest.write_text("old config\n")
        backup = self.work / "backup"
        self.bash('BACKUP_DIR=$3; system_file "$1" "$2"; system_file "$1" "$2"', source, dest, backup)
        self.assertEqual(dest.read_text(), "new config\n")
        self.assertEqual((Path(str(backup) + str(dest))).read_text(), "old config\n")
        dest.unlink()
        dest.symlink_to(source)
        self.bash('BACKUP_DIR=$3; system_file "$1" "$2"', source, dest, backup, ok=False)

    def test_user_links_preserve_conflicts_and_unrelated_data(self):
        source, home = self.config_fixture()
        config = home / ".config/app"
        config.mkdir(parents=True)
        (config / "config").write_text("user data\n")
        (config / "config.xc0-backup").write_text("earlier backup\n")
        (config / "unrelated").write_text("keep\n")
        self.bash('link_config "$1" "$2"', source, home, source=LINKER)
        link = config / "config"
        timestamp = link.lstat().st_mtime_ns
        self.bash('link_config "$1" "$2"', source, home, source=LINKER)
        self.assertEqual(link.lstat().st_mtime_ns, timestamp)
        self.assertEqual(link.read_text(), "managed\n")
        self.assertEqual((config / "config.xc0-backup.1").read_text(), "user data\n")
        self.assertEqual((config / "unrelated").read_text(), "keep\n")

    def test_user_directory_and_dangling_leaf_symlink_preserved(self):
        for directory in (True, False):
            with self.subTest(directory=directory):
                source, home = self.config_fixture()
                dest = home / ".config/app/config"
                dest.parent.mkdir(parents=True)
                if directory:
                    dest.mkdir()
                    (dest / "data").write_text("keep")
                else:
                    dest.symlink_to("missing-user-target")
                self.bash('link_config "$1" "$2"', source, home, source=LINKER)
                saved = dest.with_name("config.xc0-backup")
                self.assertTrue(dest.is_symlink())
                if directory:
                    self.assertEqual((saved / "data").read_text(), "keep")
                else:
                    self.assertEqual(str(saved.readlink()), "missing-user-target")
                self.work = self.work / "next"
                self.work.mkdir()

    def test_user_symlink_parent_refused(self):
        source, home = self.config_fixture()
        outside = self.work / "outside"
        outside.mkdir()
        (home / ".config").symlink_to(outside)
        self.bash('link_config "$1" "$2"', source, home, source=LINKER, ok=False)
        self.assertEqual(list(outside.iterdir()), [])

    def test_system_symlink_parent_refused(self):
        source = self.work / "source"
        source.write_text("config\n")
        outside = self.work / "outside"
        outside.mkdir()
        parent = self.work / "etc"
        parent.symlink_to(outside)
        self.bash('system_file "$1" "$2"', source, parent / "config", ok=False)
        self.assertEqual(list(outside.iterdir()), [])

    def test_backports_and_dux_preferences_are_narrow_and_coherent(self):
        backports = (ROOT / "setup/system/backports.pref").read_text()
        records = [r for r in backports.split("\n\n") if "Package:" in r]
        broad = [r for r in records if "Package: *\n" in r]
        self.assertEqual(len(broad), 1)
        self.assertIn("Pin-Priority: 100", broad[0])
        self.assertNotIn("Pin-Priority: 500", backports)
        self.assertIn("Package: hyprland uwsm xdg-desktop-portal-hyprland hyprland-guiutils", backports)
        self.assertIn("Package: libxkbcommon0 libxkbcommon-x11-0 libxkbregistry0", backports)
        self.assertNotIn("hypridle", backports)
        self.assertNotIn("hyprlock", backports)

        dux_pref = (ROOT / "setup/system/dux-pin.pref").read_text()
        self.assertIn("Package: *\nPin: origin download.opensuse.org\nPin-Priority: 100", dux_pref)
        self.assertIn("Package: *-git\nPin: origin download.opensuse.org\nPin-Priority: -1", dux_pref)
        for pkg in ("dms", "dux-greeter", "dux-search", "matugen", "dgop", "quickshell", "libdux-qt-runtime0", "libcpptrace"):
            self.assertIn(pkg, dux_pref)

    def test_dux_sources_and_greetd_config_are_pinned_and_have_no_autologin(self):
        sources = (ROOT / "setup/system/duxlabs.sources").read_text()
        self.assertEqual(sources.count("Signed-By: /etc/apt/keyrings/duxlabs.gpg"), 2)
        self.assertNotIn("http://", sources)
        self.assertTrue((ROOT / "setup/system/duxlabs.gpg").is_file())
        greetd = (ROOT / "setup/system/greetd-config.toml").read_text()
        self.assertIn('command = "/usr/bin/dms-greeter --command hyprland --cache-dir /var/cache/dms-greeter"', greetd)
        self.assertIn('user = "greeter"', greetd)
        self.assertNotIn("initial_session", greetd)

    def test_config_manifest_and_autostart_are_consistent(self):
        manifest = [line for line in (ROOT / "config/manifest.txt").read_text().splitlines()
                    if line and not line.startswith("#")]
        actual = {str(p.relative_to(ROOT / "config/desktop"))
                  for p in (ROOT / "config/desktop").rglob("*") if p.is_file()}
        self.assertEqual(len(manifest), len(set(manifest)))
        self.assertEqual(set(manifest), actual)
        self.assertIn("uwsm/env-hyprland", manifest)
        self.assertNotIn("uwsm/env", manifest)
        for entry in (ROOT / "config/desktop/autostart").glob("*.desktop"):
            desktop = configparser.ConfigParser(interpolation=None)
            desktop.read(entry)
            self.assertEqual(desktop["Desktop Entry"]["OnlyShowIn"], "Hyprland;")
            self.assertTrue(desktop["Desktop Entry"]["Exec"])

    def dotfiles_repo_fixture(self, *, name="dotfiles-origin", theme_exit=0):
        repo = self.work / name
        repo.mkdir()
        (repo / "dot_config/hypr").mkdir(parents=True)
        (repo / "dot_config/kitty").mkdir(parents=True)
        (repo / "dot_config/uwsm").mkdir(parents=True)
        (repo / "dot_local/bin").mkdir(parents=True)
        (repo / "dot_config/hypr/hyprland.lua").write_text('-- operator hyprland\nactive_border = "rgb(00ff00)"\n')
        (repo / "dot_config/kitty/kitty.conf").write_text("include dank-theme.conf\n")
        (repo / "dot_config/uwsm/env").write_text("export QT_QPA_PLATFORMTHEME=qt6ct\n")
        helper = repo / "dot_local/bin/executable_xcloud-dots"
        helper.write_text(
            "#!/bin/sh\nset -eu\n"
            'if [ "${1:-}" = theme ] && [ "${2:-}" = green ]; then\n'
            f"  if [ {theme_exit} -ne 0 ]; then exit {theme_exit}; fi\n"
            '  mkdir -p "$HOME/.config/dms"\n'
            '  printf \'{"currentThemeName":"dynamic","matugenSeedColor":"#00FF00"}\\n\' > "$HOME/.config/dms/settings.json"\n'
            "  exit 0\n"
            "fi\nexit 2\n"
        )
        helper.chmod(0o755)
        git_env = {
            **os.environ,
            "GIT_AUTHOR_NAME": "Test",
            "GIT_AUTHOR_EMAIL": "test@example.invalid",
            "GIT_COMMITTER_NAME": "Test",
            "GIT_COMMITTER_EMAIL": "test@example.invalid",
        }
        subprocess.run(["git", "-C", str(repo), "init", "-q", "-b", "main"], check=True, env=git_env)
        subprocess.run(["git", "-C", str(repo), "add", "."], check=True, env=git_env)
        subprocess.run(["git", "-C", str(repo), "commit", "-q", "-m", "initial"], check=True, env=git_env)
        sha = subprocess.run(
            ["git", "-C", str(repo), "rev-parse", "HEAD"],
            check=True, text=True, capture_output=True, env=git_env,
        ).stdout.strip()
        return repo, sha

    def install_fake_chezmoi(self, home, *, fail=False):
        bin_dir = home / ".local/bin"
        bin_dir.mkdir(parents=True, exist_ok=True)
        script = bin_dir / "chezmoi"
        script.write_text(
            "#!/bin/sh\nset -eu\n"
            'src="" dest=""\n'
            'while [ "$#" -gt 0 ]; do\n'
            '  case "$1" in\n'
            '    --source) src=$2; shift 2 ;;\n'
            '    --destination) dest=$2; shift 2 ;;\n'
            '    apply|--force|--no-tty) shift ;;\n'
            '    *) exit 99 ;;\n'
            '  esac\n'
            'done\n'
            'mkdir -p "$dest/.config/hypr" "$dest/.config/kitty" "$dest/.config/uwsm"\n'
            'cp "$src/dot_config/hypr/hyprland.lua" "$dest/.config/hypr/hyprland.lua"\n'
            + ("exit 17\n" if fail else
               'cp "$src/dot_config/kitty/kitty.conf" "$dest/.config/kitty/kitty.conf"\n'
               'cp "$src/dot_config/uwsm/env" "$dest/.config/uwsm/env"\n')
        )
        script.chmod(0o755)
        return script

    def test_dotfiles_ref_defaults_to_pinned_commit_and_validates_overrides(self):
        result = self.bash('parse_args --profile loki --user marius; printf "%s" "$DOTFILES_REF"')
        self.assertRegex(result.stdout, r"^[0-9a-f]{40}$")
        for flag in ("--ref", "--dotfiles-ref"):
            result = self.bash('parse_args --profile loki --user marius "$1" main; printf "%s" "$DOTFILES_REF"', flag)
            self.assertEqual(result.stdout, "main")
        for bad in (
            ["--profile", "loki", "--user", "marius", "--ref"],
            ["--profile", "loki", "--user", "marius", "--ref", "main", "--ref", "other"],
            ["--profile", "loki", "--user", "marius", "--ref", "-upload-pack"],
            ["--profile", "loki", "--user", "marius", "--ref", "a..b"],
            ["--profile", "loki", "--user", "marius", "--ref", "refs/heads/main.lock"],
            ["--profile", "loki", "--user", "marius", "--ref", "main;id"],
        ):
            with self.subTest(bad=bad):
                self.bash('parse_args "$@"', *bad, ok=False)

    def test_ensure_user_chezmoi_verifies_pinned_sha256_from_archive(self):
        home = self.work / "home"
        (home / ".local/bin").mkdir(parents=True)
        (home / ".local/share").mkdir(parents=True)
        archive = self.work / "chezmoi.tar.gz"
        payload = b"#!/bin/sh\necho fake-chezmoi\n"
        with tarfile.open(archive, "w:gz") as tar:
            info = tarfile.TarInfo("chezmoi")
            info.size = len(payload)
            info.mode = 0o755
            tar.addfile(info, io.BytesIO(payload))
        digest = hashlib.sha256(archive.read_bytes()).hexdigest()
        url = archive.as_uri()

        self.bash(
            'PATH=/usr/bin:/bin; ensure_user_chezmoi "$1" "$2" "$3"',
            home, url, "0" * 64, ok=False,
        )
        self.assertFalse((home / ".local/bin/chezmoi").exists())

        result = self.bash(
            'uname() { echo x86_64; }; PATH=/usr/bin:/bin; ensure_user_chezmoi "$1" "$2" "$3"',
            home, url, digest,
        )
        self.assertEqual(result.stdout.strip(), str(home / ".local/bin/chezmoi"))
        self.assertTrue(os.access(home / ".local/bin/chezmoi", os.X_OK))

    def test_apply_user_dotfiles_applies_repo_pins_green_theme_and_is_idempotent_with_linker(self):
        repo, sha = self.dotfiles_repo_fixture()
        home = self.work / "marius"
        (home / ".config/hypr").mkdir(parents=True)
        (home / ".config/uwsm").mkdir(parents=True)
        (home / ".config/hypr/hyprland.lua").write_text("-- default dms config\n")
        (home / ".config/uwsm/env-hyprland").write_text("original user keyboard\n")
        self.install_fake_chezmoi(home)

        staged = self.work / "staged"
        (staged / "desktop/uwsm").mkdir(parents=True)
        (staged / "desktop/uwsm/env-hyprland").write_text('export XKB_DEFAULT_LAYOUT="${XKBLAYOUT:-no}"\n')
        (staged / "manifest.txt").write_text("uwsm/env-hyprland\n")

        for ref in (sha, "main"):
            self.bash('apply_user_dotfiles "$1" "$2" "$3"', home, repo, ref)
            self.bash('link_config "$1" "$2"', staged, home, source=LINKER)

        self.assertIn('rgb(00ff00)', (home / ".config/hypr/hyprland.lua").read_text())
        self.assertIn("QT_QPA_PLATFORMTHEME=qt6ct", (home / ".config/uwsm/env").read_text())
        self.assertFalse((home / ".config/uwsm/env").is_symlink())
        self.assertTrue((home / ".config/uwsm/env-hyprland").is_symlink())
        self.assertEqual((home / ".config/uwsm/env-hyprland.xc0-backup").read_text(), "original user keyboard\n")
        self.assertFalse((home / ".config/uwsm/env-hyprland.xc0-backup.1").exists())
        settings = json.loads((home / ".config/dms/settings.json").read_text())
        self.assertEqual(settings["matugenSeedColor"], "#00FF00")
        self.assertEqual(
            subprocess.run(
                ["git", "-C", str(home / ".local/share/chezmoi"), "rev-parse", "HEAD"],
                check=True, text=True, capture_output=True,
            ).stdout.strip(),
            sha,
        )
        self.assertEqual(list((home / ".local/share").glob("chezmoi.new.*")), [])
        self.assertEqual(list((home / ".local/share").glob("chezmoi.park.*")), [])

    def test_apply_user_dotfiles_rolls_back_chezmoi_source_on_failure(self):
        repo, sha = self.dotfiles_repo_fixture()
        # Case 1: no prior chezmoi source; failed chezmoi apply leaves no ~/.local/share/chezmoi.
        home_fresh = self.work / "fresh"
        home_fresh.mkdir()
        self.install_fake_chezmoi(home_fresh, fail=True)
        self.bash('apply_user_dotfiles "$1" "$2" "$3"', home_fresh, repo, sha, ok=False)
        self.assertFalse((home_fresh / ".local/share/chezmoi").exists())
        self.assertEqual(list((home_fresh / ".local/share").glob("chezmoi.*")), [])

        # Case 2: pre-existing chezmoi source is restored on failed clone/ref, failed apply, or failed theme step.
        home_existing = self.work / "existing"
        old_src = home_existing / ".local/share/chezmoi"
        old_src.mkdir(parents=True)
        (old_src / "marker.txt").write_text("keep-previous-source\n")

        self.install_fake_chezmoi(home_existing, fail=False)
        self.bash('apply_user_dotfiles "$1" "$2" "$3"', home_existing, repo, "f" * 40, ok=False)
        self.assertEqual((old_src / "marker.txt").read_text(), "keep-previous-source\n")

        self.install_fake_chezmoi(home_existing, fail=True)
        self.bash('apply_user_dotfiles "$1" "$2" "$3"', home_existing, repo, sha, ok=False)
        self.assertEqual((old_src / "marker.txt").read_text(), "keep-previous-source\n")
        self.assertEqual(list((home_existing / ".local/share").glob("chezmoi.park.*")), [])

        bad_theme_repo, bad_theme_sha = self.dotfiles_repo_fixture(name="dotfiles-bad-theme", theme_exit=9)
        self.install_fake_chezmoi(home_existing, fail=False)
        self.bash('apply_user_dotfiles "$1" "$2" "$3"', home_existing, bad_theme_repo, bad_theme_sha, ok=False)
        self.assertEqual((old_src / "marker.txt").read_text(), "keep-previous-source\n")

    def test_apply_user_dotfiles_refuses_root_and_symlinked_user_dirs(self):
        repo, sha = self.dotfiles_repo_fixture()
        home = self.work / "user"
        home.mkdir()
        self.install_fake_chezmoi(home)
        self.bash('id() { echo 0; }; apply_user_dotfiles "$1" "$2" "$3"', home, repo, sha, ok=False)

        outside = self.work / "outside"
        outside.mkdir()
        symlink_home = self.work / "symlink-user"
        (symlink_home / ".local").mkdir(parents=True)
        (symlink_home / ".local/share").symlink_to(outside)
        self.bash('apply_user_dotfiles "$1" "$2" "$3"', symlink_home, repo, sha, ok=False)
        self.assertEqual(list(outside.iterdir()), [])

    def test_stage_config_executes_dms_then_dotfiles_then_verify_then_links(self):
        trace = self.work / "order"
        home = self.work / "marius"
        home.mkdir()
        self.bash(
            '''
            trace=$1 TARGET_USER=marius TARGET_HOME=$2 TARGET_UID=1001 TARGET_GID=1001
            DRY_RUN=0 DOTFILES_REF=d05d2a25d4f1307675bb0af771f79e9b09b949b8
            VERIFY_ROOT=$3
            system_file() { :; }
            id() { return 0; }
            getent() { return 1; }
            install() { :; }
            chown() { :; }
            dpkg-query() { echo 0.55.2-1; }
            dpkg() { return 0; }
            mktemp() { mkdir -p "$VERIFY_ROOT/v"; echo "$VERIFY_ROOT/v"; }
            run_apply_user_dotfiles() { echo "2:dotfiles:$TARGET_USER:$DOTFILES_REF" >> "$trace"; }
            runuser() {
                shift 3  # -u marius --
                while [[ $1 == env || $1 == -i || $1 == *=* ]]; do shift; done
                case "$1" in
                    dms) echo "1:dms:$*" >> "$trace" ;;
                    Hyprland) echo "3:verify:$*" >> "$trace" ;;
                    /usr/local/libexec/xc0-link-config) echo "4:link:$*" >> "$trace" ;;
                    xdg-user-dirs-update) echo "5:xdg:$*" >> "$trace" ;;
                    *) return 99 ;;
                esac
            }
            stage_config
            ''',
            trace, home, self.work,
        )
        lines = trace.read_text().splitlines()
        self.assertEqual(
            [line.split(":", 2)[:2] for line in lines],
            [["1", "dms"], ["2", "dotfiles"], ["3", "verify"], ["4", "link"], ["5", "xdg"]],
        )

    def test_run_apply_user_dotfiles_serializes_clean_subshell_payload(self):
        repo, sha = self.dotfiles_repo_fixture()
        home = self.work / "marius"
        home.mkdir()
        self.install_fake_chezmoi(home)
        self.bash(
            '''
            TARGET_USER=marius TARGET_HOME=$1 DOTFILES_REPO=$2 DOTFILES_REF=$3 DRY_RUN=0 STEP=desktop-configuration
            runuser() {
                shift 3  # -u marius --
                "$@"
            }
            run_apply_user_dotfiles
            ''',
            home, repo, sha,
        )
        self.assertIn("rgb(00ff00)", (home / ".config/hypr/hyprland.lua").read_text())
        settings = json.loads((home / ".config/dms/settings.json").read_text())
        self.assertEqual(settings["matugenSeedColor"], "#00FF00")


if __name__ == "__main__":
    unittest.main()
