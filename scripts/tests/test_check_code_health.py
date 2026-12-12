#!/usr/bin/env python3
"""Code health check: review parsing, the ratchet, file selection, the baseline update and the exit codes."""
import argparse
from collections.abc import Sequence
import contextlib
from dataclasses import dataclass, field
import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
SPEC = importlib.util.spec_from_file_location("check_code_health", SCRIPTS / "check_code_health.py")
check_code_health = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = check_code_health
SPEC.loader.exec_module(check_code_health)

MARK = check_code_health.MARK
Summary = check_code_health.Summary
IDENTITY = ["-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false"]
# Made up for these tests: strings that only look like credentials (hex, base64, base64url).
LOOKALIKES = ("fedcba9876543210" * 3, "abc+DEF/ghi0" * 3 + "==", "0a-B1c_D2e-F3g_H" * 3)


def scored(path, score, review=()):
    """One line of `cs review --output-format jsonl` for a file cs reviewed."""
    return json.dumps({"score": score, "review": list(review), "path": path})


def unreadable(path, error="Error reading file"):
    """The line cs prints for a file it could not review."""
    return json.dumps({"path": path, "error": error})


@dataclass
class FakeTools:
    """Stands in for git and cs; nothing real is run.

    git answers from the lists it is given: the files `changed` since the merge base, the `untracked`
    ones, every `tracked` one, the tracked ones `deleted` from the working tree and the tracked ones the
    search ignore file keeps `hidden`. cs prints the `review` lines and exits with `status`. A tool named
    in `absent` is not installed.

    cs answers only `review`: any other subcommand gets what the real cs gives one it does not have, its
    usage and status 1. It reads the flags as `cs review --help` describes them: `--file-list -` takes the
    paths from stdin, one per line or NUL-separated with `--null`, and only `--output-format jsonl` prints
    a line per file.
    """

    review: Sequence[str] = ()
    status: int = 0
    stderr: str = ""
    absent: Sequence[str] = ()
    git_status: int = 0
    changed: Sequence[str] = ()
    untracked: Sequence[str] = ()
    tracked: Sequence[str] = ()
    deleted: Sequence[str] = ()
    hidden: Sequence[str] = ()
    reviews: list = field(default_factory=list, init=False)  # the paths and the environment every cs call was given

    def __call__(self, command, cwd=None, env=None, input=None):
        command = [str(part) for part in command]
        if command[0] in self.absent:
            raise FileNotFoundError(command[0])
        return self.cs(command, env, input) if command[0] == "cs" else self.git(command)

    def cs(self, command, env, input):
        if command[1] != "review":
            return subprocess.CompletedProcess(command, 1, "USAGE\n  $ cs <command> [--help | <args>]\n",
                                               f'Invalid arguments: ("{command[1]}")\n')
        follows = dict(zip(command, command[1:]))  # each argument to the one after it
        listed = input.split("\0" if "--null" in command else "\n") if follows.get("--file-list") == "-" else []
        self.reviews.append(([path for path in listed if path], env))
        results = "".join(f"{line}\n" for line in self.review)
        printed = results if follows.get("--output-format") == "jsonl" else "Code health score: 10.0\n"
        return subprocess.CompletedProcess(command, self.status, printed, self.stderr)

    def git(self, command):
        if self.git_status:
            return subprocess.CompletedProcess(command, self.git_status, "", "fatal: Not a valid object name\nhint")
        if command[1] == "merge-base":
            return subprocess.CompletedProcess(command, 0, "0123456789abcdef\n", "")
        listing = ("changed" if command[1] == "diff" else "untracked" if "--others" in command
                   else "hidden" if "--ignored" in command else "deleted" if "--deleted" in command
                   else "tracked")
        return subprocess.CompletedProcess(command, 0, "".join(f"{path}\0" for path in getattr(self, listing)), "")

    def reviewed_paths(self):
        return [path for paths, _ in self.reviews for path in paths]


# A cs for the test that starts a real process. It notes two variables of its environment in a file beside
# itself, then gives every file it is handed the score written in that file, which it can read only from the
# checkout.
STAND_IN_CS = r"""#!/bin/sh
printf '%s\n' "$CS_DISABLE_VERSION_CHECK" "$CODE_HEALTH_TEST_MARKER" > "$0.started"
tr '\0' '\n' | while IFS= read -r path; do
    printf '{"score": %s, "review": [], "path": "%s"}\n' "$(cat "$path")" "$path"
done
"""


