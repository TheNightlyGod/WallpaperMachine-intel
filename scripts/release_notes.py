#!/usr/bin/env python3
"""Release notes and CHANGELOG.md sections for the commits between two version tags.

Two writers read the same input, the commits in the range:

* `--ai` hands them to a language model (Claude Opus behind an Anthropic Messages API
  gateway; the key comes from RELEASE_NOTES_API_KEY) that writes the same notes in
  English, Simplified Chinese and Korean, merging related commits and leaving internal
  work out. Releases always use it. A reply missing any language is refused.
* Without it the commits are listed in English, grouped by the `type(scope): subject`
  convention the repository follows. That listing is a developer preview: it is not
  published. Documentation, test and tooling commits are counted rather than listed,
  and an unrecognised commit lands under "Other Changes", so none disappears silently.

The layout is conventional-changelog's: `## [x.y.z](<compare link>) (YYYY-MM-DD)`, then
`### English` / `### 简体中文` / `### 한국어` blocks with `####` categories (Features,
Bug Fixes, ...). Every bullet ends with the issues its commits close and links to those
commits, ` (closes [#N](...)) ([abc1234](...))`; the model names the commits, the
script writes the links.

A version's notes are written once, into its CHANGELOG.md section, when the version
is cut. Sections carry all three languages from v1.5.7; older recorded English and
Simplified Chinese sections remain valid. The signed Sparkle feed carries the current
section; the compatibility manifest carries the newest sections for older apps.
`--release-body` publishes only the English part and the compare link
on GitHub, then adds the install footer. Each language block of a new section ends by
thanking the outside contributors whose commits are in the range, by GitHub login;
the script writes that line, not the model. A hand-pushed tag with no section is written
once, into the working tree, before the build. A recorded localized section is reused
without another model request.
A version with a banner picture in Resources/ReleaseBanners/ (`x.y.z.jpg` or `.png`,
and optionally Chinese `x.y.z.zh-Hans` and Korean `x.y.z.ko` pictures) gets an image
line at the top of each language block; languages without a picture share English's.
A version with a developer's note in Resources/ReleaseNotes/ (`x.y.z.md`, `x.y.z.zh-Hans.md`
and `x.y.z.ko.md`, all three or none) gets it under its own heading after the summary,
word for word: the model never sees or rewrites it.
A `##` heading that is not a version — `## Unreleased`, a prerelease token, or a
heading inside the notes — stops publishing. The app rejects that whole changelog,
so the heading is not kept and not dropped.

    python3 scripts/release_notes.py                              # English listing, not for publish
    python3 scripts/release_notes.py --ai --tag v0.6.0 --to HEAD  # trilingual notes, before the tag exists
    python3 scripts/release_notes.py --tag v0.6.0 --release-body --output notes.md
    python3 scripts/release_notes.py --ai --changelog --apply
    python3 scripts/release_notes.py --rebuild-changelog --apply

`CHANGELOG.md` is written with `--apply`, and also when `--release-body` has to
generate the current section. `--output` writes the file it is given.
"""
from __future__ import annotations

import argparse
from collections.abc import Mapping
from datetime import date
from pathlib import Path
import re
import sys
from types import MappingProxyType
from typing import NamedTuple

from lib import dmg
from lib.glyphs import markers
from lib.notes.changelog import (
    BANNER, BANNERS, BANNER_TYPES, CHANGELOG_PREAMBLE, Changelog, NOTES_END, language_blocks, require_localized_notes)
from lib.notes.commits import (
    Change, Release, changes, closing_refs, compare_url, link_suffix, previous_tag, release_commits, repository,
    tag_date, version_tags)
from lib.notes.contributors import AuthorDirectory, outside_contributors
from lib.notes.languages import ENGLISH, LANGUAGES, MODEL_SECTIONS, require_translations
from lib.notes.model import (
    API_KEY_VARIABLE, MAX_TOKENS, SYSTEM_PROMPT, empty_notes, model_prompt, model_settings, parse_notes, stream,
    streamed_text)
from lib.notes.versions import NotesError, display_version, version_key
from lib.paths import PROJECT_YML, ROOT

