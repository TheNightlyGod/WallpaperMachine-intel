#!/usr/bin/env python3
"""Unit tests for scripts/release_notes.py."""
from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
from lib.notes import changelog, commits, contributors, model, versions  # noqa: E402
from test_notes_changelog import LEGACY_RECORDED, OneSectionChangelog, TRILINGUAL_RECORDED  # noqa: E402
from test_notes_commits import REPOSITORY, TaggedRepository, commit, git  # noqa: E402
from test_notes_contributors import GitHubCommits, GitHubLoopback, authored  # noqa: E402
from test_notes_model import COMMITS, FIX_SHA, KEY, WAKE, model_reply, translations, trilingual  # noqa: E402
SPEC = importlib.util.spec_from_file_location("release_notes", SCRIPTS / "release_notes.py")
release_notes = importlib.util.module_from_spec(SPEC)
assert SPEC.loader is not None
SPEC.loader.exec_module(release_notes)


def head(cwd, revision="HEAD"):
    """The full hash of `revision`."""
    return commits.git("rev-parse", revision, cwd=cwd).strip()


def suffix(sha, *issues, repo=REPOSITORY):
    """The links a bullet ends with for one commit closing `issues`."""
    links = ", ".join(f"closes [#{number}](https://github.com/{repo}/issues/{number})" for number in issues)
    closes = f" ({links})" if issues else ""
    return f"{closes} ([{sha[:7]}](https://github.com/{repo}/commit/{sha}))"


class History:
    """A throwaway repository. Its commits take their identity from the environment of the
    git calls that make them, so no configuration is written anywhere, and those calls
    inherit nothing that could point git at another repository."""

    # The day every commit is dated, so a date read from the history is never today's.
    DAY = "2026-03-01"
    ENVIRONMENT = {
        "GIT_AUTHOR_NAME": "Test",
        "GIT_AUTHOR_EMAIL": "test@example.com",
        "GIT_AUTHOR_DATE": f"{DAY}T12:00:00+00:00",
        "GIT_COMMITTER_NAME": "Test",
        "GIT_COMMITTER_EMAIL": "test@example.com",
        "GIT_COMMITTER_DATE": f"{DAY}T12:00:00+00:00",
        "GIT_CONFIG_GLOBAL": os.devnull,
        "GIT_CONFIG_NOSYSTEM": "1",
    }

    def __init__(self, root):
        self.root = Path(root)
        self.git("init", "-q", "-b", "main")

    def git(self, *args, lines=None):
        """The output of one git command in the repository; `lines` is its standard input."""
        result = subprocess.run(["git", *args], cwd=self.root, env={"PATH": os.environ["PATH"], **self.ENVIRONMENT},
                                input=lines, check=True, capture_output=True, text=True)
        return result.stdout.strip()

    def commit(self, message):
        """An empty commit carrying `message`; its full hash."""
        self.git("commit", "-q", "--allow-empty", "-m", message)
        return self.git("rev-parse", "HEAD")


class RenderTests(unittest.TestCase):
    def setUp(self):
        self.changes = [
            commits.Change("features", "panel", "Add a filter rail", "aaa1111"),
            commits.Change("fixes", "scene", "Stop a crash", "bbb2222"),
            commits.Change("internal", "", "Record a run", "ccc3333"),
            commits.Change("internal", "", "Record another run", "ddd4444"),
        ]

    def test_sections_are_ordered_and_linked(self):
        body = release_notes.render(commits.Release("0.6.0", "v0.5.0", repo=REPOSITORY), self.changes)
        self.assertTrue(body.startswith("### English\n\n#### Features\n\n"))
        self.assertLess(body.index("#### Features"), body.index("#### Bug Fixes"))
        self.assertIn("- **panel** — Add a filter rail ([aaa1111](https://github.com/owner/repo/commit/aaa1111))", body)
        self.assertNotIn("Full changelog", body, "The section heading carries the compare link")
        entry = commits.Release("0.6.0", "v0.5.0", repo=REPOSITORY).section("2026-01-01", body)
        self.assertTrue(entry.startswith(
            "## [0.6.0](https://github.com/owner/repo/compare/v0.5.0...v0.6.0) (2026-01-01)\n\n### English\n"))

    def test_a_bullet_links_the_issues_and_every_commit_behind_it(self):
        full = "f" * 40
        changes = [
            commits.Change("fixes", "panel", "Keep long names", full, (76,)),
            commits.Change("fixes", "panel", "keep long names", "e" * 40, (12, 76)),
            commits.Change("performance", "", "Skip a pass", "d" * 40),
        ]
        body = release_notes.render(commits.Release("0.6.0", "v0.5.0", repo=REPOSITORY), changes)
        self.assertIn(
            "- **panel** — Keep long names (closes [#12](https://github.com/owner/repo/issues/12), "
            "closes [#76](https://github.com/owner/repo/issues/76)) "
            f"([fffffff](https://github.com/owner/repo/commit/{full}), "
            f"[eeeeeee](https://github.com/owner/repo/commit/{'e' * 40}))\n", body)
        self.assertIn("#### Performance Improvements\n\n- Skip a pass ([ddddddd]", body)

    def test_internal_work_is_counted_not_listed(self):
        body = release_notes.render(commits.Release("0.6.0", "v0.5.0", repo=REPOSITORY), self.changes)
        self.assertIn("Plus 2 documentation, test and tooling commits.", body)
        self.assertNotIn("Record a run", body)

    def test_repeated_wording_collapses(self):
        twice = self.changes + [commits.Change("fixes", "scene", "stop a crash", "eee5555")]
        self.assertEqual(release_notes.render(commits.Release("0.6.0", "v0.5.0", repo=REPOSITORY), twice).count("Stop a crash"), 1)

    def test_a_release_with_only_internal_work_says_so(self):
        body = release_notes.render(commits.Release("0.6.0", "v0.5.0", repo=REPOSITORY), self.changes[2:])
        self.assertIn("No user-visible changes since `v0.5.0`.", body)

    def test_a_first_release_links_the_commit_list(self):
        body = release_notes.render(commits.Release("0.1.0", None, repo=REPOSITORY), self.changes)
        self.assertEqual(commits.Release("0.1.0", None, repo=REPOSITORY).heading("2026-01-01"),
                         "## [0.1.0](https://github.com/owner/repo/commits/v0.1.0) (2026-01-01)")
        self.assertNotIn("Full changelog", body)

    def test_the_install_footer_names_the_image_the_updater_selects(self):
        footer = release_notes.install_footer("0.6.0", "26.0")
        self.assertLess(footer.index(changelog.NOTES_END), footer.index("### Install"))
        expected_dmg = release_notes.dmg.image_name("0.6.0")
        self.assertIn(f"`{expected_dmg}`", footer)
        self.assertIn(f"shasum -a 256 -c {expected_dmg}.sha256", footer)
        self.assertIn("macOS 26.0 or later", footer)


