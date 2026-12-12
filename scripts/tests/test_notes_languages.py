#!/usr/bin/env python3
"""Unit tests for scripts/lib/notes/languages.py."""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
from lib.notes import languages  # noqa: E402


class ThanksTests(unittest.TestCase):
    """Who a release thanks, and the line every language block ends with."""

    def test_every_language_thanks_the_same_logins(self):
        names = ("[@one](https://github.com/one)", "[@two](https://github.com/two)", "[@three](https://github.com/three)")
        self.assertEqual(languages.BY_CODE["english"].thanks_line(("one",)),
                         f"Thanks to {names[0]} for contributing to this release.")
        self.assertEqual(languages.BY_CODE["english"].thanks_line(("one", "two", "three")),
                         f"Thanks to {names[0]}, {names[1]} and {names[2]} for contributing to this release.")
        self.assertEqual(languages.BY_CODE["chinese"].thanks_line(("one", "two")),
                         f"感谢 {names[0]} 和 {names[1]} 为本版本做出的贡献。")
        self.assertEqual(languages.BY_CODE["korean"].thanks_line(("one", "two")),
                         f"이번 릴리스에 기여해 주신 {names[0]}, {names[1]} 님께 감사드립니다.")
        self.assertIsNone(languages.BY_CODE["english"].thanks_line(()))

    def test_each_language_joins_one_two_and_three_logins_its_own_way(self):
        logins = ("one", "two", "three")
        one, two, three = (f"[@{login}](https://github.com/{login})" for login in logins)
        expected = {
            "english": (f"Thanks to {one} for contributing to this release.",
                        f"Thanks to {one} and {two} for contributing to this release.",
                        f"Thanks to {one}, {two} and {three} for contributing to this release."),
            "chinese": (f"感谢 {one} 为本版本做出的贡献。",
                        f"感谢 {one} 和 {two} 为本版本做出的贡献。",
                        f"感谢 {one}、{two} 和 {three} 为本版本做出的贡献。"),
            "korean": (f"이번 릴리스에 기여해 주신 {one} 님께 감사드립니다.",
                       f"이번 릴리스에 기여해 주신 {one}, {two} 님께 감사드립니다.",
                       f"이번 릴리스에 기여해 주신 {one}, {two}, {three} 님께 감사드립니다."),
        }
        for code, lines in expected.items():
            for count, line in enumerate(lines, start=1):
                with self.subTest(code=code, count=count):
                    self.assertEqual(languages.BY_CODE[code].thanks_line(logins[:count]), line)


if __name__ == "__main__":
    unittest.main()