MARK = markers()
CHANGELOG = ROOT / "CHANGELOG.md"
# A version's note from the developer, committed before the version is cut in every language,
# with the same file-name suffixes as the banners. It is printed as written, never by the model.
DEVELOPER_NOTES = Path("Resources") / "ReleaseNotes"
APPLICATION = "WallpaperMachine"

MARKETING_VERSION = re.compile(r'MARKETING_VERSION:\s*"([^"]+)"')
DEPLOYMENT_TARGET = re.compile(r"MACOSX_DEPLOYMENT_TARGET:\s*\"?([\d.]+)")

# Listed commit groups -> the category they share with the model's notes.
SECTIONS = (
    ("breaking", "breaking"),
    ("features", "new"),
    ("fixes", "fixed"),
    ("performance", "performance"),
    ("other", "other"),
)


def current_version(project=PROJECT_YML):
    match = MARKETING_VERSION.search(Path(project).read_text(encoding="utf-8"))
    if not match:
        raise NotesError(f"No MARKETING_VERSION in {project}")
    return match.group(1)


def deployment_target(project=PROJECT_YML):
    match = DEPLOYMENT_TARGET.search(Path(project).read_text(encoding="utf-8"))
    return match.group(1) if match else None


def group_changes(collected):
    """Section key -> its bullets, newest first, each a list of the changes it stands for.

    Repeated wording collapses into one bullet that links every commit behind it.
    """
    grouped = {}
    bullets = {}
    for change in collected:
        key = (change.group, change.scope, change.subject.lower())
        if key in bullets:
            bullets[key].append(change)
            continue
        bullets[key] = [change]
        grouped.setdefault(change.group, []).append(bullets[key])
    return grouped


def bullet(changes_behind, repo=None):
    """One listed bullet for the changes that share its wording; a single Change works too."""
    if isinstance(changes_behind, Change):
        changes_behind = [changes_behind]
    first = changes_behind[0]
    scope = f"**{first.scope}** — " if first.scope else ""
    closes = [number for change in changes_behind for number in change.closes]
    return f"- {scope}{first.subject}{link_suffix([change.sha for change in changes_behind], closes, repo)}"


def banner_path(version, root=ROOT, language=ENGLISH):
    """A language's banner picture relative to `root`, as a POSIX path, or None.

    A language without its own picture shares the English one.
    """
    for suffix in dict.fromkeys((language.suffix, ENGLISH.suffix)):
        for kind in BANNER_TYPES:
            candidate = BANNERS / f"{display_version(version)}{suffix}{kind}"
            if (Path(root) / candidate).is_file():
                return candidate.as_posix()
    return None


def banner_line(version, root=ROOT, language=ENGLISH):
    """The image line a language block opens with when the version has a banner, or None."""
    path = banner_path(version, root, language)
    return f"![{APPLICATION} {display_version(version)}]({path})" if path else None


def plain_paragraphs(path, root):
    """A developer's note as its paragraphs, each on one line with a blank line between them.

    The note is prose, so it may not open a heading, a list, a picture or the boundary
    marker, any of which would change how the section is read.
    """
    paragraphs = [" ".join(chunk.split()) for chunk in re.split(r"\n[ \t]*\n", path.read_text(encoding="utf-8"))]
    paragraphs = [paragraph for paragraph in paragraphs if paragraph]
    for paragraph in paragraphs:
        if paragraph.startswith(("#", "- ", "* ", "![", "**Full changelog**")) or "<!--" in paragraph:
            raise NotesError(f"The developer's note {path.relative_to(root).as_posix()} must be plain "
                             f"paragraphs, not {paragraph[:40]!r}")
    return "\n\n".join(paragraphs)


def developer_notes(version, root=ROOT):
    """The version's note from the developer in every language, one paragraph per line, or None.

    The note is all three files or none: a language without its own would read another's.
    """
    number = display_version(version)
    paths = {language.code: Path(root) / DEVELOPER_NOTES / f"{number}{language.suffix}.md" for language in LANGUAGES}
    present = {code for code, path in paths.items() if path.is_file()}
    if not present:
        return None
    if len(present) != len(paths):
        missing = ", ".join(paths[code].relative_to(root).as_posix() for code in paths if code not in present)
        raise NotesError(f"The developer's note of {number} is missing {missing}")
    notes = {code: plain_paragraphs(path, root) for code, path in paths.items()}
    require_translations(notes, f"developer's note of {number}")
    return notes