class ChangelogTests(unittest.TestCase):

    def test_the_committed_changelog_is_valid_history(self):
        text = release_notes.CHANGELOG.read_text(encoding="utf-8")
        self.assertEqual(changelog.Changelog.parse(text).require_bundled().text(), text)
        self.assertTrue(text.startswith(changelog.CHANGELOG_PREAMBLE))
        for line in text.splitlines():
            if line.startswith("## "):
                self.assertRegex(line, changelog.LINKED_HEADING.pattern.replace("^", "^## ", 1))

    def test_a_changelog_is_read_into_its_sections_and_back_byte_for_byte(self):
        text = "# Changelog\n\n## [0.2.0](https://example.com/c) (2026-01-01)\n\n- a\n## Unreleased\n\n- b"
        self.assertEqual([section.version for section in changelog.Changelog.parse(text).sections], [(0, 2, 0), None])
        for written in (text, "", "# Changelog\n", "## 0.1.0 — 2026-01-01",
                        release_notes.CHANGELOG.read_text(encoding="utf-8")):
            with self.subTest(written=written[:40]):
                self.assertEqual(changelog.Changelog.parse(written).text(), written)

    def test_putting_a_recorded_section_back_leaves_the_committed_changelog_as_it_is(self):
        text = release_notes.CHANGELOG.read_text(encoding="utf-8")
        for entry in re.split(r"^(?=## )", text, flags=re.MULTILINE)[1:]:
            number = re.match(r"## \[([\d.]+)\]", entry).group(1)
            with self.subTest(version=number):
                self.assertTrue(changelog.Changelog.parse(text).with_section(number, entry).text() == text,
                                "The changelog came back with different bytes")

    def test_a_rebuild_over_its_own_versions_leaves_the_committed_changelog_as_it_is(self):
        text = release_notes.CHANGELOG.read_text(encoding="utf-8")
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        history = History(directory.name)
        only = history.commit("feat: everything")
        history.git("update-ref", "--stdin", lines="".join(
            f"create refs/tags/v{number} {only}\n" for number in re.findall(r"^## \[([\d.]+)\]", text, re.MULTILINE)))
        self.assertTrue(release_notes.rebuild_changelog(REPOSITORY, history.root, text) == text,
                        "The changelog came back with different bytes")


class Transport:
    """Stands in for the gateway: records each request and answers with `lines`."""

    def __init__(self, lines):
        self.lines = lines
        self.requests = []

    def __call__(self, url, key, payload):
        self.requests.append((url, key, payload))
        return iter(self.lines)


LAYERS = translations("Layers stay in place", "图层保持原位", "레이어가 제자리에 유지됨")


