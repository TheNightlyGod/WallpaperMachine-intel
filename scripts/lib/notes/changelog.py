"""CHANGELOG.md and the notes it records, in the format the app reads.

App/Services/GitHub/AppReleaseHistory.swift parses the same text: `##` version headings,
then `### English` / `### 简体中文` / `### 한국어` blocks, banner pictures and the
release-notes boundary. `Changelog` keeps every section verbatim, so writing it back is
byte for byte.
"""

from __future__ import annotations

from pathlib import Path
import re
from typing import NamedTuple

from lib.notes.languages import KOREAN, LANGUAGES, require_translations
from lib.notes.versions import NotesError, display_version, version_key
from lib.paths import ROOT

# A version's banner picture, committed before the version is cut; GitHub shows it in
# CHANGELOG.md and on the release page.
BANNERS = Path("Resources") / "ReleaseBanners"
BANNER_TYPES = (".png", ".jpg")
BANNER = re.compile(r"^!\[(?P<alt>[^\]\n]*)\]\((?P<path>Resources/ReleaseBanners/(?P<name>[^/)\s]+))\)[ \t]*$", re.MULTILINE)

# `## [x.y.z](<compare link>) (YYYY-MM-DD)`; the older `## x.y.z — YYYY-MM-DD` is still read.
LINKED_HEADING = re.compile(r"^\[(?P<token>[^\]\n]*)\]\((?P<url>[^)\s]+)\)(?: \((?P<date>\d{4}-\d{2}-\d{2})\))?[ \t]*$")

# Boundary between the notes the in-app updater shows and the download instructions
# that belong only to the release page. App/Services/GitHub reads the same marker.
NOTES_END = "<!-- release-notes-end -->"

CHANGELOG_PREAMBLE = """\
# Changelog

Every published version, newest first. Each section is written when its version is
cut, by [`scripts/release_notes.py`](scripts/release_notes.py) from the commits
between two version tags: a language model writes them up for users, where older
sections list the commits. A section's heading links the version to its comparison
with the previous one and gives the release date. Under it, the same notes in English,
Simplified Chinese and Korean (from 1.5.7; earlier sections keep their original
translations) are grouped into Features, Bug Fixes and the other categories, and
newer bullets end with the issues they close and the commits they describe. The
update offer shows the new version's localized notes. Settings → About shows installed
release history offline; the GitHub Release body repeats only the English notes.
See [docs/release.md](docs/release.md) for how a version is cut.

"""

# Shared version boundary with the app's release-history validation.
KOREAN_NOTES_VERSION = (1, 5, 7)


def banner_names(version):
    """Every banner file name a section of `version` may point at."""
    number = display_version(version)
    return {(BANNERS / f"{number}{language.suffix}{kind}").as_posix()
            for language in LANGUAGES for kind in BANNER_TYPES}


def language_blocks(text):
    """Language-keyed spans in English / 简体中文 [/ 한국어] order, or None.

    A trailing compare link (older sections) stays in the final span; prose consumers ignore it.
    Duplicate, unknown or misordered `###` headings are never accepted.
    """
    body = text.split(NOTES_END, 1)[0]
    headings = list(re.finditer(r"^###[ \t]+(.+?)[ \t]*$", body, re.MULTILINE))
    # The app rejects every malformed three-hash line too, not just known headings.
    if len(headings) != len(re.findall(r"^###(?!#).*?$", body, re.MULTILINE)):
        return None
    names = [match.group(1) for match in headings]
    expected = [language.block for language in LANGUAGES]
    if names not in (expected[:2], expected):
        return None
    ends = [match.start() for match in headings[1:]] + [len(body)]
    return {language.code: body[match.end():end] for language, match, end in zip(LANGUAGES, headings, ends)}


def require_own_banners(body, version):
    """Every picture line of the notes is a banner of `version`."""
    for line in body.splitlines():
        if "![" not in line:
            continue
        match = BANNER.fullmatch(line)
        if not match or match.group("path") not in banner_names(version):
            raise NotesError(f"The banner of {display_version(version)} must name its own version in "
                             f"{BANNERS.as_posix()}, not {line!r}.")


def prose(block):
    """What a language block says: headings, the compare link and banner pictures are not
    translated content."""
    return "\n".join(line for line in block.splitlines()
                     if not line.startswith(("#", "**Full changelog**")) and not BANNER.fullmatch(line)).strip()


def localized_blocks(body, version):
    """The language blocks of `version`'s notes, in the shape the app reads: English, then
    Simplified Chinese, then Korean, which notes from KOREAN_NOTES_VERSION must carry."""
    blocks = language_blocks(body)
    if blocks is None:
        raise NotesError(
            "Release notes must be ### English then ### 简体中文 then ### 한국어, "
            "with category headings at #### (legacy sections may omit Korean). "
            "Listed English notes are a developer preview and are not published."
        )
    if version_key(version) >= KOREAN_NOTES_VERSION and KOREAN.code not in blocks:
        raise NotesError(f"Release notes for {display_version(version)} are missing Korean (### 한국어)")
    return blocks


def require_localized_notes(text, version):
    """Bundled notes: ordered language blocks with prose and matching bullet counts.

    Korean is required from KOREAN_NOTES_VERSION. Legacy bilingual sections stay
    valid unchanged; a legacy section may also include Korean. Categories use `####`.
    """
    body = text.split(NOTES_END, 1)[0]
    blocks = localized_blocks(body, version)
    require_own_banners(body, version)
    translated = {code: prose(block) for code, block in blocks.items()}
    require_translations(translated, "recorded notes")
    counts = {len(re.findall(r"^[-*] ", block, re.MULTILINE)) for block in translated.values()}
    if len(counts) != 1:
        raise NotesError("Release notes have different numbers of translated changes")
    return text