class CheckCase(unittest.TestCase):
    """A checkout in a temporary directory, with the baseline and the report inside it."""

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve()
        self.baseline = self.root / check_code_health.BASELINE
        self.output = self.root / "report"

    def write(self, path, text=""):
        file = self.root / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(text)
        return file

    def have_baseline(self, entries):
        """Commit a baseline, as it were, with every file it names present in the checkout."""
        for path in entries:
            self.write(path)
        self.write(check_code_health.BASELINE, json.dumps(entries, indent=2) + "\n")

    def check(self, *arguments, tools):
        stdout = io.StringIO()
        with contextlib.redirect_stdout(stdout):
            code = check_code_health.main(list(arguments), runner=tools, root=self.root, output=self.output)
        return code, stdout.getvalue().splitlines()

    def report(self):
        return json.loads((self.output / "report.json").read_text())


class ReviewParsingTests(unittest.TestCase):
    def test_a_line_is_a_reviewed_file_an_unreviewable_file_or_noise(self):
        finding = {"category": "Complex Method", "functions": [{"title": "main", "details": "cc = 12"}]}
        found = check_code_health.parse_review("\n".join([
            scored("scripts/a.py", 9.66, [finding]),
            scored("App/Empty.h", None),
            unreadable("scripts/gone.py", "Error reading file scripts/gone.py (No such file or directory)"),
            "warning: something cs prints that is not a result",
            "[1, 2]",
            json.dumps({"score": 7.0}),
            "",
        ]))
        self.assertEqual(found.scores, {"scripts/a.py": 9.66, "App/Empty.h": None})
        self.assertEqual(found.reviewed["scripts/a.py"]["review"], [finding])
        self.assertEqual(found.failed, {"scripts/gone.py": "Error reading file scripts/gone.py (No such file or directory)"})

    def test_a_score_that_is_not_a_number_is_not_a_result(self):
        found = check_code_health.parse_review(scored("scripts/a.py", "high") + "\n" + json.dumps({"path": "scripts/b.py"}))
        self.assertEqual((found.reviewed, found.failed), ({}, {}))


class RatchetTests(unittest.TestCase):
    def test_where_a_file_stands_against_its_entry(self):
        for entry, score, expected in (
            (3.9, 3.89, "regressed"),
            (3.9, 1.0, "regressed"),
            (3.9, 3.9, "unchanged"),
            (3.9, 3.95, "unchanged"),
            (3.9, 3.99, "unchanged"),
            (3.9, 4.0, "improved"),
            (3.9, 9.4, "improved"),
            (8.9, 9.0, "improved"),
            (None, 8.99, "new-low"),
            (None, 0.0, "new-low"),
            (None, 9.0, "healthy"),
            (None, 10.0, "healthy"),
            (3.9, None, "unscored"),
            (None, None, "unscored"),
        ):
            with self.subTest(entry=entry, score=score):
                self.assertEqual(check_code_health.judge(entry, score), expected)

    def test_scores_compare_as_written_not_as_binary_fractions(self):
        # 5.7 + 0.1 and 0.2 + 0.1 are not 5.8 and 0.3 in binary floating point.
        self.assertEqual(check_code_health.judge(5.7, 5.8), "improved")
        self.assertEqual(check_code_health.judge(0.2, 0.3), "improved")
        self.assertEqual(check_code_health.judge(5.7, 5.79), "unchanged")

    def test_a_baseline_entry_is_the_score_rounded_down_to_one_decimal(self):
        for score, entry in ((3.95, 3.9), (8.99, 8.9), (4.0, 4.0), (4.6, 4.6), (0.07, 0.0), (1, 1.0), (5.799, 5.7)):
            with self.subTest(score=score):
                self.assertEqual(check_code_health.floor_tenth(score), entry)

    def test_every_reviewed_file_is_compared_in_path_order(self):
        standings = check_code_health.compare({"b.py": 5.0, "gone.py": 2.0}, {"c.py": 9.5, "b.py": 4.2, "a.py": 8.0})
        self.assertEqual([(standing.path, standing.entry, standing.outcome) for standing in standings],
                         [("a.py", None, "new-low"), ("b.py", 5.0, "regressed"), ("c.py", None, "healthy")])