def install_footer(version, target=None, built_from=None):
    """The part of the release body that belongs to the web page, not to the app.

    The marker is the contract with the in-app updater: everything after it is
    download instructions the app already knows, so its "What's new" card stops there.

    `built_from` names the revision the image was built from. The build provenance
    attestation cannot: its SLSA predicate records the revision that triggered the
    workflow run, which for a CI-produced tag is the push that asked for the bump,
    not the bump commit the tag points at. This line is checkable —
    `git rev-parse <tag>^{commit}` must equal it.
    """
    image = dmg.image_name(display_version(version))
    tag = f"v{display_version(version)}"
    arch_label = "Intel Mac (x86_64)" if "x86_64" in image else "Apple silicon (arm64)"
    requirement = f"{arch_label}, macOS {target} or later." if target else f"{arch_label}."
    lines = [
        NOTES_END,
        "",
        "### Install",
        "",
        f"1. Download `{image}` and open it.",
        f"2. Drag {APPLICATION} onto the Applications folder in the window that opens. In-app updates",
        "   replace a copy in `/Applications` or `~/Applications` and nowhere else.",
        "3. Open it. The app is signed with the project's Developer ID and notarized by Apple, so it",
        "   opens on its first launch without a trip to System Settings.",
        "",
        "### Verify the download",
        "",
        "```sh",
        f"shasum -a 256 -c {image}.sha256",
        "```",
        "",
        requirement,
    ]
    if built_from:
        lines += ["", f"Built from `{tag}` at `{built_from}` (`git rev-parse {tag}^{{commit}}` must match)."]
    return "\n".join(lines)


def release_body(notes, release, built_from=None, compare=None):
    """What GitHub shows: the banner, English notes, the compare link, then the install footer.

    `compare` is the comparison the version's changelog heading links; notes recorded
    in the older layout carry it as a `**Full changelog**` line instead.
    The banner is read from the version's tag, because the page is not served from the
    repository; without a repository there is no address for it, and it is left out.
    """
    validated = require_localized_notes(notes, release.version).split(NOTES_END, 1)[0]
    english = language_blocks(validated)[ENGLISH.code]

    def published(match):
        if not release.repo:
            return ""
        address = f"https://raw.githubusercontent.com/{release.repo}/v{display_version(release.version)}/{match.group('path')}"
        return f"![{match.group('alt')}]({address})"

    english = BANNER.sub(published, english)
    parts = [f"### {ENGLISH.block}\n\n{english.strip()}"]
    if compare:
        parts.append(f"**Full changelog**: {compare}")
    else:
        parts.extend(line for line in validated.splitlines()
                     if line.startswith("**Full changelog**:") and line not in english.splitlines())
    parts.append(install_footer(release.version, deployment_target(), built_from))
    return "\n\n".join(parts) + "\n"


def render(release, collected, thanks=()):
    """The listed notes for one version: an English block of `####` categories, an
    internal-work count and the thanks line. The section heading carries the compare link."""
    grouped = group_changes(collected)
    parts = []
    for key, category in SECTIONS:
        entries = grouped.get(key)
        if not entries:
            continue
        heading = ENGLISH.headings[category]
        parts.append(f"#### {heading}\n\n" + "\n".join(bullet(entry, release.repo) for entry in entries))
    internal = len(grouped.get("internal", ()))
    if not parts:
        parts.append(ENGLISH.nothing_to_say(release.previous))
    elif internal:
        noun = "commit" if internal == 1 else "commits"
        parts.append(f"Plus {internal} documentation, test and tooling {noun}.")
    if thanks:
        parts.append(ENGLISH.thanks_line(thanks))
    return f"### {ENGLISH.block}\n\n" + "\n\n".join(parts).strip() + "\n"


# --- Written by the release-notes model ---------------------------------------------


def bullet_suffix(item, repo=None):
    """The issue and commit links a model-written bullet ends with."""
    closes = [number for entry in item.commits for number in closing_refs(f"{entry.subject}\n{entry.body}")]
    return link_suffix([entry.sha for entry in item.commits], closes, repo)


