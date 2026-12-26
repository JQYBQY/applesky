"""Check the headless test harness without requiring Xcode or a Keychain."""
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import test_catalyst as runner


class CatalystRunnerTests(unittest.TestCase):
    def test_repeat_reuses_build_and_stops_on_first_failure(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp).resolve()
            homes = []
            builds = []

            def invoke(args, **kwargs):
                if args[0] != "./Check":
                    builds.append(args)
                    return subprocess.CompletedProcess(args, 0)
                self.assertEqual(args[1:], ["--no-parallel", "--filter", "VideoGestureTests"])
                env = kwargs["env"]
                self.assertEqual(env["HOME"], env["CFFIXED_USER_HOME"])
                home = Path(env["HOME"])
                self.assertEqual(home.parent, folder)
                self.assertTrue((home / "Library/Application Support").is_dir())
                self.assertNotIn(home, homes)
                homes.append(home)
                return subprocess.CompletedProcess(args, 7 if len(homes) == 2 else 0)

            with patch.object(subprocess, "check_output", return_value="/fixture"), \
                    patch.object(subprocess, "run", side_effect=invoke):
                code = runner.main(folder, 3, ["--filter", "VideoGestureTests"])
            self.assertEqual(code, 7)
            self.assertEqual(len(homes), 2)
            self.assertEqual(len(builds), 2)  # one library and one test executable
            for file, services in [("SessionStore.swift", ["accounts", "shared"]),
                                   ("DeepL.swift", ["translation"])]:
                source = (folder / file).read_text()
                for service in services:
                    self.assertNotIn(f'"art.purplesky.applesky.{service}"', source)
                    self.assertIn(f'"AppleSkyTests." + UUID().uuidString + ".{service}"', source)
