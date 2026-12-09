#!/usr/bin/env python3
"""The many-voices fixture script writes only inside build/ and never deletes
anything it didn't make. Runs a copy of the script in a throwaway repo with
stub audio tools, so nothing real is touched."""
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent / "make-many-voices-meeting.sh"
STUB = "#!/bin/bash\nexit 0\n"


class ManyVoicesOutputGuardTests(unittest.TestCase):
    def setUp(self):
        self.scratch = Path(tempfile.mkdtemp()).resolve()
        self.repo = self.scratch / "repo"
        (self.repo / "scripts/dev").mkdir(parents=True)
        shutil.copy2(SCRIPT, self.repo / "scripts/dev/make-many-voices-meeting.sh")
        self.bin = self.scratch / "bin"
        self.bin.mkdir()
        for tool in ("sox", "say", "afconvert"):
            stub = self.bin / tool
            stub.write_text(STUB)
            stub.chmod(0o755)
        self.outside = self.scratch / "outside"
        self.outside.mkdir()

    def tearDown(self):
        shutil.rmtree(self.scratch)

    def run_script(self, *args):
        env = dict(os.environ, PATH=f"{self.bin}:/usr/bin:/bin")
        return subprocess.run(
            ["bash", str(self.repo / "scripts/dev/make-many-voices-meeting.sh"), *args],
            cwd=self.scratch, env=env, capture_output=True, text=True,
        )

    def everything_outside_build(self):
        found = set()
        for path in self.scratch.rglob("*"):
            relative = path.relative_to(self.scratch)
            if relative.parts[:2] == ("repo", "build") or relative.parts[:1] == ("bin",):
                continue
            found.add(relative.as_posix())
        return found

    def assert_refused(self, argument):
        before = self.everything_outside_build()
        result = self.run_script(argument)
        self.assertEqual(result.returncode, 2, f"{argument!r} was accepted: {result.stdout}{result.stderr}")
        self.assertEqual(self.everything_outside_build(), before, f"{argument!r} wrote outside build/")
        build = self.repo / "build"
        if build.is_dir() and not build.is_symlink():
            self.assertEqual(list(build.rglob("parts.*")), [], f"{argument!r} left a scratch folder")

    def test_default_output_works_without_a_build_folder_and_cleans_up(self):
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stderr)
        out = self.repo / "build/many-voices-fixture"
        self.assertTrue(out.is_dir())
        self.assertEqual(list(out.glob("parts.*")), [])

    def test_nested_output_inside_build_is_created(self):
        result = self.run_script("build/a/b")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.repo / "build/a/b").is_dir())
        self.assertEqual(list((self.repo / "build").rglob("parts.*")), [])

    def test_paths_that_leave_build_or_hit_the_app_are_refused(self):
        (self.repo / "build/Transcripted.app/Contents").mkdir(parents=True)
        for argument in [
            "build", "build/", "build/..", "build/x/../..", "../x", str(self.outside),
            "build/..\n", "build/\n", "build/Transcripted.app\n", "build/x\r", "build/x\x01",
            "build/Transcripted.app", "build/Transcripted.app/Contents",
            "build/transcripted.app", "build/TRANSCRIPTED.APP/Contents", "BUILD/Transcripted.app",
        ]:
            with self.subTest(argument=argument):
                self.assert_refused(argument)
        self.assertEqual(list((self.repo / "build/Transcripted.app").rglob("*")),
                         [self.repo / "build/Transcripted.app/Contents"])

    def test_symlinks_out_of_build_are_refused(self):
        (self.repo / "build").mkdir()
        (self.repo / "build/escape").symlink_to(self.outside)
        for argument in ["build/escape", "build/escape\n", "build/escape/inner"]:
            with self.subTest(argument=argument):
                self.assert_refused(argument)
        self.assertEqual(list(self.outside.iterdir()), [])

    def test_a_symlinked_build_folder_is_refused(self):
        (self.repo / "build").symlink_to(self.outside)
        for argument in ["build/x", "build/x\n"]:
            with self.subTest(argument=argument):
                self.assert_refused(argument)
        self.assertEqual(list(self.outside.iterdir()), [])


if __name__ == "__main__":
    unittest.main()