def heading_token(line):
    """What a `##` line gives for its version: the link text of `## [x.y.z](<compare link>) (YYYY-MM-DD)`,
    the first word of the older `## x.y.z — YYYY-MM-DD`, or None when the line is neither."""
    if not line.startswith("## "):
        return None
    rest = line[3:].lstrip(" ")
    if not rest.startswith("["):
        return rest.split(" ", 1)[0].strip()
    linked = LINKED_HEADING.match(rest.rstrip("\n"))
    return linked.group("token") if linked else None


def is_version_component(number):
    """One of the three numbers of a version as Swift parses it: ASCII digits, no leading
    zero, within a signed 64-bit integer."""
    if not number.isascii() or not number.isdigit():
        return False
    if len(number) > 1 and number.startswith("0"):
        return False
    return len(number) <= 19 and int(number) <= (1 << 63) - 1


def bundled_heading_version(line):
    """The `x.y.z` `AppReleaseHistory` accepts for this `##` line, or None.

    The heading is `## [x.y.z](<compare link>) (YYYY-MM-DD)`, or the older
    `## x.y.z — YYYY-MM-DD`, whose first token is the version. Swift parses a
    semantic version: optional `v`/`V`, three numeric components, no leading zeros.
    `## Unreleased` and a `## ` line inside notes are not versions.
    """
    token = heading_token(line)
    if token is None:
        return None
    token = token[1:] if token[:1] in "vV" else token
    numbers = token.split(".")
    if len(numbers) != 3 or not all(is_version_component(number) for number in numbers):
        return None
    return tuple(int(number) for number in numbers)


class Section(NamedTuple):
    """One `## ` section of a changelog, from its heading line up to the next, as written.

    `version` is the `x.y.z` `AppReleaseHistory` reads in the heading, or None when it reads none.
    """

    version: tuple | None
    text: str

    @property
    def heading(self):
        return self.text.partition("\n")[0]


class Changelog(NamedTuple):
    """A changelog read once: its preamble, then every `## ` section in order.

    Each part is held exactly as written, so `text()` gives back the bytes it was read from.
    """

    preamble: str
    sections: tuple

    @classmethod
    def parse(cls, text):
        starts = [match.start() for match in re.finditer(r"^## ", text, re.MULTILINE)]
        spans = [text[start:end] for start, end in zip(starts, starts[1:] + [len(text)])]
        sections = tuple(Section(bundled_heading_version(span.partition("\n")[0]), span) for span in spans)
        return cls(text[: starts[0]] if starts else text, sections)

    def text(self):
        return self.preamble + "".join(section.text for section in self.sections)

    def section(self, version):
        """The first section for `version`, or None."""
        target = version_key(version)
        return next((section for section in self.sections if section.version == target), None)

    def notes(self, version):
        """The notes of `version`'s section, without its heading, or None."""
        section = self.section(version)
        return None if section is None else section.text.split("\n", 1)[1].strip() + "\n"

    def compare_link(self, version):
        """The compare link `version`'s section heading carries, or None (older headings carry none)."""
        section = self.section(version)
        linked = section and LINKED_HEADING.match(section.heading[3:].lstrip(" "))
        return linked.group("url") if linked else None

    def with_section(self, version, entry):
        """`entry` in place of any section for the same version, above the first lower one.

        The result is read again from its text, so a `## ` line inside `entry` opens a
        section of its own, which `require_bundled` refuses like any other.
        """
        target = version_key(version)
        kept = [section for section in self.sections if section.version != target]
        index = next((position for position, section in enumerate(kept)
                      if (section.version or (0, 0, 0)) < target), len(kept))
        texts = [section.text for section in kept]
        texts.insert(index, entry)
        return Changelog.parse(self.preamble.rstrip("\n") + "\n\n" + "".join(texts).rstrip("\n") + "\n")

    def versioned(self):
        """Every section in order, each once its heading proves to name an `x.y.z` that no
        section before it names. The app rejects the whole changelog otherwise, so a heading
        that is not a version is never kept and never dropped."""
        seen = set()
        for section in self.sections:
            if section.version is None:
                raise NotesError(
                    f"Changelog heading {section.heading!r} is not a semantic version. "
                    "The app rejects every ## line that is not x.y.z, including ## Unreleased and headings inside notes."
                )
            if section.version in seen:
                raise NotesError(f"Changelog repeats {'.'.join(str(part) for part in section.version)}.")
            seen.add(section.version)
            yield section

    def require_bundled(self, root=ROOT):
        """This changelog, once `AppReleaseHistory` can parse it.

        The update manifest carries the newest sections to the app's update window. Every
        `## ` line is a release heading; one that is not a version fails the whole
        changelog in the app, so publishing must fail here rather than keep or drop it.
        Localized notes are validated against each section's version; every named banner
        must also exist under `root`, where GitHub serves it from.
        """
        for section in self.versioned():
            number = ".".join(str(part) for part in section.version)
            body = section.text.partition("\n")[2]
            require_localized_notes(body, number)
            for match in BANNER.finditer(body):
                if not (Path(root) / match.group("path")).is_file():
                    raise NotesError(f"The banner of {number} is missing: {match.group('path')}")
        return self


def recorded_notes(text, version):
    """The notes of `version`'s section in a changelog, without its heading, or None."""
    return Changelog.parse(text or "").notes(version)