class ModelReplyTests(unittest.TestCase):
    def notes(self, reply):
        return release_notes.render_model_notes(
            model.parse_notes(model.streamed_text(reply), COMMITS),
            commits.Release("0.6.0", "v0.5.0", repo=REPOSITORY))

    def test_all_languages_keep_the_same_changes_in_order(self):
        body = self.notes(model_reply(trilingual(
            summary=translations("Music wallpapers work again.", "音乐壁纸恢复正常。", "음악 배경화면이 다시 작동함."),
            fixed=[translations("Album covers show again.", "专辑封面重新显示", "앨범 표지가 다시 표시됨")],
            new=[translations("- Choose how many downloads run at once", "可以选择同时进行的下载数量", "동시 다운로드 수를 선택할 수 있음")],
            breaking=[translations("Old presets are no longer read", "不再读取旧的预设", "이전 사전 설정을 더 이상 읽지 않음")],
        )))
        blocks = changelog.language_blocks(body)
        english, chinese, korean = (blocks[code] for code in ("english", "chinese", "korean"))
        links = suffix(FIX_SHA, 3, 12)
        self.assertTrue(body.startswith("### English\n\nMusic wallpapers work again\n"))
        self.assertLess(english.index("#### Breaking Changes"), english.index("#### Features"))
        self.assertLess(english.index("#### Features"), english.index("#### Bug Fixes"))
        self.assertNotIn("#### Improvements", body)
        self.assertIn(f"- Choose how many downloads run at once{links}\n", english)
        self.assertIn(f"- Album covers show again{links}\n", english)
        self.assertLess(chinese.index("#### 不兼容变更"), chinese.index("#### 新功能"))
        self.assertLess(chinese.index("#### 新功能"), chinese.index("#### 问题修复"))
        self.assertIn(f"- 可以选择同时进行的下载数量{links}\n", chinese)
        self.assertIn(f"- 专辑封面重新显示{links}\n", chinese)
        self.assertLess(korean.index("#### 호환되지 않는 변경 사항"), korean.index("#### 새로운 기능"))
        self.assertLess(korean.index("#### 새로운 기능"), korean.index("#### 버그 수정"))
        self.assertIn(f"- 앨범 표지가 다시 표시됨{links}\n", korean)
        self.assertLess(body.index("### 简体中文"), body.index("### 한국어"))
        self.assertNotIn("Full changelog", body, "The section heading carries the compare link")
        changelog.require_localized_notes(body, "0.6.0")

    def test_a_bullet_links_every_commit_it_names(self):
        body = self.notes(model_reply(trilingual(commits=("A1B2C9", "a1b2c3d4", "a1b2c3d"), fixed=[WAKE])))
        links = (" (closes [#3](https://github.com/owner/repo/issues/3), closes [#12](https://github.com/owner/repo/issues/12))"
                 f" ([a1b2c99](https://github.com/owner/repo/commit/{COMMITS[1].sha}),"
                 f" [a1b2c3d](https://github.com/owner/repo/commit/{FIX_SHA}))")
        for text in WAKE.values():
            self.assertIn(f"- {text}{links}\n", body)
        docs = self.notes(model_reply(trilingual(commits=("c0ffee1",), fixed=[WAKE])))
        self.assertIn(f"- A crash on wake ([c0ffee1](https://github.com/owner/repo/commit/{COMMITS[2].sha}))\n", docs)

    def test_every_bullet_must_name_commits_of_the_release(self):
        for commits in ([], "a1b2c3d", None, {"sha": "a1b2c3d"}, [7], ["zzzzzzz"], ["a1b"], ["deadbee"],
                        ["a1b2c3d", "ffff"]):
            reply = trilingual(fixed=[dict(WAKE, commits=commits)])
            with self.subTest(commits=commits), self.assertRaisesRegex(versions.NotesError, "commits"):
                self.notes(model_reply(reply))
        for section in ("highlights", "breaking", "new", "improved", "fixed"):
            with self.subTest(section=section), self.assertRaisesRegex(versions.NotesError, "more than one commit"):
                self.notes(model_reply(trilingual(commits=("a1b2c",), **{section: [WAKE]})))
        data = json.loads(trilingual(fixed=[WAKE]))
        del data["fixed"][0]["commits"]
        with self.assertRaisesRegex(versions.NotesError, "commits"):
            self.notes(model_reply(json.dumps(data)))
        with self.assertRaises(versions.NotesError):
            self.notes(model_reply(trilingual(summary=dict(WAKE, commits=["a1b2c3d"]))))

    def test_highlights_lead_all_languages(self):
        body = self.notes(model_reply(trilingual(
            highlights=[translations("A rebuilt control panel", "全新的控制面板", "새롭게 설계된 제어 패널")],
            new=[translations("Choose how many downloads run at once", "可以选择同时进行的下载数量", "동시 다운로드 수를 선택할 수 있음")],
            improved=[translations("Faster searches", "搜索更快", "더 빠른 검색")],
        )))
        blocks = changelog.language_blocks(body)
        english, chinese, korean = (blocks[code] for code in ("english", "chinese", "korean"))
        links = suffix(FIX_SHA, 3, 12)
        self.assertLess(english.index(f"#### Highlights\n\n- A rebuilt control panel{links}\n"), english.index("#### Features"))
        self.assertLess(english.index("#### Features"), english.index("#### Improvements"))
        self.assertLess(chinese.index(f"#### 亮点\n\n- 全新的控制面板{links}\n"), chinese.index("#### 新功能"))
        self.assertLess(chinese.index("#### 新功能"), chinese.index("#### 改进"))
        self.assertLess(korean.index(f"#### 주요 변경 사항\n\n- 새롭게 설계된 제어 패널{links}\n"), korean.index("#### 새로운 기능"))
        self.assertLess(korean.index("#### 새로운 기능"), korean.index("#### 개선 사항"))
        changelog.require_localized_notes(body, "0.6.0")

    def test_a_reply_in_a_code_fence_is_still_read(self):
        body = self.notes(model_reply("```json\n" + trilingual(fixed=[WAKE]) + "\n```"))
        self.assertIn(f"### English\n\n#### Bug Fixes\n\n- A crash on wake{suffix(FIX_SHA, 3, 12)}\n", body)
        self.assertIn(f"### 简体中文\n\n#### 问题修复\n\n- 唤醒时不再崩溃{suffix(FIX_SHA, 3, 12)}\n", body)

    def test_notes_with_nothing_in_them_say_so_in_all_languages(self):
        body = self.notes(model_reply(trilingual(fixed=[translations(" ", " ", " ")])))
        self.assertIn("### English\n\nNo user-visible changes since `v0.5.0`.", body)
        self.assertIn("### 简体中文\n\n自 `v0.5.0` 以来没有用户能察觉的变化。", body)
        self.assertIn("### 한국어\n\n`v0.5.0` 이후 사용자에게 표시되는 변경 사항이 없습니다.", body)
        self.assertNotIn("](https://", body)

    def test_empty_notes_without_a_previous_tag_are_translated(self):
        body = release_notes.render_model_notes(model.empty_notes(), commits.Release("1.5.7"))
        self.assertIn("### English\n\nNo user-visible changes in this history.", body)
        self.assertIn("### 简体中文\n\n这段历史里没有用户能察觉的变化。", body)
        self.assertIn("### 한국어\n\n이 기록에는 사용자에게 표시되는 변경 사항이 없습니다.", body)
        changelog.require_localized_notes(body, "1.5.7")

    def test_empty_notes_are_one_sentence_in_each_language_block(self):
        self.assertEqual(
            release_notes.render_model_notes(model.empty_notes(), commits.Release("1.5.7")),
            "### English\n\nNo user-visible changes in this history.\n\n"
            "### 简体中文\n\n这段历史里没有用户能察觉的变化。\n\n"
            "### 한국어\n\n이 기록에는 사용자에게 표시되는 변경 사항이 없습니다.\n")
        self.assertEqual(
            release_notes.render_model_notes(model.empty_notes(), commits.Release("1.5.7", "v1.5.6")),
            "### English\n\nNo user-visible changes since `v1.5.6`.\n\n"
            "### 简体中文\n\n自 `v1.5.6` 以来没有用户能察觉的变化。\n\n"
            "### 한국어\n\n`v1.5.6` 이후 사용자에게 표시되는 변경 사항이 없습니다.\n")

    def test_a_multi_line_entry_cannot_open_a_changelog_section(self):
        body = self.notes(model_reply(trilingual(
            summary=translations("## 9.9.9\nSurprise", "意外的摘要不会另起一节", "요약이 새 절을 열지 않음"),
            fixed=[translations("One\n## 9.9.9 heading", "一行里的标题不会另起一节", "제목이 새 절을 열지 않음")],
        )))
        self.assertEqual(len(changelog.Changelog.parse("# Changelog\n\n## 0.6.0 — day\n\n" + body).sections), 1)

    def test_the_release_notes_boundary_is_refused(self):
        with self.assertRaises(versions.NotesError):
            self.notes(model_reply(trilingual(fixed=[translations("Fixed <!-- release-notes-end --> early", "提前结束", "조기 종료")])))

    def test_a_missing_language_stops_the_run(self):
        for reply in (
            json.dumps({"summary": "Music wallpapers work again.", "fixed": ["Album covers show again."]}),
            trilingual(fixed=[{"english": "Album covers show again"}]),
            trilingual(summary=translations("Music wallpapers work again.", "", "음악 배경화면이 다시 작동함")),
            trilingual(fixed=[translations("Album covers show again.", "Album covers show again.", "앨범 표지가 다시 표시됨")]),
            trilingual(fixed=[translations("Album covers show again.", "OK", "앨범 표지가 다시 표시됨")]),
            trilingual(fixed=[translations("专辑封面", "专辑封面重新显示", "앨범 표지가 다시 표시됨")]),
        ):
            with self.assertRaises(versions.NotesError):
                self.notes(model_reply(reply))

    def test_korean_is_required_in_the_summary_and_every_bullet(self):
        for field in ("summary", "fixed"):
            for korean in (None, "", " ", "Layers stay in place", "图层保持原位", "Layer ga jejari", 7):
                item = dict(LAYERS, korean=korean)
                if korean is None:
                    del item["korean"]
                reply = trilingual(**{field: item if field == "summary" else [item]})
                with self.subTest(field=field, korean=korean), self.assertRaises(versions.NotesError):
                    self.notes(model_reply(reply))

    def test_copied_korean_is_rejected_even_when_the_source_contains_hangul(self):
        for source in ("english", "chinese"):
            item = dict(LAYERS)
            item[source] += " 다시"
            item["korean"] = item[source]
            with self.subTest(source=source), self.assertRaises(versions.NotesError):
                self.notes(model_reply(trilingual(fixed=[item])))

    def test_the_summary_must_be_a_trilingual_object(self):
        for summary in (None, "", {}, {"english": "", "chinese": ""}):
            with self.subTest(summary=summary), self.assertRaises(versions.NotesError):
                self.notes(model_reply(trilingual(summary=summary)))
        data = json.loads(trilingual())
        del data["summary"]
        with self.assertRaises(versions.NotesError):
            self.notes(model_reply(json.dumps(data)))

    def test_translation_objects_reject_unknown_fields_and_non_text_values(self):
        for field in ("summary", "fixed"):
            for item in (dict(LAYERS, japanese="翻訳"), dict(LAYERS, english=7), dict(LAYERS, chinese=[])):
                with self.subTest(field=field, item=item), self.assertRaises(versions.NotesError):
                    self.notes(model_reply(trilingual(**{field: item if field == "summary" else [item]})))

    def test_a_reply_that_is_not_json_stops_the_run(self):
        with self.assertRaises(versions.NotesError):
            self.notes(model_reply("### English\n\n- Something"))

    def test_unexpected_fields_stop_the_run(self):
        with self.assertRaises(versions.NotesError):
            self.notes(model_reply(json.dumps({"summary": translations("", "", ""), "security": [WAKE]})))


