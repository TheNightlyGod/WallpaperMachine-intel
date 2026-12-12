#!/usr/bin/env python3
"""Unit tests for scripts/lib/notes/changelog.py."""
from __future__ import annotations

import sys
import tempfile
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
from lib.notes import changelog, commits, versions  # noqa: E402
from test_notes_commits import REPOSITORY  # noqa: E402


class ChangelogTests(unittest.TestCase):
    def section(self, version, body="### Fixed\n\n- Something\n"):
        return commits.Release(version).section("2026-01-01", body)

    def test_newest_version_lands_first(self):
        text = changelog.Changelog.parse(changelog.CHANGELOG_PREAMBLE).with_section(
            "0.5.0", self.section("0.5.0")).text()
        text = changelog.Changelog.parse(text).with_section("0.6.0", self.section("0.6.0")).text()
        self.assertLess(text.index("## [0.6.0]"), text.index("## [0.5.0]"))

    def test_an_older_version_lands_below_a_newer_one(self):
        text = changelog.Changelog.parse(changelog.CHANGELOG_PREAMBLE).with_section(
            "0.6.0", self.section("0.6.0")).text()
        text = changelog.Changelog.parse(text).with_section("0.5.0", self.section("0.5.0")).text()
        self.assertLess(text.index("## [0.6.0]"), text.index("## [0.5.0]"))

    def test_the_heading_links_the_comparison_and_dates_the_version(self):
        self.assertEqual(commits.Release("1.6.2", "v1.6.1", repo=REPOSITORY).heading("2026-10-24"),
                         "## [1.6.2](https://github.com/owner/repo/compare/v1.6.1...v1.6.2) (2026-10-24)")
        self.assertEqual(commits.Release("v1.6.2").heading("2026-10-24"),
                         "## [1.6.2](https://github.com/WallpaperMachine/WallpaperMachine/commits/v1.6.2) (2026-10-24)")
        text = changelog.Changelog.parse(changelog.CHANGELOG_PREAMBLE).with_section("1.6.2", commits.Release(
            "1.6.2", "v1.6.1", repo=REPOSITORY).section("2026-10-24", "### Fixed\n\n- Something\n")).text()
        self.assertEqual(changelog.Changelog.parse(text).compare_link("1.6.2"),
                         "https://github.com/owner/repo/compare/v1.6.1...v1.6.2")
        self.assertIsNone(changelog.Changelog.parse("## 1.6.1 — 2026-10-24\n\n- Old\n").compare_link("1.6.1"))

    def test_both_heading_forms_name_their_version(self):
        for line, version in (
            ("## [1.6.2](https://github.com/owner/repo/compare/v1.6.1...v1.6.2) (2026-10-24)", (1, 6, 2)),
            ("## [0.1.0](https://github.com/owner/repo/commits/v0.1.0) (2026-09-15)", (0, 1, 0)),
            ("## 1.6.1 — 2026-10-24", (1, 6, 1)),
            ("## [1.6.2](https://example.com/x) (2026-10-24) trailing", None),
            ("## [1.6.2] (2026-10-24)", None),
            ("## [1.6.2](https://example.com/x with space) (2026-10-24)", None),
            ("## [1.6.2-beta](https://example.com/x) (2026-10-24)", None),
            ("## [Unreleased](https://example.com/x)", None),
        ):
            with self.subTest(line=line):
                self.assertEqual(changelog.bundled_heading_version(line), version)

    def test_rerunning_replaces_rather_than_duplicates(self):
        text = changelog.Changelog.parse(changelog.CHANGELOG_PREAMBLE).with_section(
            "0.6.0", self.section("0.6.0")).text()
        text = changelog.Changelog.parse(text).with_section(
            "0.6.0", self.section("0.6.0", "### New\n\n- Rewritten\n")).text()
        self.assertEqual(text.count("## [0.6.0]"), 1)
        self.assertIn("Rewritten", text)
        self.assertNotIn("Something", text)

    def test_the_preamble_survives(self):
        text = changelog.Changelog.parse(changelog.CHANGELOG_PREAMBLE).with_section(
            "0.6.0", self.section("0.6.0")).text()
        self.assertTrue(text.startswith("# Changelog"))

    def test_a_recorded_section_is_read_back_without_its_heading(self):
        text = changelog.Changelog.parse(changelog.CHANGELOG_PREAMBLE).with_section(
            "0.5.0", self.section("0.5.0")).text()
        text = changelog.Changelog.parse(text).with_section(
            "0.6.0", self.section("0.6.0", "### New\n\n- Recorded\n")).text()
        self.assertEqual(changelog.recorded_notes(text, "v0.6.0"), "### New\n\n- Recorded\n")
        self.assertEqual(changelog.recorded_notes(text, "0.5.0"), "### Fixed\n\n- Something\n")

    def test_a_version_without_a_section_has_no_recorded_notes(self):
        text = changelog.Changelog.parse(changelog.CHANGELOG_PREAMBLE).with_section(
            "0.5.0", self.section("0.5.0")).text()
        self.assertIsNone(changelog.recorded_notes(text, "0.6.0"))

    def test_an_older_heading_is_still_read_and_replaced_by_the_new_form(self):
        text = changelog.CHANGELOG_PREAMBLE + "## 0.5.0 — 2026-01-01\n\n### Fixed\n\n- Old\n"
        self.assertEqual(changelog.recorded_notes(text, "0.5.0"), "### Fixed\n\n- Old\n")
        text = changelog.Changelog.parse(text).with_section("0.5.0", self.section("0.5.0", "### Fixed\n\n- New\n")).text()
        self.assertNotIn("## 0.5.0 —", text)
        self.assertEqual(text.count("## [0.5.0]"), 1)