class Additions(NamedTuple):
    """What the script writes around the model's words: the banner line each language block
    opens with and its developer's note, both keyed by language code, and the logins every
    block thanks."""

    banners: Mapping = MappingProxyType({})
    developer: Mapping = MappingProxyType({})
    thanks: tuple = ()

    @classmethod
    def read(cls, version, root=ROOT):
        """The banner lines and the developer's note of `version` under `root`, thanking nobody yet."""
        return cls({language.code: banner_line(version, root, language) for language in LANGUAGES},
                   developer_notes(version, root) or {})


def render_language(language, notes, release, additions):
    """One language block: its banner, optional summary and developer's note, then `####`
    categories, or the empty line; then the thanks line when outside contributors are in the range."""
    code = language.code
    banner = additions.banners.get(code)
    note = additions.developer.get(code)
    parts = [banner] if banner else []
    if notes["summary"][code]:
        parts.append(notes["summary"][code])
    if note:
        parts.append(f"#### {language.developer_note}\n\n{note}")
    changes = len(parts)
    for key, _ in MODEL_SECTIONS:
        items = [f"{item.texts[code]}{bullet_suffix(item, release.repo)}" for item in notes[key] if item.texts[code]]
        if items:
            parts.append(f"#### {language.headings[key]}\n\n" + "\n".join(f"- {item}" for item in items))
    if len(parts) == changes and not notes["summary"][code]:
        parts.append(language.nothing_to_say(release.previous))
    if additions.thanks:
        parts.append(language.thanks_line(additions.thanks))
    return f"### {language.block}\n\n" + "\n\n".join(parts)


def render_model_notes(notes, release, additions=Additions()):
    """Trilingual notes: English, 简体中文, then 한국어; categories at `####`.

    `additions` holds the image line each block opens with, its developer's note and the
    logins every block thanks. Every bullet ends with the same issue and commit links in
    all three languages; the compare link belongs to the section heading.
    """
    parts = [render_language(language, notes, release, additions) for language in LANGUAGES]
    return "\n\n".join(parts).strip() + "\n"


class Sources(NamedTuple):
    """What a run reads besides its range: the repository, the model's transport, the
    environment and GitHub's record of each commit. Tests replace each; the command line
    keeps the defaults."""

    cwd: Path = ROOT
    transport: object = None
    environ: object = None
    lookup: object = None

    def commits(self, release):
        """`(Commit, Change)` for every commit of the release's range but CI's bump commit, newest first."""
        return list(release_commits(release.previous, release.revision, self.cwd))

    def thanks(self, release, entries):
        """The logins the release thanks for `entries`, looked up on GitHub when the run can."""
        return outside_contributors(entries, AuthorDirectory.for_repository(release.repo, self.environ, self.lookup))


def write_with_model(release, sources=Sources()):
    """Notes the release-notes model writes from the commits in the range. A range with
    no commits is reported in all three languages without a request. The model names
    each bullet's commits; their issue and commit links, and the thanks line, are added here."""
    entries = []
    available = []
    for entry, change in sources.commits(release):
        available.append(entry)
        entries.append((entry.short, " ".join(entry.subject.split()), entry.body, change.group == "internal"))
    additions = Additions.read(release.version, sources.cwd)
    if not entries:
        return render_model_notes(empty_notes(), release, additions)
    additions = additions._replace(thanks=sources.thanks(release, available))
    url, model, key = model_settings(sources.environ)
    payload = {
        "model": model,
        "max_tokens": MAX_TOKENS,
        "stream": True,
        "system": SYSTEM_PROMPT,
        "messages": [{"role": "user", "content": model_prompt(release.version, release.previous, entries)}],
    }
    text = streamed_text((sources.transport or stream)(url, key, payload))
    return render_model_notes(parse_notes(text, available), release, additions)


def notes_for(release, ai=False, sources=Sources()):
    if ai:
        return write_with_model(release, sources)
    pairs = sources.commits(release)
    thanks = sources.thanks(release, [entry for entry, _ in pairs])
    return render(release, [change for _, change in pairs], thanks)


