#!/usr/bin/env python3
"""The command line of scripts/release_notes.py, run the way the workflows run it.

A copy of the script and of scripts/lib runs as a child process in a throwaway
repository. The script derives the repository root from its own location, so the
copy reads the fixture's project.yml and history and writes the fixture's
CHANGELOG.md. Each test compares what that process printed, how it exited and what
it left in CHANGELOG.md.

The model is the loopback `Gateway`. The child gets no GitHub token, and every address
that is not this machine goes to `DeadEnd`, a loopback proxy that forwards nothing, so a
run cannot reach the real gateway or GitHub whatever it is asked to do.
"""
from __future__ import annotations

from datetime import date
import http.server
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import threading
from typing import NamedTuple
import unittest

from test_notes_changelog import TRILINGUAL_RECORDED
from test_notes_commits import REPOSITORY
from test_notes_model import Gateway, model_reply, translations, trilingual
from test_release_notes import History, LAYERS, SCRIPTS, release_notes, suffix
from lib.notes import changelog

# A changelog the app cannot read: its only heading names no version.
UNRELEASED = "## Unreleased\n\n### English\n\nUpcoming work.\n\n### 简体中文\n\n即将发布。\n\n"
UNREADABLE = ("MISSING Changelog heading '## Unreleased' is not a semantic version. The app rejects every ## line "
              "that is not x.y.z, including ## Unreleased and headings inside notes.\n")
# What stops a section that is not its language blocks: a commit listing, which is English
# only, or notes that a heading cuts short.
UNTRANSLATED = ("MISSING Release notes must be ### English then ### 简体中文 then ### 한국어, "
                "with category headings at #### (legacy sections may omit Korean). "
                "Listed English notes are a developer preview and are not published.\n")
# How the prompt opens for the fixture's tagged 0.2.0, and for a 0.3.0 that ends at HEAD.
ASKED_FOR_TAGGED = "WallpaperMachine 0.2.0: 2 commits since v0.1.0, newest first."
ASKED_FOR_NEXT = "WallpaperMachine 0.3.0: 1 commit since v0.2.0, newest first."


class DeadEnd(http.server.BaseHTTPRequestHandler):
    """The proxy every run is given: it keeps what a run tried to send beyond this
    machine and forwards nothing."""

    attempts = []

    def refuse(self):
        DeadEnd.attempts.append(f"{self.command} {self.path}")
        self.send_error(502)

    do_CONNECT = do_GET = do_POST = refuse

    def log_message(self, *args):
        pass


class Run(NamedTuple):
    """What one run of the script left for the workflow that started it."""

    code: int
    stdout: str = ""
    stderr: str = ""


