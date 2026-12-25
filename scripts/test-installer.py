#!/usr/bin/env python3
"""Check the macOS setup launcher with a helper that only prints its arguments."""

from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest


PACKAGING = Path(__file__).resolve().parents[1] / "packaging/macos"
SETUP = ["onboard", "--window"]
PREVIEW = [*SETUP, "--backend", "fake"]


class InstallerTests(unittest.TestCase):
    def check_launcher(self, defines):
        with tempfile.TemporaryDirectory(prefix="notescli-launcher-") as directory:
            contents = Path(directory) / "Install Notes CLI.app/Contents"
            launcher = contents / "MacOS/Install Notes CLI"
            helper = contents / "Helpers/notescli"
            launcher.parent.mkdir(parents=True)
            helper.parent.mkdir()
            shutil.copyfile(PACKAGING / "Installer-Info.plist", contents / "Info.plist")
            helper.write_text('#!/bin/sh\nprintf "%s\\n" "$@"\n')
            helper.chmod(0o700)
            flags = [arg for name in defines for arg in ("-D", name)]
            subprocess.run(["xcrun", "swiftc", *flags, PACKAGING / "Installer.swift", "-o", launcher],
                           check=True, timeout=120)

            for arguments, expected in [
                (["--installer-mode"], ["local-preview"]),
                (["--version"], ["--version"]),
                ([], PREVIEW),
                (["-psn_0_1234"], PREVIEW),
                (["--backend", "default"], PREVIEW),
                (["host", "install"], PREVIEW),
                (["--backend=fake"], PREVIEW),
                (["-psn_0_1234", "--backend", "fake"], PREVIEW),
                (["--backend", "fake", "--backend=default"], PREVIEW),
            ]:
                with self.subTest(defines=defines, arguments=arguments):
                    output = subprocess.check_output([launcher, *arguments], text=True, timeout=10,
                                                     cwd=directory, env={"HOME": directory, "PATH": "/usr/bin:/bin"})
                    self.assertEqual(output.splitlines(), expected)

    def test_distribution(self):
        app = plistlib.loads((PACKAGING / "CapabilityHost-Info.plist").read_bytes())
        agent = plistlib.loads((PACKAGING / "com.saikrishnabolla.notescli.background.plist").read_bytes())
        self.assertEqual(app["LSEnvironment"], {"NOTESCLI_FINDER_LAUNCH": "1"})
        self.assertEqual(agent["BundleProgram"], "Contents/MacOS/" + app["CFBundleExecutable"])
        self.assertEqual(agent["ProgramArguments"], ["Notes CLI", "__host-daemon"])
        self.assertTrue(app["NotesCLIEmbeddedEditor"])

    def test_local_preview(self):
        self.check_launcher([])

    def test_old_distribution_flag_cannot_enable_a_live_install(self):
        self.check_launcher(["NOTESCLI_DISTRIBUTION"])


if __name__ == "__main__":
    unittest.main()
