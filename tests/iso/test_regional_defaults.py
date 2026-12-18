"""Keep installer and post-boot keyboard/language defaults aligned."""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]


class RegionalDefaultsTests(unittest.TestCase):
    def test_installer_is_english_with_norwegian_keyboard_and_oslo_time(self):
        lines = (ROOT / "iso/preseed/base.cfg").read_text().splitlines()
        for answer in (
            "d-i debian-installer/locale string en_US.UTF-8",
            "d-i debian-installer/language string en",
            "d-i keyboard-configuration/xkb-keymap select no",
            "keyboard-configuration keyboard-configuration/layoutcode string no",
            "keyboard-configuration keyboard-configuration/variant select Norwegian",
            "d-i time/zone string Europe/Oslo",
        ):
            self.assertEqual(lines.count(answer), 1)

    def test_keyboard_package_answers_survive_target_seed_export(self):
        exported = {}
        for line in (ROOT / "iso/preseed/base.cfg").read_text().splitlines():
            fields = line.split(maxsplit=3)
            if len(fields) == 4 and fields[0] == "keyboard-configuration":
                exported[fields[1]] = fields[3]
        self.assertEqual(exported["keyboard-configuration/layoutcode"], "no")
        self.assertEqual(exported["keyboard-configuration/variant"], "Norwegian")

    def test_post_install_desktop_defaults_do_not_revert_to_us_keyboard(self):
        # Hyprland's Lua config comes from DMS + xcloud-gg/dotfiles; UWSM's
        # repo-staged env-hyprland inherits Debian's /etc/default/keyboard layout.
        uwsm = (ROOT / "config/desktop/uwsm/env-hyprland").read_text()
        self.assertIn('${XKBLAYOUT:-no}', uwsm)


if __name__ == "__main__":
    unittest.main()