class ModelRangeTests(unittest.TestCase):
    """What the model is given and what the release page keeps, over a real history."""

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
        commit(self.root, "fix(scene): keep layers in place\n\nParallax no longer pushes the planet out of frame.\n\n"
                          "Fixes #41")
        self.fix = head(self.root)
        commit(self.root, "docs(testing): record a run\n\nInternal verification notes nobody should read.")
        commit(self.root, "chore: bump version to 0.2.0")
        self.bump = head(self.root)
        self.short = commits.git("log", "-1", "--format=%h", self.fix, cwd=self.root).strip()
        self.reply = Transport(model_reply(trilingual(commits=(self.short,), fixed=[LAYERS])))
        self.links = suffix(self.fix, 41)

    def write(self, previous="v0.1.0", environ=KEY):
        return release_notes.write_with_model(commits.Release("0.2.0", previous, "HEAD", REPOSITORY),
                                              release_notes.Sources(self.root, self.reply, environ))

    def test_the_model_reads_user_visible_bodies_and_writes_all_languages(self):
        body = self.write()
        self.assertIn(f"### English\n\n#### Bug Fixes\n\n- Layers stay in place{self.links}\n", body)
        self.assertIn(f"### 简体中文\n\n#### 问题修复\n\n- 图层保持原位{self.links}\n", body)
        self.assertIn(f"### 한국어\n\n#### 버그 수정\n\n- 레이어가 제자리에 유지됨{self.links}\n", body)
        url, key, payload = self.reply.requests[0]
        prompt = payload["messages"][0]["content"]
        self.assertEqual((url, key, payload["model"], payload["stream"]),
                         ("https://sub2api.moraxcheng.me/v1/messages", "test-key", model.MODEL, True))
        self.assertIn("2 commits since v0.1.0", prompt)
        self.assertIn(f"* {self.short} fix(scene): keep layers in place\n", prompt, "The model cites the hash it is shown")
        self.assertIn("Parallax no longer pushes the planet out of frame.", prompt)
        self.assertIn("docs(testing): record a run", prompt)
        self.assertNotIn("Internal verification notes", prompt)
        self.assertNotIn("bump version", prompt)

    def test_a_bullet_may_cite_only_commits_of_the_range(self):
        for cited in (self.bump[:7], head(self.root, "v0.1.0")[:7]):
            self.reply = Transport(model_reply(trilingual(commits=(cited,), fixed=[LAYERS])))
            with self.subTest(cited=cited), self.assertRaisesRegex(versions.NotesError, "matches no commit"):
                self.write()

    def test_only_a_feature_release_asks_for_highlights(self):
        self.write()
        self.assertIn("This is a feature release", self.reply.requests[0][2]["messages"][0]["content"])
        release_notes.write_with_model(commits.Release("0.1.1", "v0.1.0", "HEAD", REPOSITORY),
                                       release_notes.Sources(self.root, self.reply, KEY))
        self.assertIn("This is a patch release", self.reply.requests[1][2]["messages"][0]["content"])

    def test_a_patch_replacing_an_unpublished_feature_release_asks_for_highlights(self):
        # 0.2.0 was tagged but never published: 0.2.1's notes start at 0.1.0 and are the
        # first anyone reads of 0.2.
        release_notes.write_with_model(commits.Release("0.2.1", "v0.1.0", "HEAD", REPOSITORY),
                                       release_notes.Sources(self.root, self.reply, KEY))
        self.assertIn("This is a feature release", self.reply.requests[0][2]["messages"][0]["content"])

    def test_a_developer_note_is_printed_as_written_in_every_language(self):
        notes_dir = self.root / release_notes.DEVELOPER_NOTES
        notes_dir.mkdir(parents=True)
        (notes_dir / "0.2.0.md").write_text("Sorry about\nthis bug.\n\nWe will test more.\n", encoding="utf-8")
        (notes_dir / "0.2.0.zh-Hans.md").write_text("抱歉。\n\n我们会多测试。\n", encoding="utf-8")
        with self.assertRaisesRegex(versions.NotesError, "0.2.0.ko.md"):
            self.write()
        self.assertEqual(len(self.reply.requests), 0, "A broken note stops the run before the model is asked")
        (notes_dir / "0.2.0.ko.md").write_text("죄송합니다.\n\n더 많이 테스트하겠습니다.\n", encoding="utf-8")
        notes = self.write()
        self.assertIn("### English\n\n#### A note from the developer\n\nSorry about this bug.\n\nWe will test more.\n\n"
                      "#### Bug Fixes", notes)
        self.assertIn("### 简体中文\n\n#### 开发者的话\n\n抱歉。\n\n我们会多测试。\n\n#### 问题修复", notes)
        self.assertIn("### 한국어\n\n#### 개발자의 말\n\n죄송합니다.\n\n더 많이 테스트하겠습니다.\n\n#### 버그 수정", notes)
        self.assertNotIn("Sorry", self.reply.requests[-1][2]["messages"][0]["content"], "The model never sees the note")
        changelog.Changelog.parse(commits.Release("0.2.0").section("2026-01-01", notes)).require_bundled(root=self.root)
        page = release_notes.release_body(notes, commits.Release("0.2.0", repo=REPOSITORY)).split(changelog.NOTES_END)[0]
        self.assertIn("#### A note from the developer\n\nSorry about this bug.", page)
        self.assertNotIn("抱歉", page)

    def test_a_broken_developer_note_stops_the_run_before_github_is_asked(self):
        notes_dir = self.root / release_notes.DEVELOPER_NOTES
        notes_dir.mkdir(parents=True)
        (notes_dir / "0.2.0.md").write_text("Sorry about this bug.\n", encoding="utf-8")
        asked = []
        with self.assertRaisesRegex(versions.NotesError, "is missing"):
            release_notes.write_with_model(commits.Release("0.2.0", "v0.1.0", "HEAD", REPOSITORY),
                                           release_notes.Sources(self.root, self.reply, KEY, asked.append))
        self.assertEqual(asked, [], "Nobody is looked up for notes that cannot be written")

    def test_a_developer_note_is_plain_paragraphs(self):
        notes_dir = self.root / release_notes.DEVELOPER_NOTES
        notes_dir.mkdir(parents=True)
        (notes_dir / "0.2.0.zh-Hans.md").write_text("抱歉。\n", encoding="utf-8")
        (notes_dir / "0.2.0.ko.md").write_text("죄송합니다.\n", encoding="utf-8")
        for english in ("## 9.9.9\n", "- a list\n", "![x](y.png)\n", "Ends <!-- release-notes-end -->\n"):
            (notes_dir / "0.2.0.md").write_text("Sorry.\n\n" + english, encoding="utf-8")
            with self.subTest(english=english), self.assertRaisesRegex(versions.NotesError, "plain paragraphs"):
                self.write()
        (notes_dir / "0.2.0.md").write_text("抱歉。\n", encoding="utf-8")
        with self.assertRaisesRegex(versions.NotesError, "not english|repeat a language"):
            self.write()

    def test_the_additions_of_a_version_are_its_banners_and_its_developers_note(self):
        self.assertEqual(release_notes.Additions.read("0.2.0", self.root),
                         release_notes.Additions({"english": None, "chinese": None, "korean": None}, {}))
        banners = self.root / changelog.BANNERS
        banners.mkdir(parents=True)
        (banners / "0.2.0.jpg").write_bytes(b"jpeg")
        (banners / "0.2.0.ko.png").write_bytes(b"png")
        notes_dir = self.root / release_notes.DEVELOPER_NOTES
        notes_dir.mkdir(parents=True)
        for suffix, note in ((".md", "Sorry."), (".zh-Hans.md", "抱歉。"), (".ko.md", "죄송합니다.")):
            (notes_dir / f"0.2.0{suffix}").write_text(f"{note}\n", encoding="utf-8")
        additions = release_notes.Additions.read("v0.2.0", self.root)
        self.assertEqual(additions.banners, {
            "english": "![WallpaperMachine 0.2.0](Resources/ReleaseBanners/0.2.0.jpg)",
            "chinese": "![WallpaperMachine 0.2.0](Resources/ReleaseBanners/0.2.0.jpg)",
            "korean": "![WallpaperMachine 0.2.0](Resources/ReleaseBanners/0.2.0.ko.png)",
        })
        self.assertEqual(additions.developer, {"english": "Sorry.", "chinese": "抱歉。", "korean": "죄송합니다."})
        self.assertEqual(additions.thanks, (), "Nobody is thanked before the range is read")

    def test_each_language_opens_with_its_own_banner(self):
        self.assertNotIn("![", self.write(), "No picture, no banner line")
        banners = self.root / "Resources" / "ReleaseBanners"
        banners.mkdir(parents=True)
        (banners / "0.2.0.jpg").write_bytes(b"jpeg")
        shared = self.write()
        self.assertIn("### English\n\n![WallpaperMachine 0.2.0](Resources/ReleaseBanners/0.2.0.jpg)\n\n#### Bug Fixes", shared)
        self.assertIn("### 简体中文\n\n![WallpaperMachine 0.2.0](Resources/ReleaseBanners/0.2.0.jpg)\n\n#### 问题修复", shared,
                      "Without its own picture Chinese shares the English one")
        self.assertIn("### 한국어\n\n![WallpaperMachine 0.2.0](Resources/ReleaseBanners/0.2.0.jpg)\n\n#### 버그 수정", shared,
                      "Without its own picture Korean shares the English one")
        (banners / "0.2.0.zh-Hans.png").write_bytes(b"png")
        chinese_only = self.write()
        self.assertIn("### 한국어\n\n![WallpaperMachine 0.2.0](Resources/ReleaseBanners/0.2.0.jpg)\n", chinese_only,
                      "Korean falls back to English, never to the Chinese picture")
        (banners / "0.2.0.ko.jpg").write_bytes(b"jpeg")
        notes = self.write()
        self.assertIn("### 简体中文\n\n![WallpaperMachine 0.2.0](Resources/ReleaseBanners/0.2.0.zh-Hans.png)\n", notes)
        self.assertIn("### 한국어\n\n![WallpaperMachine 0.2.0](Resources/ReleaseBanners/0.2.0.ko.jpg)\n", notes)
        changelog.Changelog.parse(commits.Release("0.2.0").section("2026-01-01", notes)).require_bundled(root=self.root)
        compare = commits.compare_url("v0.1.0", "v0.2.0", REPOSITORY)
        page = release_notes.release_body(notes, commits.Release("0.2.0", repo=REPOSITORY),
                                          compare=compare).split(changelog.NOTES_END)[0]
        self.assertTrue(page.startswith(
            f"### English\n\n![WallpaperMachine 0.2.0](https://raw.githubusercontent.com/{REPOSITORY}/v0.2.0/"
            "Resources/ReleaseBanners/0.2.0.jpg)\n\n#### Bug Fixes"))
        self.assertIn(f"- Layers stay in place{self.links}\n", page, "The release page keeps the links")
        self.assertTrue(page.rstrip().endswith(f"**Full changelog**: {compare}"))
        self.assertNotIn("zh-Hans", page)
        self.assertNotIn(".ko.", page)
        self.assertNotIn("한국어", page)
        self.assertNotIn("레이어", page)
        self.assertEqual(page.count("**Full changelog**:"), 1)
        self.assertNotIn("![", release_notes.release_body(notes, commits.Release("0.2.0")), "Without a repository the page has no address for it")

    def test_a_squash_merge_brings_the_body_of_every_commit_it_lists(self):
        long = "Rotate moves through all wallpapers in order or shuffled. " * 40
        commit(self.root, "\n".join([
            "feat: playlists and Workshop updates (#15)", "",
            "* feat(playlists): rotate each display's wallpaper", "", long, "",
            "Co-Authored-By: Claude <noreply@anthropic.com>", "",
            "* docs(testing): record the run", "", "Squashed verification notes nobody should read.", "",
            "* feat(workshop): find and install updates", "", "Update all downloads the new versions.", "",
            "---------", "", "Co-authored-by: Claude <noreply@anthropic.com>",
        ]))
        self.write()
        prompt = self.reply.requests[0][2]["messages"][0]["content"]
        self.assertIn("\n    * feat(playlists): rotate each display's wallpaper\n", prompt)
        self.assertIn("\n    * feat(workshop): find and install updates\n      Update all downloads the new versions.\n",
                      prompt)
        self.assertIn("\n    * docs(testing): record the run\n", prompt)
        self.assertNotIn("Squashed verification notes", prompt)
        self.assertLess(prompt.count("Rotate moves through"), 40)
        self.assertNotIn("noreply@anthropic.com", prompt)
        self.assertNotIn("---", prompt)

    def test_a_range_without_commits_needs_no_request(self):
        git("tag", "v0.2.0", cwd=self.root)
        body = release_notes.write_with_model(commits.Release("1.5.7", "v0.2.0", "HEAD", REPOSITORY),
                                              release_notes.Sources(self.root, self.reply, {}))
        self.assertIn("### English\n\nNo user-visible changes since `v0.2.0`.", body)
        self.assertIn("### 简体中文\n\n自 `v0.2.0` 以来没有用户能察觉的变化。", body)
        self.assertIn("### 한국어\n\n`v0.2.0` 이후 사용자에게 표시되는 변경 사항이 없습니다.", body)
        changelog.require_localized_notes(body, "1.5.7")
        self.assertEqual(self.reply.requests, [])

    def test_a_bump_only_range_needs_no_request(self):
        # The repository's bump-only range is also empty after filtering.
        commit(self.root, "chore: bump version to 1.5.7")
        previous = commits.git("rev-parse", "HEAD~1", cwd=self.root).strip()
        body = release_notes.write_with_model(commits.Release("1.5.7", previous, "HEAD", REPOSITORY),
                                              release_notes.Sources(self.root, self.reply, {}))
        self.assertIn("### 한국어", body)
        self.assertEqual(self.reply.requests, [])

    def test_a_missing_key_stops_before_any_request(self):
        with self.assertRaisesRegex(versions.NotesError, "RELEASE_NOTES_API_KEY"):
            self.write(environ={})
        self.assertEqual(self.reply.requests, [])

    def test_a_github_failure_is_reported_before_a_missing_key(self):
        def refused(sha):
            raise versions.NotesError("GitHub refused the lookup")

        with self.assertRaisesRegex(versions.NotesError, "GitHub refused the lookup"):
            release_notes.write_with_model(commits.Release("0.2.0", "v0.1.0", "HEAD", REPOSITORY),
                                           release_notes.Sources(self.root, self.reply, {}, refused))
        self.assertEqual(self.reply.requests, [])

    def test_the_release_page_keeps_only_english_notes_and_links_without_raw_commit_messages(self):
        original = self.write()
        compare = commits.compare_url("v0.1.0", "v0.2.0", REPOSITORY)
        body = release_notes.release_body(original, commits.Release("0.2.0"), "abc1234", compare=compare)
        notes, page = body.split(changelog.NOTES_END)
        self.assertIn(f"### English\n\n#### Bug Fixes\n\n- Layers stay in place{self.links}\n", notes)
        self.assertNotIn("### 简体中文", notes)
        self.assertNotIn("图层保持原位", notes)
        self.assertNotIn("### 한국어", notes)
        self.assertNotIn("레이어가 제자리에 유지됨", notes)
        self.assertIn(f"https://github.com/{REPOSITORY}/compare/v0.1.0...v0.2.0", notes)
        self.assertIn(release_notes.dmg.image_name("0.2.0"), page)
        self.assertIn("abc1234", page)
        self.assertNotIn("docs(testing): record a run", body)
        self.assertNotIn("fix(scene): keep layers in place", body)
        self.assertNotIn("<details>", body)


