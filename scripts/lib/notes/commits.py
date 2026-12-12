"""The commits of a release, read from git.

Each commit is classified by the `type(scope): subject` convention docs/conventions.md
describes, and linked to the issues it closes and to itself on GitHub. A `Release` names
the version a run is about, the tag before it, the revision and the repository.
"""

from __future__ import annotations

from datetime import date
import re
import subprocess
from typing import NamedTuple

from lib.notes.versions import NotesError, VERSION_TAG, display_version, version_key
from lib.paths import ROOT

# `type(scope)!: subject`, the convention docs/conventions.md describes.
CONVENTIONAL = re.compile(r"^(?P<type>[a-z]+)(?:\((?P<scope>[^)]*)\))?(?P<breaking>!)?:[ \t]*(?P<subject>.+)$")
# The Version workflow's own commit; it describes the release, it is not part of it.
BUMP_COMMIT = re.compile(r"^chore: bump version to \d+\.\d+\.\d+$")
BREAKING_BODY = re.compile(r"^BREAKING[ -]CHANGE:", re.MULTILINE)

# GitHub's closing keywords followed by a same-repository issue: `Fixes #12`, `closes: #3`.
CLOSING_REF = re.compile(r"\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?):?[ \t]+#(\d+)\b", re.IGNORECASE)

# Where version headings link when no repository is known (no GitHub origin remote).
DEFAULT_REPOSITORY = "WallpaperMachine/WallpaperMachine"
REMOTE_SLUG = re.compile(r"(?:https://github\.com/|git@github\.com:)(?P<slug>[^/]+/[^/\s]+?)(?:\.git)?/?$")

# One bullet, one line: past this a subject is cut at a word boundary and the linked
# commit carries the rest.
SUBJECT_LIMIT = 140
# A commit's link text, conventional-changelog's short hash.
SHORT_HASH = 7

FIELD = "\x1f"
RECORD = "\x1e"

# Where a commit type is reported. A type that is absent is user-visible by
# default: an unrecognised commit is listed under "Other Changes", never hidden.
GROUPS = {
    "feat": "features",
    "fix": "fixes",
    "perf": "performance",
    "docs": "internal",
    "test": "internal",
    "tests": "internal",
    "chore": "internal",
    "ci": "internal",
    "build": "internal",
    "style": "internal",
    "refactor": "internal",
}


class Change(NamedTuple):
    """One commit, already classified for the section it belongs to.

    `sha` is the full hash when it comes from git; `closes` holds the issue numbers the
    commit message closes.
    """

    group: str
    scope: str
    subject: str
    sha: str
    closes: tuple = ()


class Commit(NamedTuple):
    """One commit of the range: full and abbreviated hash, subject, body and author address."""

    sha: str
    short: str
    subject: str
    body: str
    email: str = ""


def git(*args, cwd=ROOT):
    result = subprocess.run(["git", *map(str, args)], cwd=cwd, capture_output=True, text=True)
    if result.returncode != 0:
        raise NotesError(f"git {' '.join(map(str, args))} failed: {result.stderr.strip() or result.stdout.strip()}")
    return result.stdout


def repository(cwd=ROOT):
    """`owner/repo` from the GitHub origin remote, or None when there is no usable one."""
    try:
        url = git("config", "--get", "remote.origin.url", cwd=cwd).strip()
    except NotesError:
        return None
    match = REMOTE_SLUG.search(url)
    return match.group("slug") if match else None


def version_tags(cwd=ROOT):
    """Every `vx.y.z` tag, oldest version first."""
    tags = [tag for tag in git("tag", "--list", "v*", cwd=cwd).split() if VERSION_TAG.match(tag)]
    return sorted(tags, key=version_key)


def is_ancestor(candidate, revision, cwd=ROOT):
    result = subprocess.run(["git", "merge-base", "--is-ancestor", candidate, revision], cwd=cwd, capture_output=True, text=True)
    return result.returncode == 0


def previous_tag(version, revision, cwd=ROOT, tags=None):
    """The newest released version below `version` that `revision` descends from."""
    target = version_key(version)
    for tag in reversed(tags if tags is not None else version_tags(cwd)):
        if version_key(tag) >= target:
            continue
        if is_ancestor(tag, revision, cwd):
            return tag
    return None