def published_notes(release, changelog_text, day, ai=False, sources=Sources()):
    """Localized source notes and the changelog text the update manifest must carry.

    A recorded localized section is returned unchanged and the model is not called.
    A missing section is written once, with `--ai`, and inserted before the build.
    GitHub publishes its English part. English-only history and a `##` heading the
    app cannot parse are refused: neither is kept nor dropped.
    Returns `(notes, changelog_text, generated)`.
    """
    changelog = Changelog.parse(changelog_text or CHANGELOG_PREAMBLE).require_bundled(sources.cwd)
    recorded = changelog.notes(release.version)
    if recorded is not None:
        require_localized_notes(recorded, release.version)
        return recorded, changelog_text, False
    if not ai:
        raise NotesError(
            "Publishing needs localized notes. Listed notes are a developer preview; "
            "pass --ai, or record a ### English / ### 简体中文 / ### 한국어 section first."
        )
    notes = notes_for(release, ai=True, sources=sources)
    require_localized_notes(notes, release.version)
    entry = release.section(day, notes)
    updated = changelog.with_section(release.version, entry).require_bundled(sources.cwd)
    stored = updated.notes(release.version)
    if stored is None or stored.strip() != notes.strip():
        raise NotesError("Generated notes were not stored unchanged in the changelog")
    return stored, updated.text(), True


# --- CHANGELOG.md -------------------------------------------------------------------


def rebuild_changelog(repo=None, cwd=ROOT, recorded=""):
    """A whole changelog with a section for every version tag, newest first.

    A section `recorded` (the current changelog) already holds is kept word for word,
    so the model's notes survive; the others list their commits. A recorded `##`
    heading that is not `x.y.z` is refused, not dropped. It never calls the
    model: one request per tag would rewrite history nobody asked to change.
    """
    kept = {section.version: section.text.rstrip("\n") + "\n\n" for section in Changelog.parse(recorded or "").versioned()}
    tags = version_tags(cwd)
    if not tags:
        raise NotesError("No vx.y.z tags to build a changelog from.")
    body = CHANGELOG_PREAMBLE
    for position in range(len(tags) - 1, -1, -1):
        tag = tags[position]
        earlier = tags[position - 1] if position else None
        release = Release(tag, earlier, tag, repo)
        body += kept.get(version_key(tag)) or release.section(
            tag_date(tag, cwd), render(release, changes(earlier, tag, cwd)))
    return body.rstrip("\n") + "\n"


def resolve(args):
    """The release this invocation is about: its version, range and repository."""
    version = display_version(args.tag or current_version())
    revision = args.to or f"v{version}"
    repo = args.repository or repository()
    if args.previous is not None:
        earlier = args.previous or None
    else:
        earlier = previous_tag(version, revision)
    return Release(version, earlier, revision, repo)


def read_changelog():
    """CHANGELOG.md as it stands, or the preamble alone while there is none."""
    return CHANGELOG.read_text(encoding="utf-8") if CHANGELOG.exists() else CHANGELOG_PREAMBLE


class Draft(NamedTuple):
    """What one invocation delivers, and what its report line says about the notes: who
    wrote them (`origin`, empty for a listing) and where they came from (`source`) when
    that is not the release's range."""

    body: str
    origin: str = ""
    source: str | None = None


def rebuild(args):
    """--rebuild-changelog: every section of CHANGELOG.md from the version tags, keeping recorded ones."""
    if args.ai:
        raise NotesError("--rebuild-changelog never calls the model: it keeps recorded sections and lists the commits of the rest")
    if not args.apply:
        print(f"{MARK.step} Would rewrite {CHANGELOG.relative_to(ROOT)} from {len(version_tags())} tags; --apply writes it")
        return 0
    recorded = CHANGELOG.read_text(encoding="utf-8") if CHANGELOG.exists() else ""
    rebuilt = rebuild_changelog(args.repository or repository(), recorded=recorded)
    Changelog.parse(rebuilt).require_bundled()
    CHANGELOG.write_text(rebuilt, encoding="utf-8")
    print(f"{MARK.ok} Rewrote {CHANGELOG.relative_to(ROOT)} from {len(version_tags())} tags, keeping recorded sections")
    return 0