class VerdictTests(unittest.TestCase):
    def test_only_a_clean_complete_run_passes_and_only_enforce_fails(self):
        clean = Summary(reviewed=4, unscored=1, improved=2)
        for name, summary, not_run, mark, enforced in (
            ("clean", clean, "", "ok", 0),
            ("nothing to review", Summary(), "", "ok", 0),
            ("below the ratchet", clean._replace(breaks=1), "", "warn", 1),
            ("a file not reviewed", clean._replace(unchecked=1), "", "warn", 1),
            ("no file reviewed", Summary(unchecked=3), "", "warn", 1),
            ("not run", Summary(), "cs is not installed", "missing", 1),
            ("not run after a clean look", clean, "cs is not installed", "missing", 1),
        ):
            with self.subTest(name):
                report_only = check_code_health.verdict(summary, False, not_run)
                self.assertEqual((report_only.mark, report_only.status), (mark, 0))
                enforcing = check_code_health.verdict(summary, True, not_run)
                self.assertEqual(enforcing.status, enforced)
                self.assertEqual(enforcing.mark, "missing" if enforced else "ok")

    def test_a_run_that_is_not_complete_says_so(self):
        self.assertIn("incomplete", check_code_health.verdict(Summary(reviewed=2, unchecked=1), False).text)
        self.assertIn("not checked: no cs", check_code_health.verdict(Summary(), False, not_run="no cs").text)
        self.assertNotIn("incomplete", check_code_health.verdict(Summary(reviewed=2, breaks=1), False).text)

    def test_a_report_only_finding_names_the_flag_that_would_fail_it(self):
        self.assertIn("--enforce", check_code_health.verdict(Summary(reviewed=2, breaks=1), False).text)
        self.assertNotIn("--enforce", check_code_health.verdict(Summary(reviewed=2, breaks=1), True).text)
        self.assertNotIn("--enforce", check_code_health.verdict(Summary(reviewed=2), False).text)


class SelectionTests(CheckCase):
    def selected(self, *arguments, tools):
        self.check(*arguments, tools=tools)
        return tools.reviewed_paths()

    def test_the_default_is_the_first_party_source_this_change_touches(self):
        self.write(".ignore", "App/Bridge/Generated/\n")
        tools = FakeTools(
            changed=["App/AppDelegate.swift", "App/Bridge/Generated/Bridge.swift", "App/Resources/Localizable.xcstrings",
                     "README.md", "Renderer/Core/src/lib.rs", "Renderer/Engine/src/Scene.cpp", "Renderer/Engine/src/Scene.hpp",
                     "Renderer/Engine/CMakeLists.txt", "Tests/Unit/Panel/PanelTests.swift", "ThirdParty/naga/src/lib.rs",
                     "docs/build.md", "scripts/build.py", "scripts/code_health_baseline.json", "tools/helper.py"],
            untracked=["Extension/New.swift", "Shared/New.h", "Shared/New.m", "Shared/New.mm", "Shared/notes.txt", "new.c"],
            hidden=["App/Bridge/Generated/Bridge.swift"])
        self.assertEqual(self.selected(tools=tools), [
            "App/AppDelegate.swift", "Extension/New.swift", "Renderer/Core/src/lib.rs", "Renderer/Engine/src/Scene.cpp",
            "Renderer/Engine/src/Scene.hpp", "Shared/New.h", "Shared/New.m", "Shared/New.mm",
            "Tests/Unit/Panel/PanelTests.swift", "scripts/build.py"])

    def test_all_is_every_tracked_first_party_source_file(self):
        self.write(".ignore", "App/Bridge/Generated/\n")
        tools = FakeTools(tracked=["scripts/build.py", "App/Bridge/Generated/Bridge.swift", "App/Main.swift",
                                   "App/Info.plist", "Renderer/Shader/tests/c/abi.c", "ThirdParty/naga/src/lib.rs",
                                   "tools/helper.py", "setup.py"],
                          hidden=["App/Bridge/Generated/Bridge.swift", "ThirdParty/naga/src/lib.rs"],
                          changed=["scripts/changed_only.py"], untracked=["scripts/untracked_only.py"])
        self.assertEqual(self.selected("--all", tools=tools),
                         ["App/Main.swift", "Renderer/Shader/tests/c/abi.c", "scripts/build.py"])

    def test_all_leaves_out_a_tracked_file_that_is_gone_from_the_working_tree(self):
        tools = FakeTools(tracked=["App/Main.swift", "App/Removed.swift", "scripts/build.py"], deleted=["App/Removed.swift"])
        self.assertEqual(self.selected("--all", tools=tools), ["App/Main.swift", "scripts/build.py"])

    def test_named_paths_are_reviewed_exactly_as_named_without_asking_git(self):
        named = [self.write("docs/snippet.py"), self.write("scripts/build.py"), self.write("scripts/build.py")]
        tools = FakeTools(absent=("git",), changed=["scripts/other.py"])
        self.assertEqual(self.selected(*map(str, named), tools=tools), ["docs/snippet.py", "scripts/build.py"])

    def test_a_named_path_outside_the_repository_stops_the_check(self):
        tools = FakeTools()
        code, lines = self.check("--enforce", str(self.root.parent / "elsewhere.py"), tools=tools)
        self.assertEqual((code, tools.reviews), (1, []))
        self.assertTrue(lines[-1].startswith(f"{MARK.missing} code health not checked: "), lines)
        self.assertIn("outside the repository", lines[-1])

    def test_all_and_named_paths_are_one_or_the_other(self):
        with self.assertRaises(SystemExit) as stopped, contextlib.redirect_stderr(io.StringIO()):
            check_code_health.main(["--all", "scripts/build.py"], runner=FakeTools(), root=self.root, output=self.output)
        self.assertEqual(stopped.exception.code, 2)

    def test_a_change_without_first_party_source_reviews_nothing_and_passes(self):
        tools = FakeTools(changed=["docs/build.md", "README.md"], absent=("cs",))
        code, lines = self.check("--enforce", tools=tools)
        self.assertEqual((code, tools.reviews), (0, []))
        self.assertTrue(lines[-1].startswith(f"{MARK.ok} code health: no first-party source file"), lines)

    def test_a_failing_git_is_a_check_that_did_not_run(self):
        tools = FakeTools(git_status=128, changed=["scripts/build.py"])
        self.assertEqual(self.check(tools=tools)[0], 0)
        code, lines = self.check("--enforce", "--base", "origin/nowhere", tools=tools)
        self.assertEqual((code, tools.reviews), (1, []))
        self.assertEqual(lines, [f"{MARK.missing} code health not checked: git merge-base exited with status 128: "
                                 "fatal: Not a valid object name"])


