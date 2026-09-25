#!/usr/bin/env python3
import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import time
import unittest


class TestPopup(unittest.TestCase):
    def setUp(self):
        self.tmp = self.enterContext(tempfile.TemporaryDirectory())
        self.root = pathlib.Path(self.tmp)
        self.popup = self.root / "lookup-popup"
        shutil.copyfile(pathlib.Path(__file__).with_name("lookup-popup"), self.popup)
        self.log = self.root / "calls.jsonl"
        self.env = {**os.environ, "PATH": f"{self.root}:{os.environ['PATH']}",
                    "TEST_LOG": str(self.log), "TEST_PRIMARY": "", "TEST_CLIPBOARD": ""}
        stub = f"#!{sys.executable}\n" + '''import json, os, pathlib, sys
name = pathlib.Path(sys.argv[0]).name
with open(os.environ['TEST_LOG'], 'a') as log:
    log.write(json.dumps([name, sys.argv[1:]]) + '\\n')
if name == 'wl-paste':
    print(os.environ['TEST_PRIMARY' if '--primary' in sys.argv else 'TEST_CLIPBOARD'], end='')
elif name == 'gum' and sys.argv[1] == 'pager':
    print(sys.stdin.read(), end='')
elif name in ('lookup', 'lookup.py'):
    print('Definition')
'''
        for name in ("lookup.py", "lookup", "wl-paste", "omarchy-launch-tui", "gum"):
            path = self.root / name
            path.write_text(stub)
            path.chmod(0o755)
        # Do not read or modify the user's live theme during tests.
        (self.root / "omarchy-restart-gum").write_text(":\n")
        (self.root / "omarchy-restart-gum").chmod(0o755)

    def run_popup(self, *args):
        result = subprocess.run(["bash", str(self.popup), *args], env=self.env,
                                capture_output=True, text=True, timeout=10, check=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        if not self.log.exists():
            return []
        return [json.loads(line) for line in self.log.read_text().splitlines()]

    def fake_process(self, *argv):
        """A long-lived real process whose argv contains these elements, for the
        toggle to find. Python rather than `bash -c sleep`: no child to orphan."""
        proc = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(30)", *argv])
        # Cleanups run last-in-first-out: kill must be registered after wait.
        self.addCleanup(proc.wait)
        self.addCleanup(proc.kill)
        time.sleep(0.2)
        return proc

    def test_explicit_wiki_query_skips_clipboard_and_preserves_mode(self):
        calls = self.run_popup("--wiki", "Mario", "Balotelli")
        self.assertEqual(calls, [["omarchy-launch-tui", ["--app-id=TUI.float", str(self.popup),
                                                       "--wiki", "--show", "--", "Mario Balotelli"]]])

    def test_explicit_empty_query_prompts_without_reading_clipboard(self):
        self.env["TEST_PRIMARY"] = "Private selection"
        calls = self.run_popup("--wiki", "")
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0][1][-4:], ["--wiki", "--show", "--", ""])

    def test_wiki_uses_primary_selection(self):
        self.env["TEST_PRIMARY"] = "  Mario\nBalotelli  "
        self.env["TEST_CLIPBOARD"] = "Other"
        calls = self.run_popup("--wiki")
        self.assertEqual(calls[0], ["wl-paste", ["--primary", "--no-newline"]])
        self.assertEqual(calls[-1][1][-4:], ["--wiki", "--show", "--", "Mario Balotelli"])
        self.assertEqual(len(calls), 2)

    def test_whitespace_selection_falls_back_to_clipboard(self):
        self.env["TEST_PRIMARY"] = " \n\t"
        self.env["TEST_CLIPBOARD"] = "Mario Balotelli"
        calls = self.run_popup("--wiki")
        self.assertEqual(calls[1], ["wl-paste", ["--no-newline"]])
        self.assertEqual(calls[-1][1][-1], "Mario Balotelli")

    def test_no_selection_passes_an_empty_query_for_prompting(self):
        calls = self.run_popup("--wiki")
        self.assertEqual(calls[-1][1][-4:], ["--wiki", "--show", "--", ""])

    def test_default_mode_stays_dictionary_only_even_for_flag_like_selection(self):
        self.env["TEST_PRIMARY"] = "--wiki"
        calls = self.run_popup()
        self.assertEqual(calls[-1][1], ["--app-id=TUI.float", str(self.popup), "--show", "--", "--wiki"])

    def test_wiki_show_runs_interactive_python_without_an_outer_pager(self):
        calls = self.run_popup("--wiki", "--show", "--", "Mario Balotelli")
        self.assertEqual(calls, [["lookup.py", ["--wiki", "--popup", "--color", "--", "Mario Balotelli"]]])

    def test_installed_layout_uses_lookup_executable(self):
        (self.root / "lookup.py").unlink()
        calls = self.run_popup("--wiki", "--show", "--", "Mario Balotelli")
        self.assertEqual(calls, [["lookup", ["--wiki", "--popup", "--color", "--", "Mario Balotelli"]]])

    def test_dictionary_show_passes_query_literally_and_keeps_pager(self):
        calls = self.run_popup("--show", "--", "--wiki")
        self.assertIn(["lookup.py", ["--color", "--", "--wiki"]], calls)
        self.assertEqual(len(calls), 2)
        self.assertTrue(any(name == "gum" and args[0] == "pager" for name, args in calls))


    def test_a_second_press_closes_the_open_popup_instead_of_stacking(self):
        popup = self.fake_process(str(self.popup), "--show", "--", "happy")
        calls = self.run_popup()
        self.assertEqual(calls, [], "must not read the selection or launch a window")
        self.assertIsNotNone(popup.wait(timeout=3), "the open popup should be closed")

    def test_an_open_wikipedia_popup_is_closed_too(self):
        popup = self.fake_process(str(self.popup), "--wiki", "--show", "--", "Google")
        self.assertEqual(self.run_popup(), [])
        self.assertIsNotNone(popup.wait(timeout=3))

    def test_a_process_merely_mentioning_the_words_is_left_alone(self):
        # e.g. `grep 'lookup-popup --show' notes.txt`, or a shell -c string.
        bystander = self.fake_process(f"grep {self.popup} --show")
        calls = self.run_popup()
        self.assertTrue(any(name == "omarchy-launch-tui" for name, _ in calls))
        self.assertIsNone(bystander.poll(), "an unrelated process must not be killed")

    def test_a_popup_from_another_install_is_left_alone(self):
        other = self.root / "elsewhere" / "lookup-popup"
        other.parent.mkdir()
        other.write_text("#!/bin/sh\n")
        stranger = self.fake_process(str(other), "--show", "--", "happy")
        calls = self.run_popup()
        self.assertTrue(any(name == "omarchy-launch-tui" for name, _ in calls))
        self.assertIsNone(stranger.poll())

if __name__ == "__main__":
    unittest.main(verbosity=2)
