"""The languages release notes are written in, one row each.

A `Language` holds what one language needs: its `###` block heading, the suffix of its
banner and developer-note files, the script that proves a text is in it, its category
headings and its sentences. `require_translations` refuses a text that is not in the
language it claims.
"""

from __future__ import annotations

import re
from typing import NamedTuple

from lib.notes.versions import NotesError

MODEL_SECTIONS = (
    ("highlights", "Highlights"),
    ("breaking", "Breaking Changes"),
    ("new", "Features"),
    ("improved", "Improvements"),
    ("fixed", "Bug Fixes"),
)


class Language(NamedTuple):
    """One language of the notes: everything that differs from one language block to the next.

    `code` is the model's JSON key and the key of every language-keyed dict. `block` is the
    `###` heading the language's notes stand under. `suffix` is what the file names of its
    banner and developer's note take after `x.y.z`. `script` proves a text is written in it.
    `headings` names the `####` categories, conventional-changelog's names: the model writes
    the first five; performance and other appear only in commit listings and older sections.
    """

    code: str
    block: str
    suffix: str
    script: re.Pattern
    headings: dict
    developer_note: str
    nothing_since: str
    nothing_at_all: str
    thanks: str
    separator: str
    final_separator: str

    def nothing_to_say(self, previous):
        """What stands in for the notes of a range with no user-visible change."""
        return self.nothing_since.format(previous=previous) if previous else self.nothing_at_all

    def thanks_line(self, logins):
        """The sentence the block ends with when outside contributors are in the range."""
        if not logins:
            return None
        *others, last = (f"[@{login}](https://github.com/{login})" for login in logins)
        names = f"{self.separator.join(others)}{self.final_separator}{last}" if others else last
        return self.thanks.format(names=names)


ENGLISH = Language(
    code="english",
    block="English",
    suffix="",
    script=re.compile(r"[A-Za-z]"),
    headings={**dict(MODEL_SECTIONS), "performance": "Performance Improvements", "other": "Other Changes"},
    developer_note="A note from the developer",
    nothing_since="No user-visible changes since `{previous}`.",
    nothing_at_all="No user-visible changes in this history.",
    thanks="Thanks to {names} for contributing to this release.",
    separator=", ",
    final_separator=" and ",
)
CHINESE = Language(
    code="chinese",
    block="简体中文",
    suffix=".zh-Hans",
    script=re.compile(r"[\u4e00-\u9fff]"),
    headings={
        "highlights": "亮点",
        "breaking": "不兼容变更",
        "new": "新功能",
        "improved": "改进",
        "fixed": "问题修复",
        "performance": "性能改进",
        "other": "其他变更",
    },
    developer_note="开发者的话",
    nothing_since="自 `{previous}` 以来没有用户能察觉的变化。",
    nothing_at_all="这段历史里没有用户能察觉的变化。",
    thanks="感谢 {names} 为本版本做出的贡献。",
    separator="、",
    final_separator=" 和 ",
)
KOREAN = Language(
    code="korean",
    block="한국어",
    suffix=".ko",
    script=re.compile(r"[\u1100-\u11ff\u3130-\u318f\uac00-\ud7af]"),
    headings={
        "highlights": "주요 변경 사항",
        "breaking": "호환되지 않는 변경 사항",
        "new": "새로운 기능",
        "improved": "개선 사항",
        "fixed": "버그 수정",
        "performance": "성능 개선",
        "other": "기타 변경 사항",
    },
    developer_note="개발자의 말",
    nothing_since="`{previous}` 이후 사용자에게 표시되는 변경 사항이 없습니다.",
    nothing_at_all="이 기록에는 사용자에게 표시되는 변경 사항이 없습니다.",
    thanks="이번 릴리스에 기여해 주신 {names} 님께 감사드립니다.",
    separator=", ",
    final_separator=", ",
)
# The order of the language blocks in a section. A translation without its own banner shares English's.
LANGUAGES = (ENGLISH, CHINESE, KOREAN)
BY_CODE = {language.code: language for language in LANGUAGES}


def require_translations(texts, label):
    """Every expected language is present and uses its script, without copied translations."""
    if not all(texts.values()):
        raise NotesError(f"Release notes {label} are missing a language")
    for code, text in texts.items():
        if not BY_CODE[code].script.search(text):
            raise NotesError(f"Release notes {label} are not {code}: {text[:80]!r}")
    if len(set(texts.values())) != len(texts):
        raise NotesError(f"Release notes {label} repeat a language as another translation")