class Repository:
    """A real repository, so the selection is what git itself says a change touches."""

    def __init__(self, root):
        self.root = root
        self.git("init", "--quiet", "-b", "main")

    def git(self, *arguments):
        subprocess.run(["git", *IDENTITY, "-C", str(self.root), *arguments], check=True, capture_output=True)

    def write(self, path, text):
        file = self.root / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(text)

    def commit(self, message):
        self.git("add", "--all")
        self.git("commit", "--quiet", "-m", message)

    def select(self, **options):
        options = argparse.Namespace(**{"paths": [], "all": False, "base": "main", **options})
        check = check_code_health.Check(self.root, options, check_code_health.run_command, self.root / "report")
        return check_code_health.select(check).paths


class GitSelectionTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.repository = Repository(Path(directory.name).resolve())

    def branch_off(self, ignore):
        """main, then a branch with every kind of change, while main moves on."""
        repository = self.repository
        for path in ("App/Kept.swift", "App/Committed.swift", "App/Staged.swift", "App/Unstaged.swift",
                     "App/Deleted.swift", "App/Bridge/Generated/Bridge.swift", "docs/guide.md"):
            repository.write(path, "one\n")
        repository.write(".gitignore", "scratch/\n")
        if ignore:
            repository.write(".ignore", "# generated\nApp/Bridge/Generated/\n")
        repository.commit("main")
        repository.git("switch", "--quiet", "-c", "work")
        for path in ("App/Committed.swift", "App/Bridge/Generated/Bridge.swift", "docs/guide.md",
                     "Renderer/Core/src/added.rs"):
            repository.write(path, "two\n")
        repository.commit("work")
        repository.git("switch", "--quiet", "main")
        repository.write("App/Kept.swift", "main moved on\n")
        repository.commit("main moves on")
        repository.git("switch", "--quiet", "work")
        repository.write("App/Staged.swift", "two\n")
        repository.git("add", "App/Staged.swift")
        repository.write("App/Unstaged.swift", "two\n")
        repository.git("rm", "--quiet", "App/Deleted.swift")
        for path in ("scripts/untracked.py", "notes.txt", "App/Bridge/Generated/Scratch.swift", "scripts/scratch/try.py"):
            repository.write(path, "new\n")

    def test_committed_staged_unstaged_and_untracked_changes_since_the_merge_base(self):
        self.branch_off(ignore=True)
        self.assertEqual(self.repository.select(), [
            "App/Committed.swift", "App/Staged.swift", "App/Unstaged.swift", "Renderer/Core/src/added.rs",
            "scripts/untracked.py"])

    def test_all_lists_the_tracked_source_whatever_changed(self):
        self.branch_off(ignore=True)
        self.assertEqual(self.repository.select(all=True), [
            "App/Committed.swift", "App/Kept.swift", "App/Staged.swift", "App/Unstaged.swift",
            "Renderer/Core/src/added.rs"])

    def test_a_tracked_file_deleted_without_staging_the_deletion_is_not_selected(self):
        self.branch_off(ignore=True)
        for path in ("App/Committed.swift", "App/Kept.swift"):
            (self.repository.root / path).unlink()
        self.assertEqual(self.repository.select(), [
            "App/Staged.swift", "App/Unstaged.swift", "Renderer/Core/src/added.rs", "scripts/untracked.py"])
        self.assertEqual(self.repository.select(all=True), [
            "App/Staged.swift", "App/Unstaged.swift", "Renderer/Core/src/added.rs"])

    def test_without_a_search_ignore_file_nothing_is_hidden(self):
        self.branch_off(ignore=False)
        self.assertEqual(self.repository.select(), [
            "App/Bridge/Generated/Bridge.swift", "App/Bridge/Generated/Scratch.swift", "App/Committed.swift",
            "App/Staged.swift", "App/Unstaged.swift", "Renderer/Core/src/added.rs", "scripts/untracked.py"])

    def test_an_unknown_base_is_a_check_that_did_not_run(self):
        self.branch_off(ignore=True)
        with self.assertRaises(check_code_health.ToolError):
            self.repository.select(base="origin/nowhere")


