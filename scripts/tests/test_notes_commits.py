#!/usr/bin/env python3
"""Unit tests for scripts/lib/notes/commits.py."""
from __future__ import annotations

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
from lib.notes import commits  # noqa: E402

REPOSITORY = "owner/repo"


def git(*args, cwd):
    subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True, text=True)


def commit(cwd, message, name="file.txt"):
    (Path(cwd) / name).write_text(message, encoding="utf-8")
    git("add", "-A", cwd=cwd)
    git("commit", "-m", message, cwd=cwd)


class ClassifyTests(unittest.TestCase):
    def test_feature_carries_its_scope(self):
        change = commits.classify("abc1234", "feat(panel): add a filter rail")
        self.assertEqual(change.group, "features")
        self.assertEqual(change.scope, "panel")
        self.assertEqual(change.subject, "Add a filter rail")

    def test_fix_and_performance_reach_their_sections(self):
        self.assertEqual(commits.classify("a", "fix(scene): stop a crash").group, "fixes")
        self.assertEqual(commits.classify("b", "perf(renderer): skip a pass").group, "performance")

    def test_documentation_and_tooling_are_internal(self):
        for subject in ("docs: record a run", "test(panel): settle first", "chore(xcode): regenerate", "ci: cache cargo",
                        "refactor(media): remove an unused provider"):
            self.assertEqual(commits.classify("a", subject).group, "internal", subject)

    def test_unconventional_subject_is_listed_not_dropped(self):
        change = commits.classify("abc1234", "Revert the album-cover rejection")
        self.assertEqual(change.group, "other")
        self.assertEqual(change.scope, "")
        self.assertEqual(change.subject, "Revert the album-cover rejection")

    def test_bang_marks_a_breaking_change(self):
        self.assertEqual(commits.classify("a", "feat(bridge)!: drop the old call").group, "breaking")

    def test_breaking_change_trailer_outranks_the_type(self):
        change = commits.classify("a", "fix(bridge): rename a field", "BREAKING CHANGE: callers must update")
        self.assertEqual(change.group, "breaking")

    def test_the_bump_commit_is_not_part_of_the_release(self):
        self.assertIsNone(commits.classify("a", "chore: bump version to 1.2.3"))

    def test_closing_keywords_name_the_issues_a_commit_closes(self):
        change = commits.classify("a", "fix(panel): keep long names (#86)",
                                        "Fixes #76\nCLOSES #12, resolves: #76\nSee #3; fixed owner/other#9; prefix#4")
        self.assertEqual(change.closes, (12, 76))
        self.assertEqual(commits.classify("a", "fix(scene): stop a crash").closes, ())
        for keyword in ("close", "closed", "fix", "fixed", "resolve", "Resolved"):
            self.assertEqual(commits.closing_refs(f"{keyword} #5"), (5,), keyword)

    def test_a_paragraph_subject_is_cut_at_a_word_boundary(self):
        subject = "fix(media): " + "word " * 60
        change = commits.classify("a", subject)
        self.assertLessEqual(len(change.subject), commits.SUBJECT_LIMIT + 1)
        self.assertTrue(change.subject.endswith("…"))
        self.assertNotIn("  ", change.subject)


class TaggedRepository:
    """A throwaway repository in `self.root`: v0.1.0, v0.2.0 and one commit after them."""

    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name)
        self.addCleanup(self.directory.cleanup)
        git("init", "-q", "-b", "main", cwd=self.root)
        git("config", "user.email", "test@example.com", cwd=self.root)
        git("config", "user.name", "Test", cwd=self.root)
        git("config", "commit.gpgsign", "false", cwd=self.root)
        commit(self.root, "feat(panel): first feature")
        git("tag", "v0.1.0", cwd=self.root)
        commit(self.root, "fix(scene): second fix")
        git("tag", "v0.2.0", cwd=self.root)
        commit(self.root, "feat(media): third feature")


class RepositoryRangeTests(TaggedRepository, unittest.TestCase):
    """The parts that only a real history can answer."""

    def test_tags_sort_by_version_not_by_string(self):
        git("tag", "v0.10.0", cwd=self.root)
        self.assertEqual(commits.version_tags(self.root)[-1], "v0.10.0")

    def test_previous_tag_is_the_newest_version_below_the_target(self):
        self.assertEqual(commits.previous_tag("0.3.0", "HEAD", self.root), "v0.2.0")

    def test_previous_tag_skips_a_gap_in_the_numbering(self):
        self.assertEqual(commits.previous_tag("0.9.0", "HEAD", self.root), "v0.2.0")

    def test_the_first_release_has_no_previous_tag(self):
        self.assertIsNone(commits.previous_tag("0.1.0", "v0.1.0", self.root))

    def test_a_range_carries_only_its_own_commits(self):
        collected = commits.changes("v0.1.0", "v0.2.0", self.root)
        self.assertEqual([change.subject for change in collected], ["Second fix"])

    def test_the_bump_commit_leaves_the_range_empty(self):
        commit(self.root, "chore: bump version to 0.3.0")
        collected = commits.changes("v0.2.0", "HEAD", self.root)
        self.assertEqual([change.subject for change in collected], ["Third feature"])


if __name__ == "__main__":
    unittest.main()