LEGACY_RECORDED = """\
### English

Layers stay in place.

#### Fixed

- Layers stay in place

### 简体中文

图层保持原位。

#### 修复

- 图层保持原位

**Full changelog**: https://github.com/owner/repo/compare/v0.1.0...v0.2.0
"""


TRILINGUAL_RECORDED = """\
### English

Layers stay in place.

#### Bug Fixes

- Layers stay in place (closes [#41](https://github.com/owner/repo/issues/41)) ([abcdef1](https://github.com/owner/repo/commit/abcdef1234))

### 简体中文

图层保持原位。

#### 问题修复

- 图层保持原位 (closes [#41](https://github.com/owner/repo/issues/41)) ([abcdef1](https://github.com/owner/repo/commit/abcdef1234))

### 한국어

레이어가 제자리에 유지됨.

#### 버그 수정

- 레이어가 제자리에 유지됨 (closes [#41](https://github.com/owner/repo/issues/41)) ([abcdef1](https://github.com/owner/repo/commit/abcdef1234))
"""


class OneSectionChangelog:
    """`changelog(body, version, previous)`: a changelog holding one section, as text."""

    def changelog(self, body, version="0.2.0", previous=None):
        return changelog.Changelog.parse(changelog.CHANGELOG_PREAMBLE).with_section(
            version, commits.Release(version, previous, repo=REPOSITORY).section("2026-01-01", body)).text()