class BaselineUpdateTests(CheckCase):
    def test_reviewed_entries_are_rewritten_and_the_rest_kept(self):
        baseline = {"b/regressed.py": 6.0, "a/improved.py": 3.9, "c/healthy_now.py": 8.9, "d/not_reviewed.py": 2.5,
                    "e/emptied.py": 7.0, "f/deleted.py": 5.5, "g/same.py": 4.0}
        scores = {"b/regressed.py": 5.55, "a/improved.py": 4.6, "c/healthy_now.py": 9.0, "e/emptied.py": None,
                  "g/same.py": 4.09, "h/new_low.py": 8.99, "i/new_healthy.py": 9.31, "j/no_code.h": None}
        updated = check_code_health.updated_baseline(baseline, scores, stale=["f/deleted.py"])
        self.assertEqual(updated, {"a/improved.py": 4.6, "b/regressed.py": 5.5, "d/not_reviewed.py": 2.5,
                                   "g/same.py": 4.0, "h/new_low.py": 8.9})
        self.assertEqual(list(updated), sorted(updated))

    def test_update_baseline_writes_a_sorted_file_with_one_entry_a_line(self):
        self.have_baseline({"scripts/old.py": 3.9, "App/Legacy.swift": 4.6, "App/Split.swift": 2.0})
        (self.root / "App/Split.swift").unlink()
        tools = FakeTools(changed=["App/Legacy.swift", "App/Part.swift", "scripts/new_tool.py"],
                          review=[scored("App/Legacy.swift", 9.35), scored("App/Part.swift", 8.47),
                                  scored("scripts/new_tool.py", 10.0)])
        code, lines = self.check("--update-baseline", tools=tools)
        self.assertEqual(code, 0)
        self.assertEqual(self.baseline.read_text(), '{\n  "App/Part.swift": 8.4,\n  "scripts/old.py": 3.9\n}\n')
        self.assertIn(f"{MARK.step} {check_code_health.BASELINE}: 1 added, 2 removed", lines)
        self.assertEqual(self.report()["baseline_rewritten"], {"raised": 0, "lowered": 0, "added": 1, "removed": 2})

    def test_a_second_update_changes_nothing(self):
        self.have_baseline({"scripts/old.py": 3.9})
        tools = FakeTools(changed=["scripts/old.py"], review=[scored("scripts/old.py", 5.25)])
        self.check("--update-baseline", tools=tools)
        first = self.baseline.read_bytes()
        _, lines = self.check("--update-baseline", tools=tools)
        self.assertEqual(self.baseline.read_bytes(), first)
        self.assertEqual(json.loads(first), {"scripts/old.py": 5.2})
        self.assertIn(f"{MARK.step} {check_code_health.BASELINE}: already up to date", lines)

    def test_the_first_update_creates_the_baseline(self):
        tools = FakeTools(tracked=["App/Main.swift", "scripts/build.py", "App/Empty.h"],
                          review=[scored("App/Main.swift", 4.6), scored("scripts/build.py", 9.0), scored("App/Empty.h", None)])
        self.check("--all", "--update-baseline", tools=tools)
        self.assertEqual(json.loads(self.baseline.read_text()), {"App/Main.swift": 4.6})

    def test_an_update_lowers_an_entry_only_while_still_reporting_the_regression(self):
        self.have_baseline({"scripts/old.py": 3.9})
        tools = FakeTools(changed=["scripts/old.py"], review=[scored("scripts/old.py", 3.05)])
        code, lines = self.check("--update-baseline", "--enforce", tools=tools)
        self.assertEqual(code, 1)
        self.assertIn(f"{MARK.missing} scripts/old.py: 3.05 is below its baseline 3.9", lines)
        self.assertEqual(json.loads(self.baseline.read_text()), {"scripts/old.py": 3.0})

    def test_a_file_cs_could_not_review_keeps_its_entry(self):
        self.have_baseline({"scripts/old.py": 3.9, "scripts/other.py": 5.0})
        tools = FakeTools(changed=["scripts/old.py", "scripts/other.py"], status=2,
                          review=[unreadable("scripts/old.py"), scored("scripts/other.py", 6.0)])
        self.check("--update-baseline", tools=tools)
        self.assertEqual(json.loads(self.baseline.read_text()), {"scripts/old.py": 3.9, "scripts/other.py": 6.0})

    def test_a_check_that_did_not_run_leaves_the_baseline_alone(self):
        self.have_baseline({"scripts/old.py": 3.9, "scripts/gone.py": 1.0})
        (self.root / "scripts/gone.py").unlink()
        before = self.baseline.read_bytes()
        for tools in (FakeTools(changed=["scripts/old.py"], absent=("cs",)),
                      FakeTools(changed=["scripts/old.py"], status=1, stderr="error: unauthorized")):
            with self.subTest(absent=tools.absent):
                self.check("--update-baseline", tools=tools)
                self.assertEqual(self.baseline.read_bytes(), before)

    def test_a_baseline_that_cannot_be_read_stops_the_check(self):
        for text in ("{not json", '["scripts/old.py"]', '{"scripts/old.py": "low"}'):
            with self.subTest(text=text):
                self.write(check_code_health.BASELINE, text)
                tools = FakeTools(changed=["scripts/old.py"], review=[scored("scripts/old.py", 9.5)])
                code, lines = self.check("--enforce", "--update-baseline", tools=tools)
                self.assertEqual((code, tools.reviews), (1, []))
                self.assertTrue(lines[-1].startswith(f"{MARK.missing} code health not checked: "), lines)
                self.assertEqual(self.baseline.read_text(), text)