def commits(previous, revision, cwd=ROOT):
    """A `Commit` for every non-merge commit in the range, newest first."""
    span = f"{previous}..{revision}" if previous else revision
    raw = git("log", "--no-merges", f"--format=%H{FIELD}%h{FIELD}%ae{FIELD}%s{FIELD}%b{RECORD}", span, cwd=cwd)
    for record in raw.split(RECORD):
        record = record.strip("\n")
        if not record:
            continue
        sha, short, email, subject, body = record.split(FIELD, 4)
        yield Commit(sha, short, subject, body, email)


def closing_refs(message):
    """Issue numbers a commit message closes with GitHub's keywords, ascending."""
    return tuple(sorted({int(number) for number in CLOSING_REF.findall(message or "")}))


def sentence(text):
    """A bullet reads as a sentence: no trailing period, leading capital, one line long.

    A commit message that ran to a paragraph would otherwise widen the whole section;
    the linked commit still carries every word.
    """
    text = " ".join(text.split()).rstrip(".").strip()
    if len(text) > SUBJECT_LIMIT:
        head = text[:SUBJECT_LIMIT].rsplit(" ", 1)[0].rstrip(",;:—-")
        text = f"{head}…"
    return text[:1].upper() + text[1:] if text else text


def classify(sha, subject, body=""):
    """The change a commit contributes, or None when it only records the release itself."""
    if BUMP_COMMIT.match(subject.strip()):
        return None
    closes = closing_refs(f"{subject}\n{body or ''}")
    match = CONVENTIONAL.match(subject.strip())
    if not match:
        return Change("other", "", sentence(subject), sha, closes)
    breaking = bool(match.group("breaking")) or bool(BREAKING_BODY.search(body or ""))
    group = "breaking" if breaking else GROUPS.get(match.group("type"), "other")
    return Change(group, (match.group("scope") or "").strip(), sentence(match.group("subject")), sha, closes)


def release_commits(previous, revision, cwd=ROOT):
    """`(Commit, Change)` for every commit of the range but CI's bump commit, newest first."""
    for entry in commits(previous, revision, cwd):
        change = classify(entry.sha, entry.subject, entry.body)
        if change is not None:
            yield entry, change


def changes(previous, revision, cwd=ROOT):
    return [change for _, change in release_commits(previous, revision, cwd)]


def issue_link(number, repo=None):
    return f"[#{number}](https://github.com/{repo}/issues/{number})" if repo else f"#{number}"


def commit_link(sha, repo=None):
    short = sha[:SHORT_HASH]
    return f"[{short}](https://github.com/{repo}/commit/{sha})" if repo else short


def link_suffix(shas, closes, repo=None):
    """What every bullet ends with, in every language: ` (closes [#N](…)) ([abc1234](…))`.

    The issues part appears only when one of the commits closes an issue.
    """
    suffix = ""
    issues = sorted(set(closes))
    if issues:
        suffix += " (" + ", ".join(f"closes {issue_link(number, repo)}" for number in issues) + ")"
    shas = list(dict.fromkeys(shas))
    if shas:
        suffix += " (" + ", ".join(commit_link(sha, repo) for sha in shas) + ")"
    return suffix


def compare_url(previous, tag, repo):
    """The comparison with the previous version, or the commit list of a first release."""
    if not repo:
        return None
    if previous:
        return f"https://github.com/{repo}/compare/{previous}...{tag}"
    return f"https://github.com/{repo}/commits/{tag}"


def tag_date(tag, cwd=ROOT):
    """The commit date of a tag, or today when the tag does not exist yet."""
    try:
        return git("log", "-1", "--format=%cs", tag, cwd=cwd).strip() or date.today().isoformat()
    except NotesError:
        return date.today().isoformat()


class Release(NamedTuple):
    """The version a run writes notes for, the tag its range starts after (None for the
    whole history), the revision the range ends at and the `owner/repo` its links point into."""

    version: str
    previous: str | None = None
    revision: str | None = None
    repo: str | None = None

    def heading(self, day):
        """`## [x.y.z](<compare link>) (YYYY-MM-DD)`, linking the comparison with `previous`."""
        number = display_version(self.version)
        url = compare_url(self.previous, f"v{number}", self.repo or DEFAULT_REPOSITORY)
        return f"## [{number}]({url}) ({day})"

    def section(self, day, body):
        return f"{self.heading(day)}\n\n{body.strip()}\n\n"