class PublishTests(OneSectionChangelog, unittest.TestCase):
    def test_korean_boundary_validates_the_section_version(self):
        for version in ("0.2.0", "1.5.6"):
            with self.subTest(version=version):
                text = self.changelog(LEGACY_RECORDED, version)
                self.assertEqual(changelog.Changelog.parse(text).require_bundled().text(), text)
        for version in ("1.5.7", "1.5.8", "1.6.0", "2.0.0"):
            with self.subTest(version=version), self.assertRaisesRegex(versions.NotesError, "Korean"):
                changelog.Changelog.parse(self.changelog(LEGACY_RECORDED, version)).require_bundled()
        for version in ("1.5.6", "1.5.7", "1.6.0"):
            with self.subTest(version=version):
                text = self.changelog(TRILINGUAL_RECORDED, version)
                self.assertEqual(changelog.Changelog.parse(text).require_bundled().text(), text)

    def test_trilingual_notes_reject_invalid_language_blocks(self):
        blocks = changelog.language_blocks(TRILINGUAL_RECORDED)
        malformed = (
            TRILINGUAL_RECORDED + "\n### 한국어\n\n중복됨\n",
            TRILINGUAL_RECORDED + "\n### Japanese\n\n翻訳\n",
            TRILINGUAL_RECORDED + "\n###Unknown\n",
            TRILINGUAL_RECORDED + "\n###\n",
            TRILINGUAL_RECORDED + "\n### \n",
            "### English" + blocks["english"] + "### 한국어" + blocks["korean"] + "### 简体中文" + blocks["chinese"],
            TRILINGUAL_RECORDED.replace("### 한국어", "### 수정됨"),
            TRILINGUAL_RECORDED.replace("레이어가 제자리에 유지됨.", "").replace("- 레이어가 제자리에 유지됨", ""),
            TRILINGUAL_RECORDED.replace("### 한국어" + blocks["korean"],
                                         "### 한국어\n\n![배경화면](Resources/ReleaseBanners/1.5.7.ko.jpg)\n"),
            TRILINGUAL_RECORDED.replace("- 레이어가 제자리에 유지됨", ""),
            TRILINGUAL_RECORDED.replace("레이어가 제자리에 유지됨", "Layers stay in place"),
        )
        for body in malformed:
            with self.subTest(body=body), self.assertRaises(versions.NotesError):
                changelog.require_localized_notes(body, "1.5.7")

    def test_localized_notes_carry_the_language_blocks_their_version_needs(self):
        bilingual = "### English\n\n- Layers stay in place\n\n### 简体中文\n\n- 图层保持原位\n"
        trilingual = bilingual + "\n### 한국어\n\n- 레이어가 제자리에 유지됨\n"
        self.assertEqual(list(changelog.localized_blocks(bilingual, "1.5.6")), ["english", "chinese"])
        self.assertEqual(list(changelog.localized_blocks(trilingual, "1.5.6")), ["english", "chinese", "korean"])
        self.assertEqual(list(changelog.localized_blocks(trilingual, "1.5.7")), ["english", "chinese", "korean"])
        with self.assertRaisesRegex(versions.NotesError, r"^Release notes for 1\.5\.7 are missing Korean"):
            changelog.localized_blocks(bilingual, "1.5.7")
        with self.assertRaisesRegex(versions.NotesError, r"^Release notes must be ### English then"):
            changelog.localized_blocks("### 简体中文\n\n- 图层保持原位\n\n### English\n\n- Layers stay in place\n", "1.5.6")

    def test_headings_and_links_cannot_stand_in_for_translated_notes(self):
        for body in (
            "### English\n#### Fixed\n### 简体中文\n#### 修复\n",
            "### English\n- Fixed a crash\n### 简体中文\n#### 修复\n**Full changelog**: https://example.com\n",
            "### English\n- Fixed a crash\n- Added a filter\n### 简体中文\n- 修复崩溃\n",
        ):
            with self.subTest(body=body), self.assertRaises(versions.NotesError):
                changelog.require_localized_notes(body, "0.2.0")

    def test_a_banner_names_its_own_version(self):
        def with_banner(english, chinese):
            return self.changelog(LEGACY_RECORDED
                                  .replace("### English\n", f"### English\n\n![WallpaperMachine]({english})\n")
                                  .replace("### 简体中文\n", f"### 简体中文\n\n![WallpaperMachine]({chinese})\n"))
        stolen = with_banner("Resources/ReleaseBanners/0.2.0.jpg", "Resources/ReleaseBanners/0.1.0.zh-Hans.jpg")
        with self.assertRaisesRegex(versions.NotesError, "banner of 0.2.0"):
            changelog.Changelog.parse(stolen).require_bundled()
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        root = Path(directory.name)
        banners = root / changelog.BANNERS
        banners.mkdir(parents=True)
        (banners / "0.2.0.png").write_bytes(b"png")
        (banners / "0.2.0.zh-Hans.jpg").write_bytes(b"jpeg")
        changelog.Changelog.parse(with_banner(
            "Resources/ReleaseBanners/0.2.0.png", "Resources/ReleaseBanners/0.2.0.zh-Hans.jpg")).require_bundled(root=root)

    def test_a_banner_cannot_stand_in_for_a_translation(self):
        with self.assertRaises(versions.NotesError):
            changelog.require_localized_notes(
                "### English\n\n- Fixed a crash\n\n### 简体中文\n\n![壁纸](Resources/ReleaseBanners/0.2.0.zh-Hans.jpg)\n", "0.2.0")

    def test_the_first_section_the_app_cannot_read_is_the_one_reported(self):
        listed = "## 0.3.0 — 2026-02-01\n\n### Fixed\n\n- Something\n\n"
        unreleased = "## Unreleased\n\n" + LEGACY_RECORDED + "\n"
        for text, needle in ((listed + unreleased, "must be ### English"), (unreleased + listed, "Unreleased")):
            with self.subTest(needle=needle), self.assertRaisesRegex(versions.NotesError, needle):
                changelog.Changelog.parse(text).require_bundled()

    def test_a_heading_inside_an_inserted_section_is_refused_like_any_other(self):
        entry = commits.Release("0.2.0").section("2026-01-01", LEGACY_RECORDED + "\n## Also see\n\n" + LEGACY_RECORDED)
        with self.assertRaisesRegex(versions.NotesError, "Also see"):
            changelog.Changelog.parse(changelog.CHANGELOG_PREAMBLE).with_section("0.2.0", entry).require_bundled()


if __name__ == "__main__":
    unittest.main()