def release_page(args, release, day):
    """--release-body: the English part of the version's localized section, which is written
    into CHANGELOG.md first when it is missing."""
    notes, updated, generated = published_notes(release, read_changelog(), day, ai=args.ai)
    if generated:
        CHANGELOG.write_text(updated, encoding="utf-8")
        print(f"{MARK.ok} Wrote localized notes for {release.version} into {CHANGELOG.relative_to(ROOT)} before publish", file=sys.stderr)
    compare = Changelog.parse(updated).compare_link(release.version) or compare_url(release.previous, f"v{release.version}", release.repo)
    body = release_body(notes, release, args.built_from, compare)
    if generated:
        return Draft(body, "written once into CHANGELOG.md")
    return Draft(body, "reused from CHANGELOG.md", "its CHANGELOG.md section")


def changelog_section(args, release, day):
    """The version's section, written by the model with --ai and listed without it. With
    --changelog, CHANGELOG.md is checked before the notes are made and again with the
    section in place, which --apply writes."""
    changelog = Changelog.parse(read_changelog() or CHANGELOG_PREAMBLE)
    if args.changelog:
        changelog.require_bundled()
    notes = notes_for(release, ai=args.ai)
    body = release.section(day, notes)
    if args.changelog:
        require_localized_notes(notes, release.version)
        updated = changelog.with_section(release.version, body).require_bundled()
        if args.apply:
            CHANGELOG.write_text(updated.text(), encoding="utf-8")
            print(f"{MARK.ok} {CHANGELOG.relative_to(ROOT)}: {release.version} — {day}")
        else:
            print(f"{MARK.step} Would write {CHANGELOG.relative_to(ROOT)}: {release.version} — {day}; --apply writes it")
    return Draft(body, "written by the release-notes model" if args.ai else "")


def deliver(args, release, draft):
    """--output gets the draft and a report line on where its notes came from; without it the
    draft goes to stdout, unless --changelog asked for the section to be recorded."""
    if args.output:
        destination = Path(args.output)
        destination.parent.mkdir(parents=True, exist_ok=True)
        destination.write_text(draft.body, encoding="utf-8")
        source = draft.source or f"{release.previous or 'first release'}..{release.revision}"
        writer = f", {draft.origin}" if draft.origin else ""
        print(f"{MARK.ok} Notes for {release.version} ({source}{writer}): {destination}")
    elif not args.changelog:
        sys.stdout.write(draft.body)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--tag", help="Version being released; defaults to MARKETING_VERSION in project.yml.")
    parser.add_argument("--to", help="Revision the range ends at; defaults to the version's tag.")
    parser.add_argument("--previous", help="Tag the range starts after; empty string means the whole history.")
    parser.add_argument("--repository", help="owner/repo for commit and compare links; defaults to the origin remote.")
    parser.add_argument("--ai", action="store_true",
                        help=f"Have the release-notes model write English, Simplified Chinese and Korean (needs {API_KEY_VARIABLE}). Without it, commits are listed in English and are not published.")
    parser.add_argument("--release-body", action="store_true",
                        help="The release page: only the English notes from the localized CHANGELOG.md section (generated once when missing), its compare link and the install footer.")
    parser.add_argument("--built-from", help="Revision the disk image was built from; recorded in the footer.")
    parser.add_argument("--output", help="Write the notes here instead of stdout.")
    parser.add_argument("--changelog", action="store_true", help="Write this version's localized section into CHANGELOG.md.")
    parser.add_argument("--rebuild-changelog", action="store_true", help="Rewrite every section of CHANGELOG.md from the version tags, keeping recorded sections.")
    parser.add_argument("--apply", action="store_true", help="Write CHANGELOG.md; without it the planned change is only described.")
    args = parser.parse_args(argv)

    if args.rebuild_changelog:
        return rebuild(args)
    release = resolve(args)
    day = tag_date(f"v{release.version}") if args.to is None else date.today().isoformat()
    if args.changelog and not (args.apply or args.output):
        print(f"{MARK.step} Would write {CHANGELOG.relative_to(ROOT)}: {release.version} — {day}; --apply writes it")
        return 0
    command = release_page if args.release_body else changelog_section
    deliver(args, release, command(args, release, day))
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except NotesError as error:
        print(f"{markers().missing} {error}", file=sys.stderr)
        raise SystemExit(1)