class PublishTests(OneSectionChangelog, unittest.TestCase):
    """Localized source notes are stored once; GitHub shows only their English part."""

    def test_recorded_bilingual_notes_are_reused_exactly(self):
        text = self.changelog(LEGACY_RECORDED)
        transport = Transport(model_reply(trilingual(fixed=[LAYERS])))
        notes, updated, generated = release_notes.published_notes(
            commits.Release("0.2.0", "v0.1.0", "HEAD", REPOSITORY), text, "2026-09-29", ai=True,
            sources=release_notes.Sources(transport=transport))
        self.assertFalse(generated)
        self.assertEqual(updated, text)
        self.assertEqual(notes, changelog.recorded_notes(text, "0.2.0"))
        self.assertEqual(transport.requests, [])
        page = release_notes.release_body(notes, commits.Release("0.2.0"))
        self.assertIn("Layers stay in place.", page)
        self.assertNotIn("图层保持原位", page)

    def test_generated_trilingual_notes_are_stored_once_and_published_in_english(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        root = Path(directory.name)
        git("init", "-q", "-b", "main", cwd=root)
        git("config", "user.email", "test@example.com", cwd=root)
        git("config", "user.name", "Test", cwd=root)
        git("config", "commit.gpgsign", "false", cwd=root)
        commit(root, "fix(scene): keep layers in place\n\nCloses #41")
        transport = Transport(model_reply(trilingual(commits=(head(root)[:9],), fixed=[LAYERS])))
        notes, updated, generated = release_notes.published_notes(
            commits.Release("1.5.7", None, "HEAD", REPOSITORY), self.changelog(LEGACY_RECORDED, "1.5.6"), "2026-01-01",
            ai=True, sources=release_notes.Sources(cwd=root, transport=transport, environ=KEY))
        self.assertTrue(generated)
        self.assertEqual(len(transport.requests), 1)
        self.assertEqual(notes, changelog.recorded_notes(updated, "1.5.7"))
        self.assertIn("\n## [1.5.7](https://github.com/owner/repo/commits/v1.5.7) (2026-01-01)\n\n### English\n", updated)
        self.assertIn(f"- 레이어가 제자리에 유지됨{suffix(head(root), 41)}\n", notes)
        self.assertIn("### English", notes)
        self.assertIn("### 简体中文", notes)
        self.assertIn("### 한국어", notes)
        self.assertIn("- Layers stay in place", notes)
        self.assertIn("- 图层保持原位", notes)
        self.assertIn("- 레이어가 제자리에 유지됨", notes)
        self.assertEqual(changelog.Changelog.parse(updated).sections[1].text,
                         changelog.Changelog.parse(self.changelog(LEGACY_RECORDED, "1.5.6")).sections[0].text)
        reused, untouched, regenerated = release_notes.published_notes(
            commits.Release("1.5.7", None, "HEAD", REPOSITORY), updated, "2026-09-29", ai=True,
            sources=release_notes.Sources(cwd=root, transport=transport, environ={}))
        self.assertEqual((reused, untouched, regenerated), (notes, updated, False))
        self.assertEqual(len(transport.requests), 1)
        page = release_notes.release_body(notes, commits.Release("1.5.7"))
        self.assertIn("- Layers stay in place", page.split(changelog.NOTES_END, 1)[0])
        self.assertNotIn("图层保持原位", page)
        self.assertNotIn("레이어", page)

    def test_recorded_new_notes_without_korean_fail_before_any_request(self):
        transport = Transport(model_reply(trilingual(fixed=[LAYERS])))
        text = self.changelog(LEGACY_RECORDED, "1.5.7")
        with self.assertRaisesRegex(versions.NotesError, "Korean"):
            release_notes.published_notes(
                commits.Release("1.5.7", "v1.5.6", "missing-revision", REPOSITORY), text, "2026-09-29",
                ai=True, sources=release_notes.Sources(transport=transport, environ={}))
        self.assertEqual(transport.requests, [])

    def test_recorded_trilingual_notes_are_reused_and_published_in_english(self):
        text = self.changelog(TRILINGUAL_RECORDED, "1.5.7", "v1.5.6")
        transport = Transport(model_reply(trilingual(fixed=[LAYERS])))
        notes, updated, generated = release_notes.published_notes(
            commits.Release("1.5.7", "v1.5.6", "missing-revision", REPOSITORY), text, "2026-09-29",
            ai=True, sources=release_notes.Sources(transport=transport, environ={}))
        self.assertEqual((notes, updated, generated), (TRILINGUAL_RECORDED, text, False))
        self.assertEqual(transport.requests, [])
        page = release_notes.release_body(notes, commits.Release("1.5.7"),
                                          compare=changelog.Changelog.parse(text).compare_link("1.5.7"))
        page = page.split(changelog.NOTES_END, 1)[0]
        self.assertIn("Layers stay in place.", page)
        self.assertIn("- Layers stay in place (closes [#41](https://github.com/owner/repo/issues/41)) ([abcdef1]", page)
        self.assertIn("**Full changelog**: https://github.com/owner/repo/compare/v1.5.6...v1.5.7", page)
        self.assertEqual(page.count("**Full changelog**:"), 1)
        self.assertNotIn("图层", page)
        self.assertNotIn("레이어", page)
        self.assertNotIn("### 한국어", page)

    def test_english_only_history_is_not_published(self):
        listed = "### Fixed\n\n- Something\n"
        with self.assertRaises(versions.NotesError):
            release_notes.published_notes(
                commits.Release("0.2.0", "v0.1.0", "HEAD", REPOSITORY), self.changelog(listed), "2026-01-01", ai=True)
        with self.assertRaises(versions.NotesError):
            release_notes.published_notes(
                commits.Release("0.2.0", "v0.1.0", "HEAD", REPOSITORY), changelog.CHANGELOG_PREAMBLE, "2026-01-01", ai=False)
        with self.assertRaises(versions.NotesError):
            changelog.require_localized_notes(listed, "0.2.0")

    def test_korean_banner_paths_must_exist_and_name_the_section_version(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        root = Path(directory.name)
        for path in ("Resources/ReleaseBanners/1.5.6.ko.jpg", "Resources/ReleaseBanners/1.5.7.ko.jpg", ""):
            body = TRILINGUAL_RECORDED.replace("### 한국어\n", f"### 한국어\n\n![배경화면]({path})\n")
            with self.subTest(path=path), self.assertRaises(versions.NotesError):
                changelog.Changelog.parse(self.changelog(body, "1.5.7")).require_bundled(root=root)
        banners = root / changelog.BANNERS
        banners.mkdir(parents=True)
        for suffix in (".ko.jpg", ".ko.png", ".jpg", ".png"):
            path = f"Resources/ReleaseBanners/1.5.7{suffix}"
            (root / path).write_bytes(b"image")
            body = TRILINGUAL_RECORDED.replace("### 한국어\n", f"### 한국어\n\n![배경화면]({path})\n")
            text = self.changelog(body, "1.5.7")
            self.assertEqual(changelog.Changelog.parse(text).require_bundled(root=root).text(), text)
            page = release_notes.release_body(body, commits.Release("1.5.7", repo=REPOSITORY))
            self.assertNotIn("![", page, "The Korean banner must never appear in English release notes")

    def test_every_banner_the_changelog_names_is_committed(self):
        text = release_notes.CHANGELOG.read_text(encoding="utf-8")
        for match in changelog.BANNER.finditer(text):
            self.assertTrue((release_notes.ROOT / match.group("path")).is_file(), match.group("path"))

    def test_missing_historical_translation_blocks_publication(self):
        text = changelog.Changelog.parse(self.changelog(LEGACY_RECORDED)).with_section(
            "0.1.0", commits.Release("0.1.0").section("2026-01-01", "### English\n- Added a filter\n")).text()
        with self.assertRaises(versions.NotesError):
            release_notes.published_notes(
                commits.Release("0.2.0", "v0.1.0", "HEAD", REPOSITORY), text, "2026-09-29", ai=True)

    def test_publish_rejects_headings_the_app_cannot_parse(self):
        unreleased = (
            "## Unreleased\n\n### English\n\nUpcoming work.\n\n### 简体中文\n\n即将发布。\n\n"
            + self.changelog(LEGACY_RECORDED)
        )
        internal = self.changelog(LEGACY_RECORDED) + (
            "## Also see\n\n### English\n\nSee the note.\n\n### 简体中文\n\n见这条说明。\n\n"
        )
        cases = (
            ("unreleased", unreleased, "Unreleased"),
            ("internal heading", internal, "Also see"),
            ("prerelease", "## 1.0.0-beta — 2026-01-01\n\n" + LEGACY_RECORDED, "1.0.0-beta"),
            ("leading zero", "## 01.2.0 — 2026-01-01\n\n" + LEGACY_RECORDED, "01.2.0"),
            ("integer overflow", "## 9223372036854775808.0.0\n\n" + LEGACY_RECORDED, "9223372036854775808"),
            ("tab before heading suffix", "## 0.2.0\t—\t2026-01-01\n\n" + LEGACY_RECORDED, "0.2.0"),
            ("duplicate version", self.changelog(LEGACY_RECORDED) + "\n## V0.2.0\n\n" + LEGACY_RECORDED, "0.2.0"),
            ("duplicate across forms", self.changelog(LEGACY_RECORDED) + "\n## 0.2.0 — 2026-01-01\n\n" + LEGACY_RECORDED,
             "0.2.0"),
            ("linked prerelease", "## [1.0.0-beta](https://example.com/c) (2026-01-01)\n\n" + LEGACY_RECORDED, "1.0.0-beta"),
            ("link without a target", "## [0.2.0] (2026-01-01)\n\n" + LEGACY_RECORDED, "[0.2.0]"),
        )
        for name, text, needle in cases:
            with self.subTest(heading=name):
                with self.assertRaises(versions.NotesError) as raised:
                    release_notes.published_notes(
                        commits.Release("0.2.0", "v0.1.0", "HEAD", REPOSITORY), text, "2026-09-29", ai=True)
                self.assertIn(needle, str(raised.exception))

    def test_publish_reuses_prefixed_version_without_generating_a_duplicate(self):
        recorded = "## V0.2.0 — 2026-01-01\n\n" + LEGACY_RECORDED
        notes, bundled, generated = release_notes.published_notes(
            commits.Release("0.2.0", "v0.1.0", "HEAD", REPOSITORY), recorded, "2026-09-29")
        self.assertEqual(notes.strip(), LEGACY_RECORDED.strip())
        self.assertEqual(bundled, recorded)
        self.assertFalse(generated)

    def test_rebuild_rejects_unreleased_instead_of_dropping_it(self):
        recorded = (
            "## Unreleased\n\n### English\n\nUpcoming work.\n\n### 简体中文\n\n即将发布。\n\n"
            + self.changelog(LEGACY_RECORDED)
        )
        with self.assertRaises(versions.NotesError) as raised:
            release_notes.rebuild_changelog(REPOSITORY, recorded=recorded)
        self.assertIn("Unreleased", str(raised.exception))

    def test_cli_release_body_reuses_the_section_and_its_heading_link(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        path = Path(directory.name) / "CHANGELOG.md"
        text = self.changelog(TRILINGUAL_RECORDED, "1.5.7", "v1.5.5")
        path.write_text(text, encoding="utf-8")
        output = Path(directory.name) / "notes.md"
        original = release_notes.CHANGELOG
        release_notes.CHANGELOG = path
        self.addCleanup(setattr, release_notes, "CHANGELOG", original)
        with contextlib.redirect_stdout(io.StringIO()):
            release_notes.main(["--tag", "1.5.7", "--previous", "v1.5.6", "--repository", REPOSITORY,
                                "--release-body", "--output", str(output)])
        notes = output.read_text(encoding="utf-8").split(changelog.NOTES_END, 1)[0]
        self.assertTrue(notes.startswith("### English\n\nLayers stay in place.\n\n#### Bug Fixes\n\n- Layers stay in place (closes"))
        self.assertTrue(notes.rstrip().endswith("**Full changelog**: https://github.com/owner/repo/compare/v1.5.5...v1.5.7"),
                        "The recorded heading's link wins over the computed one")
        self.assertEqual(path.read_text(encoding="utf-8"), text)

    def test_cli_publish_paths_do_not_write_a_malformed_changelog(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        path = Path(directory.name) / "CHANGELOG.md"
        malformed = "## Unreleased\n\n### English\n\nUpcoming work.\n\n### 简体中文\n\n即将发布。\n\n"
        path.write_text(malformed, encoding="utf-8")
        original = release_notes.CHANGELOG
        release_notes.CHANGELOG = path
        try:
            for argv in (
                ["--rebuild-changelog", "--apply"],
                ["--tag", "0.2.0", "--changelog", "--apply"],
                ["--tag", "0.2.0", "--release-body"],
            ):
                with self.subTest(argv=argv):
                    with self.assertRaises(versions.NotesError) as raised:
                        release_notes.main(argv)
                    self.assertIn("Unreleased", str(raised.exception))
                    self.assertEqual(path.read_text(encoding="utf-8"), malformed)
        finally:
            release_notes.CHANGELOG = original


class RepositoryRangeTests(TaggedRepository, unittest.TestCase):
    """The parts that only a real history can answer."""

    def test_the_sources_of_a_run_list_its_range_newest_first_without_the_bump(self):
        commit(self.root, "chore: bump version to 0.3.0")
        listed = release_notes.Sources(self.root).commits(commits.Release("0.3.0", "v0.1.0", "HEAD"))
        self.assertEqual([entry.subject for entry, _ in listed], ["feat(media): third feature", "fix(scene): second fix"])
        self.assertEqual([change.subject for _, change in listed], ["Third feature", "Second fix"])

    def test_a_rebuilt_changelog_covers_every_tag_newest_first(self):
        text = release_notes.rebuild_changelog(REPOSITORY, self.root)
        self.assertIn("\n## [0.2.0](https://github.com/owner/repo/compare/v0.1.0...v0.2.0) (", text)
        self.assertIn("\n## [0.1.0](https://github.com/owner/repo/commits/v0.1.0) (", text)
        self.assertLess(text.index("## [0.2.0]"), text.index("## [0.1.0]"))
        self.assertIn("#### Features\n\n- **panel** — First feature ([", text)
        self.assertIn("#### Bug Fixes\n\n- **scene** — Second fix ([", text)

    def test_a_rebuild_keeps_what_was_recorded_and_lists_only_the_rest(self):
        recorded = changelog.Changelog.parse(changelog.CHANGELOG_PREAMBLE).with_section(
            "0.2.0", commits.Release("0.2.0").section("2026-01-01", "Written by the model.\n")).text()
        text = release_notes.rebuild_changelog(REPOSITORY, self.root, recorded)
        self.assertIn(commits.Release("0.2.0").heading("2026-01-01") + "\n\nWritten by the model.\n\n## [0.1.0]", text)
        self.assertNotIn("Second fix", text)
        self.assertIn("First feature", text)


class ThanksTests(unittest.TestCase):
    """Who a release thanks, and the line every language block ends with."""

    def test_the_sources_of_a_run_ask_their_lookup_for_any_other_address(self):
        asked = []

        def lookup(sha):
            asked.append(sha)
            return ("Person", "User")

        release = commits.Release("0.2.0", "v0.1.0", "HEAD", REPOSITORY)
        sources = release_notes.Sources(environ={}, lookup=lookup)
        self.assertEqual(sources.thanks(release, [authored("person@example.com", "a" * 40)]), ("Person",))
        self.assertEqual(asked, ["a" * 40])


class GitHubAuthorTests(GitHubLoopback, unittest.TestCase):
    """The request that names a commit's author when its address is not a noreply one."""

    def test_the_sources_of_a_run_ask_github_with_the_token_in_their_environment(self):
        sha = "e" * 40
        GitHubCommits.replies[f"/repos/{REPOSITORY}/commits/{sha}"] = (200, {"author": {"login": "person", "type": "User"}})
        release = commits.Release("0.2.0", "v0.1.0", "HEAD", REPOSITORY)
        sources = release_notes.Sources(environ={contributors.GITHUB_TOKEN_VARIABLE: "token"})
        self.assertEqual(sources.thanks(release, [authored("person@example.com", sha)]), ("person",))
        self.assertEqual([path for path, _ in GitHubCommits.requests], [f"/repos/{REPOSITORY}/commits/{sha}"])


class ThanksRangeTests(unittest.TestCase):
    """The thanks line in written notes, over a real history with an outside commit."""

    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name)
        self.addCleanup(self.directory.cleanup)
        git("init", "-q", "-b", "main", cwd=self.root)
        git("config", "user.email", "1+bobbyhuang-dev@users.noreply.github.com", cwd=self.root)
        git("config", "user.name", "Maintainer", cwd=self.root)
        git("config", "commit.gpgsign", "false", cwd=self.root)
        commit(self.root, "feat(panel): first feature")
        git("tag", "v0.1.0", cwd=self.root)
        (self.root / "pt-BR.txt").write_text("olá", encoding="utf-8")
        git("add", "-A", cwd=self.root)
        git("commit", "-q", "-m", "feat(localization): add Brazilian Portuguese",
            "--author", "Contributor <5+contributor@users.noreply.github.com>", cwd=self.root)
        self.short = commits.git("log", "-1", "--format=%h", "HEAD", cwd=self.root).strip()
        commit(self.root, "fix(scene): keep layers in place")
        commit(self.root, "chore: bump version to 0.2.0")

    def test_every_language_block_of_the_model_notes_ends_with_the_thanks(self):
        reply = Transport(model_reply(trilingual(commits=(self.short,), new=[LAYERS])))
        body = release_notes.write_with_model(commits.Release("0.2.0", "v0.1.0", "HEAD", REPOSITORY),
                                              release_notes.Sources(self.root, reply, KEY))
        blocks = changelog.language_blocks(body)
        mention = "[@contributor](https://github.com/contributor)"
        self.assertTrue(blocks["english"].rstrip().endswith(f"Thanks to {mention} for contributing to this release."))
        self.assertTrue(blocks["chinese"].rstrip().endswith(f"感谢 {mention} 为本版本做出的贡献。"))
        self.assertTrue(blocks["korean"].rstrip().endswith(f"이번 릴리스에 기여해 주신 {mention} 님께 감사드립니다."))
        self.assertNotIn("contributor", reply.requests[0][2]["messages"][0]["content"].lower(),
                         "The script writes the thanks; the model is not asked to")
        changelog.require_localized_notes(body, "0.2.0")
        page = release_notes.release_body(body, commits.Release("0.2.0", repo=REPOSITORY))
        self.assertIn(f"Thanks to {mention}", page)
        self.assertNotIn("感谢", page)

    def test_the_listing_thanks_them_too(self):
        body = release_notes.notes_for(commits.Release("0.2.0", "v0.1.0", "HEAD", REPOSITORY),
                                       sources=release_notes.Sources(cwd=self.root, environ={}))
        self.assertTrue(body.rstrip().endswith("Thanks to [@contributor](https://github.com/contributor) "
                                               "for contributing to this release."))

    def test_a_range_of_maintainer_commits_thanks_nobody(self):
        body = release_notes.notes_for(commits.Release("0.2.0", "HEAD~2", "HEAD", REPOSITORY),
                                       sources=release_notes.Sources(cwd=self.root, environ={}))
        self.assertNotIn("Thanks", body)


if __name__ == "__main__":
    unittest.main()
