#!/usr/bin/env python3
"""The many-voices fixture script writes only inside build/ and never deletes
anything it didn't make. Runs a copy of the script in a throwaway repo with
stub audio tools and a throwaway TMPDIR, so nothing real is touched."""
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent / "make-many-voices-meeting.sh"
STUB = "#!/bin/bash\nexit 0\n"
# afconvert's last argument is the file it writes.
AFCONVERT = '#!/bin/bash\nprintf fake-m4a > "${@: -1}"\n'
# The repo folder name has "fi", "st" and "ff" in it so a path spelled with
# the matching ligatures (which APFS treats as the same name) can be tried.
REPO = "test-fix-stuff"
LIGATURE_REPO = "te\ufb06-\ufb01x-\ufb06u\ufb00"


class ManyVoicesOutputGuardTests(unittest.TestCase):
    def setUp(self):
        self.scratch = Path(tempfile.mkdtemp()).resolve()
        self.repo = self.scratch / REPO
        (self.repo / "scripts/dev").mkdir(parents=True)
        shutil.copy2(SCRIPT, self.repo / "scripts/dev/make-many-voices-meeting.sh")
        self.bin = self.scratch / "bin"
        self.bin.mkdir()
        for tool in ("sox", "say", "afconvert"):
            stub = self.bin / tool
            stub.write_text(AFCONVERT if tool == "afconvert" else STUB)
            stub.chmod(0o755)
        self.outside = self.scratch / "outside"
        self.outside.mkdir()
        self.tmp = self.scratch / "tmp"
        self.tmp.mkdir()
        (self.tmp / "keep-me").mkdir()
        (self.tmp / "many-voices-parts.notours").mkdir()

    def tearDown(self):
        shutil.rmtree(self.scratch)

    def run_script(self, *args, tmpdir=None):
        env = dict(os.environ, PATH=f"{self.bin}:/usr/bin:/bin", TMPDIR=str(tmpdir or self.tmp))
        return subprocess.run(
            ["bash", str(self.repo / "scripts/dev/make-many-voices-meeting.sh"), *args],
            cwd=self.scratch, env=env, capture_output=True, text=True,
        )

    def everything_outside_build(self):
        found = set()
        for path in self.scratch.rglob("*"):
            relative = path.relative_to(self.scratch)
            if relative.parts[:2] == (REPO, "build") or relative.parts[:1] == ("bin",):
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
            self.assertEqual(list(build.rglob("*.tmp")), [], f"{argument!r} left a staged file")
        self.assert_temp_untouched()

    def assert_temp_untouched(self):
        self.assertEqual(sorted(p.name for p in self.tmp.iterdir()),
                         ["keep-me", "many-voices-parts.notours"])

    def test_default_output_works_without_a_build_folder_and_cleans_up(self):
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stderr)
        out = self.repo / "build/many-voices-fixture"
        self.assertEqual(sorted(p.name for p in out.iterdir()), ["many-voices.m4a"])
        self.assertEqual((out / "many-voices.m4a").read_text(), "fake-m4a")
        self.assert_temp_untouched()

    def test_nested_output_inside_build_is_created(self):
        for argument in ["build/a/b", "build/a/b/", "build/c//d/."]:
            with self.subTest(argument=argument):
                result = self.run_script(argument)
                self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.repo / "build/a/b/many-voices.m4a").read_text(), "fake-m4a")
        self.assertEqual((self.repo / "build/c/d/many-voices.m4a").read_text(), "fake-m4a")
        self.assertEqual(list((self.repo / "build").rglob("*.tmp")), [])
        self.assert_temp_untouched()

    def test_paths_that_leave_build_or_hit_the_app_are_refused(self):
        (self.repo / "build/Transcripted.app/Contents").mkdir(parents=True)
        for argument in [
            "build", "build/", "build/..", "build/x/../..", "../x", str(self.outside),
            "build/..\n", "build/\n", "build/Transcripted.app\n", "build/x\r", "build/x\x01",
            "build/Transcripted.app", "build/Transcripted.app/Contents",
            "build/transcripted.app", "build/TRANSCRIPTED.APP/Contents", "BUILD/Transcripted.app",
            "build/Transcripted.app/", "build/Transcripted.app/.", "build/Transcripted.app//Contents/",
        ]:
            with self.subTest(argument=argument):
                self.assert_refused(argument)
        self.assertEqual(list((self.repo / "build/Transcripted.app").rglob("*")),
                         [self.repo / "build/Transcripted.app/Contents"])

    def test_symlinks_out_of_build_are_refused(self):
        (self.repo / "build").mkdir()
        (self.repo / "build/escape").symlink_to(self.outside)
        for argument in ["build/escape", "build/escape/", "build/escape/.", "build/escape\n",
                         "build/escape/inner"]:
            with self.subTest(argument=argument):
                self.assert_refused(argument)
        self.assertEqual(list(self.outside.iterdir()), [])

    def test_a_symlinked_build_folder_is_refused(self):
        (self.repo / "build").symlink_to(self.outside)
        for argument in ["build/x", "build/x\n"]:
            with self.subTest(argument=argument):
                self.assert_refused(argument)
        self.assertEqual(list(self.outside.iterdir()), [])


    def test_a_wrong_case_build_prefix_is_refused(self):
        # On a case-sensitive volume BUILD/ is a different folder outside build/;
        # on APFS it's the same folder. Either way the prefix must match exactly.
        (self.repo / "build").mkdir()
        for argument in ["BUILD/ok", "Build/ok/", str(self.repo / "BUILD/ok"),
                         str(self.scratch / REPO.upper() / "build/ok")]:
            with self.subTest(argument=argument):
                self.assert_refused(argument)
        self.assertEqual(list((self.repo / "build").iterdir()), [])
        self.assertEqual(sorted(p.name for p in self.scratch.iterdir()),
                         ["bin", "outside", REPO, "tmp"])

    def test_a_ligature_spelling_of_the_repo_cannot_reach_an_app_bundle(self):
        for bundle in ("a.app/Contents", ".app"):
            (self.repo / "build" / bundle).mkdir(parents=True)
        spelled = self.scratch / LIGATURE_REPO / "build"
        for argument in [str(spelled / "a.app"), str(spelled / "a.app/Contents"), str(spelled / ".app"),
                         str(spelled / "ok")]:
            with self.subTest(argument=argument):
                self.assert_refused(argument)
        self.assertEqual(sorted(p.relative_to(self.repo / "build").as_posix()
                                for p in (self.repo / "build").rglob("*")),
                         [".app", "a.app", "a.app/Contents"])

    def test_the_finished_file_replaces_a_symlink_instead_of_following_it(self):
        out = self.repo / "build/x"
        out.mkdir(parents=True)
        victim = self.outside / "victim.m4a"
        victim.write_text("precious")
        (out / "many-voices.m4a").symlink_to(victim)
        result = self.run_script("build/x")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(victim.read_text(), "precious")
        self.assertFalse((out / "many-voices.m4a").is_symlink())
        self.assertEqual((out / "many-voices.m4a").read_text(), "fake-m4a")

    def test_a_failed_run_deletes_only_its_own_temp_folder(self):
        (self.bin / "sox").write_text("#!/bin/bash\nexit 7\n")
        (self.repo / "build/x").mkdir(parents=True)
        (self.repo / "build/x/keep.txt").write_text("keep")
        result = self.run_script("build/x")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(sorted(p.name for p in (self.repo / "build/x").iterdir()), ["keep.txt"])
        self.assert_temp_untouched()

    def test_a_temp_folder_inside_the_repo_is_refused_and_left_alone(self):
        inside = self.repo / "build/tmp"
        inside.mkdir(parents=True)
        (inside / "keep.txt").write_text("keep")
        result = self.run_script("build/x", tmpdir=inside)
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertEqual(sorted(p.name for p in inside.iterdir()), ["keep.txt"])


if __name__ == "__main__":
    unittest.main()