class RunTests(CheckCase):
    """The whole check on canned cs output: what it prints, what it writes and how it exits."""

    def test_a_file_below_its_entry_is_reported_and_fails_only_when_enforced(self):
        self.have_baseline({"scripts/old.py": 3.9, "scripts/other.py": 5.0})
        tools = FakeTools(changed=["scripts/old.py", "scripts/other.py"],
                          review=[scored("scripts/old.py", 3.52), scored("scripts/other.py", 5.04)])
        code, lines = self.check(tools=tools)
        self.assertEqual(code, 0)
        self.assertIn(f"{MARK.warn} scripts/old.py: 3.52 is below its baseline 3.9", lines)
        self.assertTrue(lines[-1].startswith(f"{MARK.warn} code health: 2 of 2 file(s) reviewed, 1 below the ratchet"), lines)
        self.assertFalse([line for line in lines if "scripts/other.py" in line])
        code, lines = self.check("--enforce", tools=tools)
        self.assertEqual(code, 1)
        self.assertIn(f"{MARK.missing} scripts/old.py: 3.52 is below its baseline 3.9", lines)
        self.assertTrue(lines[-1].startswith(f"{MARK.missing} code health: "), lines)

    def test_a_file_outside_the_baseline_may_not_be_below_nine(self):
        tools = FakeTools(changed=["scripts/low.py", "scripts/fine.py"],
                          review=[scored("scripts/low.py", 8.99), scored("scripts/fine.py", 9.0)])
        code, lines = self.check(tools=tools)
        self.assertEqual(code, 0)
        self.assertIn(f"{MARK.warn} scripts/low.py: 8.99 is below 9.0 and the file is not in the baseline", lines)
        self.assertFalse([line for line in lines if "scripts/fine.py" in line])
        self.assertEqual(self.check("--enforce", tools=tools)[0], 1)

    def test_a_gain_of_a_tenth_is_shown_and_suggests_the_baseline_update(self):
        self.have_baseline({"scripts/better.py": 3.9, "scripts/same.py": 5.0})
        tools = FakeTools(changed=["scripts/better.py", "scripts/same.py"],
                          review=[scored("scripts/better.py", 4.0), scored("scripts/same.py", 5.09)])
        code, lines = self.check("--enforce", tools=tools)
        self.assertEqual(code, 0)
        self.assertIn(f"{MARK.ok} scripts/better.py: 4.0, up from its baseline 3.9", lines)
        self.assertEqual([line for line in lines if "--update-baseline" in line],
                         [f"{MARK.step} 1 file(s) improved by 0.1 or more: record it with --update-baseline"])
        self.assertTrue(lines[-1].startswith(f"{MARK.ok} code health: 2 of 2 file(s) reviewed, 0 below the ratchet, 1 improved"), lines)

    def test_an_unchanged_score_prints_only_the_verdict(self):
        self.have_baseline({"scripts/same.py": 5.0})
        tools = FakeTools(changed=["scripts/same.py", "scripts/fine.py", "App/Empty.h"],
                          review=[scored("scripts/same.py", 5.09), scored("scripts/fine.py", 9.6), scored("App/Empty.h", None)])
        code, lines = self.check("--enforce", tools=tools)
        self.assertEqual(code, 0)
        self.assertEqual([line[:len(MARK.step) + 10] for line in lines[:-1]], [f"{MARK.step} Reviewing"])
        self.assertTrue(lines[-1].startswith(f"{MARK.ok} code health: 3 of 3 file(s) reviewed, 0 below the ratchet, "
                                             "0 improved, 1 without a score"), lines)

    def test_a_baseline_entry_for_a_file_that_is_gone_suggests_the_update(self):
        self.have_baseline({"scripts/split.py": 2.0})
        (self.root / "scripts/split.py").unlink()
        tools = FakeTools(changed=["scripts/part.py"], review=[scored("scripts/part.py", 9.5)])
        code, lines = self.check("--enforce", tools=tools)
        self.assertEqual(code, 0)
        self.assertEqual(len([line for line in lines if "--update-baseline" in line and "gone" in line]), 1, lines)
        self.assertEqual(self.report()["stale_baseline_entries"], ["scripts/split.py"])

    def test_every_file_goes_to_one_cs_call_that_does_not_look_for_updates(self):
        paths = [f"scripts/tool_{index}.py" for index in range(40)]
        tools = FakeTools(changed=paths, review=[scored(path, 10.0) for path in paths])
        self.check(tools=tools)
        self.assertEqual(len(tools.reviews), 1)
        self.assertEqual(tools.reviewed_paths(), sorted(paths))
        environment = tools.reviews[0][1]
        self.assertEqual(environment["CS_DISABLE_VERSION_CHECK"], "1")

    def test_cs_starts_in_the_checkout_with_the_environment_of_the_check_and_no_update_check(self):
        stand_in = self.write("bin/cs", STAND_IN_CS)
        stand_in.chmod(0o755)
        named = [self.write("scripts/tool.py", "9.25"), self.write("App/Main.swift", "10.0")]
        environment = {"PATH": f"{stand_in.parent}{os.pathsep}{os.environ['PATH']}",
                       "CODE_HEALTH_TEST_MARKER": "set by the test"}
        with mock.patch.dict(os.environ, environment):
            code, _ = self.check("--enforce", *map(str, named), tools=check_code_health.run_command)
        self.assertEqual(code, 0)
        self.assertEqual({file["path"]: file["score"] for file in self.report()["files"]},
                         {"App/Main.swift": 10.0, "scripts/tool.py": 9.25})
        self.assertEqual(Path(f"{stand_in}.started").read_text().splitlines(), ["1", "set by the test"])

    def test_the_report_holds_every_reviewed_file_with_what_cs_found(self):
        self.have_baseline({"scripts/old.py": 3.9})
        finding = {"category": "Complex Method", "functions": [{"title": "main", "details": "cc = 12"}]}
        tools = FakeTools(changed=["scripts/old.py", "scripts/fine.py"],
                          review=[scored("scripts/old.py", 3.5, [finding]), scored("scripts/fine.py", 10.0)])
        _, lines = self.check(tools=tools)
        report = self.report()
        self.assertEqual(report["files"], [
            {"path": "scripts/fine.py", "score": 10.0, "baseline": None, "outcome": "healthy", "review": []},
            {"path": "scripts/old.py", "score": 3.5, "baseline": 3.9, "outcome": "regressed", "review": [finding]}])
        self.assertEqual((report["summary"]["reviewed"], report["summary"]["breaks"], report["exit"]), (2, 1, 0))
        self.assertTrue(lines[-1].endswith("; report: report/report.json"), lines)

    def test_a_missing_cs_is_not_a_pass(self):
        tools = FakeTools(changed=["scripts/build.py"], absent=("cs",))
        code, lines = self.check(tools=tools)
        self.assertEqual(code, 0)
        self.assertEqual(lines[-1], f"{MARK.missing} code health not checked: cs is not installed (or not on PATH)")
        self.assertFalse([line for line in lines if line.startswith(MARK.ok)])
        self.assertFalse(self.output.exists())
        self.assertEqual(self.check("--enforce", tools=tools)[0], 1)

    def test_a_cs_that_cannot_be_started_is_not_a_pass(self):
        def denied(command, **_):
            raise PermissionError(13, "Permission denied")

        code, lines = self.check("--enforce", str(self.write("scripts/build.py")), tools=denied)
        self.assertEqual(code, 1)
        self.assertEqual(lines[-1], f"{MARK.missing} code health not checked: cs could not be started: Permission denied")

    def test_a_cs_that_fails_without_a_result_is_not_a_pass_and_shows_one_line_of_what_it_said(self):
        said = "error: Unauthorized: no valid session. " + "Sign in and run the check again. " * 12
        tools = FakeTools(changed=["scripts/build.py"], status=1, stderr=f"{said}\nsecond line\nthird line")
        code, lines = self.check(tools=tools)
        self.assertEqual(code, 0)
        self.assertEqual(lines[-1], f"{MARK.missing} code health not checked: cs exited with status 1: {said[:200]}")
        self.assertFalse([line for line in lines if line.startswith(MARK.ok) or "second line" in line])
        self.assertEqual(self.check("--enforce", tools=tools)[0], 1)

    def test_a_cs_that_fails_silently_is_not_a_pass(self):
        for status, printed in ((3, ""), (0, ""), (1, "Usage: cs review\nnot json")):
            with self.subTest(status=status, printed=printed):
                tools = FakeTools(changed=["scripts/build.py"], status=status, review=printed.splitlines())
                code, lines = self.check("--enforce", tools=tools)
                self.assertEqual(code, 1)
                self.assertEqual(lines[-1], f"{MARK.missing} code health not checked: cs exited with status {status} "
                                            "and returned no result")

    def test_what_looks_like_a_credential_in_a_failure_is_never_shown(self):
        for secret in LOOKALIKES:
            with self.subTest(secret=secret[:6]):
                tools = FakeTools(changed=["scripts/build.py"], status=1,
                                  stderr=f"error: rejected token {secret} for account 7")
                _, lines = self.check(tools=tools)
                self.assertEqual(lines[-1], f"{MARK.missing} code health not checked: cs exited with status 1: "
                                            "error: rejected token [masked] for account 7")
                self.assertNotIn(secret[:8], "\n".join(lines))

    def test_a_credential_the_length_limit_cuts_is_not_shown_in_part(self):
        said = "error: " + "no session " * 17  # 194 characters, so the limit falls inside what follows
        tools = FakeTools(changed=["scripts/build.py"], status=1, stderr=said + LOOKALIKES[0])
        _, lines = self.check(tools=tools)
        self.assertEqual(lines[-1], f"{MARK.missing} code health not checked: cs exited with status 1: "
                                    + (said + "[masked]")[:200])
        self.assertNotIn(LOOKALIKES[0][:4], lines[-1])

    def test_what_looks_like_a_credential_in_a_file_error_is_neither_shown_nor_stored(self):
        tools = FakeTools(changed=["scripts/build.py"], status=2,
                          review=[unreadable("scripts/build.py", f"rejected token {LOOKALIKES[1]}")])
        _, lines = self.check(tools=tools)
        self.assertIn(f"{MARK.missing} scripts/build.py: rejected token [masked]", lines)
        self.assertNotIn(LOOKALIKES[1][:8], "\n".join(lines) + (self.output / "report.json").read_text())

    def test_a_file_cs_cannot_review_leaves_the_run_incomplete_and_the_rest_scored(self):
        self.have_baseline({"scripts/old.py": 3.9})
        tools = FakeTools(
            changed=["scripts/old.py", "scripts/broken.py", "scripts/silent.py"], status=2,
            review=[scored("scripts/old.py", 4.4),
                    unreadable("scripts/broken.py", f"Error reading file {self.root}/scripts/broken.py (No such file)\nat x")])
        code, lines = self.check(tools=tools)
        self.assertEqual(code, 0)
        self.assertIn(f"{MARK.missing} scripts/broken.py: Error reading file scripts/broken.py (No such file)", lines)
        self.assertIn(f"{MARK.missing} scripts/silent.py: cs returned no result for this file", lines)
        self.assertIn(f"{MARK.ok} scripts/old.py: 4.4, up from its baseline 3.9", lines)
        self.assertTrue(lines[-1].startswith(f"{MARK.warn} code health incomplete: 1 of 3 file(s) reviewed"), lines)
        self.assertEqual(sorted(self.report()["not_reviewed"]), ["scripts/broken.py", "scripts/silent.py"])
        code, lines = self.check("--enforce", tools=tools)
        self.assertEqual(code, 1)
        self.assertTrue(lines[-1].startswith(f"{MARK.missing} code health incomplete: "), lines)

    def test_a_long_reason_from_cs_is_cut_to_one_short_line(self):
        tools = FakeTools(changed=["scripts/data.py"], status=2,
                          review=[unreadable("scripts/data.py", "Unsupported file-type! " + '".kt", ' * 80)])
        _, lines = self.check(tools=tools)
        self.assertIn(f"{MARK.missing} scripts/data.py: " + ("Unsupported file-type! " + '".kt", ' * 80)[:200], lines)


if __name__ == "__main__":
    unittest.main()