class CommandLineTests(unittest.TestCase):
    """Every command of the script: what it prints, how it exits, what it writes and
    whether it asks the model.

    The fixture's project.yml names 0.2.0, which is tagged and has one commit after it;
    0.3.0 is the version a workflow is about to cut from HEAD.
    """

    @classmethod
    def setUpClass(cls):
        directory = tempfile.TemporaryDirectory()
        cls.addClassCleanup(directory.cleanup)
        cls.root = Path(directory.name).resolve()
        history = History(cls.root)
        history.git("remote", "add", "origin", f"https://github.com/{REPOSITORY}.git")
        history.commit("feat: start")
        history.git("tag", "v0.0.9")
        history.commit("feat(panel): first feature")
        history.git("tag", "v0.1.0")
        cls.fix = history.commit("fix(scene): keep layers in place\n\nFixes #41")
        history.commit("docs(testing): record a run")
        cls.bump = history.commit("chore: bump version to 0.2.0")
        history.git("tag", "v0.2.0")
        cls.later = history.commit("feat(media): play the next wallpaper")
        (cls.root / "project.yml").write_text('MARKETING_VERSION: "0.2.0"\nMACOSX_DEPLOYMENT_TARGET: "26.0"\n', encoding="utf-8")
        shutil.copytree(SCRIPTS / "lib", cls.root / "scripts" / "lib", ignore=shutil.ignore_patterns("__pycache__"))
        shutil.copy(SCRIPTS / "release_notes.py", cls.root / "scripts")
        nowhere = cls.serve(DeadEnd)
        cls.environment = {
            "PATH": os.environ["PATH"],
            "PYTHONUTF8": "1",
            "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_CONFIG_NOSYSTEM": "1",
            "RELEASE_NOTES_API_KEY": "test-key",
            "RELEASE_NOTES_API_BASE": cls.serve(Gateway),
            "http_proxy": nowhere,
            "https_proxy": nowhere,
            "HTTP_PROXY": nowhere,
            "HTTPS_PROXY": nowhere,
            "no_proxy": "127.0.0.1,localhost",
            "NO_PROXY": "127.0.0.1,localhost",
        }

    @classmethod
    def serve(cls, handler):
        """The address of a loopback server of `handler` that lasts as long as the class."""
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        cls.addClassCleanup(server.server_close)
        cls.addClassCleanup(server.shutdown)
        return f"http://127.0.0.1:{server.server_address[1]}"

    def setUp(self):
        self.changelog = self.root / "CHANGELOG.md"
        self.output = self.root / "out" / "notes.md"
        self.changelog.unlink(missing_ok=True)
        shutil.rmtree(self.output.parent, ignore_errors=True)
        self.today = date.today().isoformat()
        Gateway.requests, DeadEnd.attempts = [], []
        self.beyond = []

    def tearDown(self):
        self.assertEqual(DeadEnd.attempts, self.beyond, "What the runs tried to send beyond this machine")

    def script(self, argv, asks, **environ):
        """One run of the script in the fixture. `asks` is the opening line of each prompt
        the gateway must receive from it; `environ` replaces variables of the run."""
        received = len(Gateway.requests)
        result = subprocess.run([sys.executable, str(self.root / "scripts" / "release_notes.py"), *argv], cwd=self.root,
                                env={**self.environment, **environ}, capture_output=True, text=True, encoding="utf-8")
        prompts = [payload["messages"][0]["content"].partition("\n")[0] for _, _, payload in Gateway.requests[received:]]
        self.assertEqual(prompts, asks, "What the run asked the model")
        if date.today().isoformat() != self.today:
            self.skipTest("The day changed while the script ran")
        return Run(result.returncode, result.stdout, result.stderr)

    def written(self):
        """CHANGELOG.md as the runs left it, or None when there is none."""
        return self.changelog.read_text(encoding="utf-8") if self.changelog.exists() else None

    def model_writes(self, sha, *issues):
        """The gateway answers with one fix that cites `sha`; the notes the script makes of it."""
        reply = model_reply(trilingual(commits=(sha[:9],), fixed=[LAYERS]))
        Gateway.reply = (200, "text/event-stream", ("\n".join(reply) + "\n").encode())
        links = suffix(sha, *issues)
        return (f"### English\n\n#### Bug Fixes\n\n- Layers stay in place{links}\n\n"
                f"### 简体中文\n\n#### 问题修复\n\n- 图层保持原位{links}\n\n"
                f"### 한국어\n\n#### 버그 수정\n\n- 레이어가 제자리에 유지됨{links}\n")

    def heading(self, version, previous, day):
        return f"## [{version}](https://github.com/{REPOSITORY}/compare/{previous}...v{version}) ({day})\n\n"

    def recorded(self, *numbers):
        """A changelog that already holds translated notes for each of `numbers`, in that order."""
        sections = (f"## [{number}](https://github.com/{REPOSITORY}/compare/v0.0.1...v{number}) (2026-01-01)\n\n"
                    f"{TRILINGUAL_RECORDED}\n" for number in numbers)
        text = (changelog.CHANGELOG_PREAMBLE + "".join(sections)).rstrip("\n") + "\n"
        self.changelog.write_text(text, encoding="utf-8")
        return text

    def page(self, notes, compare, built_from=None):
        """The release page of 0.2.0: the English block of `notes`, the compare link, then
        the install footer for the macOS version the fixture's project.yml names."""
        english = notes.split("\n\n### 简体中文")[0]
        return f"{english}\n\n**Full changelog**: {compare}\n\n{release_notes.install_footer('0.2.0', '26.0', built_from)}\n"

    def test_no_flags_list_the_current_version_up_to_its_tag(self):
        listing = (f"{self.heading('0.2.0', 'v0.1.0', History.DAY)}### English\n\n#### Bug Fixes\n\n"
                   f"- **scene** — Keep layers in place{suffix(self.fix, 41)}\n\n"
                   "Plus 1 documentation, test and tooling commit.\n\n")
        self.assertEqual(self.script([], asks=[]), Run(0, listing))
        self.assertIsNone(self.written())

    def test_the_model_writes_the_printed_section_when_asked(self):
        notes = self.model_writes(self.later)
        run = self.script(["--ai", "--tag", "v0.3.0", "--to", "HEAD"], asks=[ASKED_FOR_NEXT])
        self.assertEqual(run, Run(0, self.heading("0.3.0", "v0.2.0", self.today) + notes + "\n"))
        self.assertIsNone(self.written())

    def test_a_changelog_dry_run_reads_neither_the_changelog_nor_the_range(self):
        self.changelog.write_text(UNRELEASED, encoding="utf-8")
        would = "+ Would write CHANGELOG.md: 0.2.0 — {}; --apply writes it\n"
        for argv, day in ((["--changelog"], History.DAY), (["--release-body", "--changelog"], History.DAY),
                          (["--ai", "--changelog", "--to", "no-such-revision"], self.today)):
            with self.subTest(argv=argv):
                self.assertEqual(self.script(argv, asks=[], RELEASE_NOTES_API_KEY=""), Run(0, would.format(day)))
        self.assertEqual(self.written(), UNRELEASED)

    def test_a_commit_listing_is_refused_as_a_changelog_section(self):
        for argv in (["--changelog", "--apply"], ["--changelog", "--output", str(self.output)]):
            with self.subTest(argv=argv):
                self.assertEqual(self.script(argv, asks=[]), Run(1, "", UNTRANSLATED))
        self.assertIsNone(self.written())
        self.assertFalse(self.output.exists())

    def test_a_heading_the_model_slips_into_its_notes_stops_both_writers(self):
        # The list marker in front keeps the heading through the clean-up of the reply, and the
        # notes alone still read as three language blocks: only the changelog they would make
        # shows a second `##` line, which cuts the section short.
        slipped = translations("- ## Also see the notes", "另见说明", "참고 사항")
        reply = model_reply(trilingual(commits=(self.fix[:9],), summary=slipped, fixed=[LAYERS]))
        Gateway.reply = (200, "text/event-stream", ("\n".join(reply) + "\n").encode())
        for argv in (["--ai", "--changelog", "--apply"],
                     ["--tag", "v0.2.0", "--release-body", "--ai", "--output", str(self.output)]):
            with self.subTest(argv=argv):
                self.assertEqual(self.script(argv, asks=[ASKED_FOR_TAGGED]), Run(1, "", UNTRANSLATED))
        self.assertIsNone(self.written())
        self.assertFalse(self.output.exists())

    def test_the_version_workflow_writes_the_translated_section_above_the_recorded_ones(self):
        recorded = self.recorded("0.2.0")
        notes = self.model_writes(self.later)
        run = self.script(["--tag", "v0.3.0", "--to", "HEAD", "--ai", "--changelog", "--apply"], asks=[ASKED_FOR_NEXT])
        self.assertEqual(run, Run(0, f"OK CHANGELOG.md: 0.3.0 — {self.today}\n"))
        earlier = recorded[len(changelog.CHANGELOG_PREAMBLE):]
        self.assertEqual(self.written(), changelog.CHANGELOG_PREAMBLE + self.heading("0.3.0", "v0.2.0", self.today)
                         + notes + "\n" + earlier)
        path, headers, payload = Gateway.requests[0]
        self.assertEqual((path, headers["x-api-key"], payload["stream"]), ("/v1/messages", "test-key", True))

    def test_the_version_workflow_starts_the_notes_after_the_tag_it_is_given(self):
        notes = self.model_writes(self.fix, 41)
        run = self.script(["--tag", "v0.3.0", "--to", "HEAD", "--ai", "--changelog", "--apply", "--previous", "v0.1.0"],
                          asks=["WallpaperMachine 0.3.0: 3 commits since v0.1.0, newest first."])
        self.assertEqual(run, Run(0, f"OK CHANGELOG.md: 0.3.0 — {self.today}\n"))
        self.assertEqual(self.written(), changelog.CHANGELOG_PREAMBLE + self.heading("0.3.0", "v0.1.0", self.today) + notes)

    def test_an_empty_changelog_gets_the_preamble_above_its_first_section(self):
        self.changelog.write_text("", encoding="utf-8")
        notes = self.model_writes(self.later)
        run = self.script(["--tag", "v0.3.0", "--to", "HEAD", "--ai", "--changelog", "--apply"], asks=[ASKED_FOR_NEXT])
        self.assertEqual(run, Run(0, f"OK CHANGELOG.md: 0.3.0 — {self.today}\n"))
        self.assertEqual(self.written(), changelog.CHANGELOG_PREAMBLE + self.heading("0.3.0", "v0.2.0", self.today) + notes)

    def test_a_section_for_review_goes_to_the_output_and_nowhere_else(self):
        notes = self.model_writes(self.fix, 41)
        run = self.script(["--ai", "--changelog", "--output", str(self.output)], asks=[ASKED_FOR_TAGGED])
        self.assertEqual(run, Run(0, f"+ Would write CHANGELOG.md: 0.2.0 — {History.DAY}; --apply writes it\n"
                                     f"OK Notes for 0.2.0 (v0.1.0..v0.2.0, written by the release-notes model): {self.output}\n"))
        self.assertEqual(self.output.read_text(encoding="utf-8"), self.heading("0.2.0", "v0.1.0", History.DAY) + notes + "\n")
        self.assertIsNone(self.written())

    def test_notes_for_the_whole_history_report_a_range_from_the_first_release(self):
        run = self.script(["--tag", "v0.1.0", "--previous", "", "--output", str(self.output)], asks=[])
        self.assertEqual(run, Run(0, f"OK Notes for 0.1.0 (first release..v0.1.0): {self.output}\n"))
        self.assertTrue(self.output.read_text(encoding="utf-8").startswith(
            f"## [0.1.0](https://github.com/{REPOSITORY}/commits/v0.1.0) ({History.DAY})\n\n### English\n"))
        self.assertIsNone(self.written())

    def test_the_build_workflow_writes_a_missing_section_once_and_then_reuses_it(self):
        notes = self.model_writes(self.fix, 41)
        argv = ["--tag", "v0.2.0", "--release-body", "--ai", "--built-from", self.bump, "--output", str(self.output)]
        left = (changelog.CHANGELOG_PREAMBLE + self.heading("0.2.0", "v0.1.0", History.DAY) + notes,
                self.page(notes, f"https://github.com/{REPOSITORY}/compare/v0.1.0...v0.2.0", self.bump))
        first = self.script(argv, asks=[ASKED_FOR_TAGGED])
        self.assertEqual(first, Run(0, f"OK Notes for 0.2.0 (v0.1.0..v0.2.0, written once into CHANGELOG.md): {self.output}\n",
                                    "OK Wrote localized notes for 0.2.0 into CHANGELOG.md before publish\n"))
        self.assertEqual((self.written(), self.output.read_text(encoding="utf-8")), left)
        again = self.script(argv, asks=[])
        self.assertEqual(again, Run(0, f"OK Notes for 0.2.0 (its CHANGELOG.md section, reused from CHANGELOG.md): {self.output}\n"))
        self.assertEqual((self.written(), self.output.read_text(encoding="utf-8")), left)

    def test_a_recorded_section_is_published_without_the_model(self):
        recorded = self.recorded("0.2.0")
        page = self.page(TRILINGUAL_RECORDED, f"https://github.com/{REPOSITORY}/compare/v0.0.1...v0.2.0")
        for argv in (["--release-body"], ["--tag", "v0.2.0", "--release-body", "--ai"]):
            with self.subTest(argv=argv):
                self.assertEqual(self.script(argv, asks=[], RELEASE_NOTES_API_KEY=""), Run(0, page))
        self.assertEqual(self.written(), recorded)

    def test_publishing_a_version_without_a_section_needs_the_model(self):
        run = self.script(["--tag", "v0.2.0", "--release-body"], asks=[])
        self.assertEqual(run, Run(1, "", "MISSING Publishing needs localized notes. Listed notes are a developer preview; "
                                         "pass --ai, or record a ### English / ### 简体中文 / ### 한국어 section first.\n"))
        self.assertIsNone(self.written())

    def test_the_release_page_is_not_printed_when_the_changelog_flag_is_given(self):
        recorded = self.recorded("0.2.0")
        self.assertEqual(self.script(["--release-body", "--changelog", "--apply"], asks=[]), Run(0))
        run = self.script(["--release-body", "--changelog", "--output", str(self.output)], asks=[])
        self.assertEqual(run, Run(0, f"OK Notes for 0.2.0 (its CHANGELOG.md section, reused from CHANGELOG.md): {self.output}\n"))
        self.assertEqual(self.output.read_text(encoding="utf-8"),
                         self.page(TRILINGUAL_RECORDED, f"https://github.com/{REPOSITORY}/compare/v0.0.1...v0.2.0"))
        self.assertEqual(self.written(), recorded)

    def test_a_rebuild_is_described_until_it_is_applied(self):
        oldest_first = self.recorded("0.0.9", "0.1.0", "0.2.0")
        self.assertEqual(self.script(["--rebuild-changelog"], asks=[]),
                         Run(0, "+ Would rewrite CHANGELOG.md from 3 tags; --apply writes it\n"))
        self.assertEqual(self.written(), oldest_first)
        self.assertEqual(self.script(["--rebuild-changelog", "--apply"], asks=[]),
                         Run(0, "OK Rewrote CHANGELOG.md from 3 tags, keeping recorded sections\n"))
        written = self.written()
        self.assertEqual(written, self.recorded("0.2.0", "0.1.0", "0.0.9"))

    def test_a_rebuild_that_would_list_a_version_writes_nothing(self):
        recorded = self.recorded("0.2.0")
        self.assertEqual(self.script(["--rebuild-changelog", "--apply"], asks=[]), Run(1, "", UNTRANSLATED))
        self.assertEqual(self.written(), recorded)

    def test_a_rebuild_never_asks_the_model(self):
        run = self.script(["--rebuild-changelog", "--ai", "--apply"], asks=[])
        self.assertEqual(run, Run(1, "", "MISSING --rebuild-changelog never calls the model: "
                                         "it keeps recorded sections and lists the commits of the rest\n"))
        self.assertIsNone(self.written())

    def test_a_changelog_the_app_cannot_read_stops_every_writer_before_the_model(self):
        self.changelog.write_text(UNRELEASED, encoding="utf-8")
        for argv in (["--tag", "v0.3.0", "--to", "HEAD", "--ai", "--changelog", "--apply"],
                     ["--tag", "v0.2.0", "--release-body", "--ai", "--output", str(self.output)],
                     ["--rebuild-changelog", "--apply"]):
            with self.subTest(argv=argv):
                self.assertEqual(self.script(argv, asks=[]), Run(1, "", UNREADABLE))
        self.assertEqual(self.written(), UNRELEASED)
        self.assertFalse(self.output.exists())

    def test_an_address_beyond_this_machine_is_never_reached(self):
        self.beyond = ["CONNECT gateway.invalid:443"]
        run = self.script(["--ai"], asks=[], RELEASE_NOTES_API_BASE="https://gateway.invalid")
        self.assertEqual((run.code, run.stdout), (1, ""))
        self.assertIn("Could not reach the release-notes model at https://gateway.invalid/v1/messages", run.stderr)


if __name__ == "__main__":
    unittest.main()
