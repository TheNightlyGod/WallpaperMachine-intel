"""The release-notes model: the prompt, the streamed request and the checks on the reply.

The model sits behind an Anthropic Messages API gateway; the key comes only from the
environment. A reply must carry the notes in every language and cite only commits of
the range, or the run stops before anything is written.
"""

from __future__ import annotations

import json
import os
import re
import time
from typing import NamedTuple
import urllib.error
import urllib.request

from lib.notes.commits import CONVENTIONAL, GROUPS
from lib.notes.languages import BY_CODE, MODEL_SECTIONS, require_translations
from lib.notes.versions import NotesError, display_version, version_key

# The release-notes model. Every setting but the key has a default; the key is a
# secret and only ever comes from the environment.
API_KEY_VARIABLE = "RELEASE_NOTES_API_KEY"
API_BASE_VARIABLE = "RELEASE_NOTES_API_BASE"
MODEL_VARIABLE = "RELEASE_NOTES_MODEL"
API_BASE = "https://sub2api.moraxcheng.me"
MODEL = "claude-opus-5-5"
# Cloudflare in front of the gateway refuses urllib's default agent (error 1010).
USER_AGENT = "WallpaperMachine-release-notes"
# Room for the notes and for any thinking the gateway turns on. The reply streams, so
# a slow answer never trips a proxy's time-to-first-byte limit; a quiet connection
# times out after READ_TIMEOUT and the whole reply after DEADLINE seconds, because the
# Version workflow holds its branch lock while it waits.
MAX_TOKENS = 32000
READ_TIMEOUT = 120
DEADLINE = 600
# What the model reads of each commit: user-visible commits bring their body, cut at
# BODY_LIMIT, until BODIES_BUDGET characters are spent; the rest bring their subject.
# A squash merge's body is read per commit it lists, each with its own BODY_LIMIT.
BODY_LIMIT = 1500
BODIES_BUDGET = 120_000
# A squash merge lists each of its commits as `* type(scope): subject`, then its body.
SQUASHED = re.compile(r"^\* (?=[a-z]+(?:\([^)]*\))?!?:)", re.MULTILINE)
# Trailers and the rule GitHub puts before a squash merge's own; they only spend the budget.
TRAILER = re.compile(r"^(?:(?:co-authored-by|signed-off-by|reviewed-by|claude-session):.*|-{3,}[ \t]*)$",
                     re.IGNORECASE | re.MULTILINE)

SYSTEM_PROMPT = """\
You are the release editor for WallpaperMachine, a native macOS app for Apple silicon \
that plays Wallpaper Engine scene, video and web wallpapers on the desktop and, \
experimentally, the lock screen. Its control panel manages the wallpaper library, \
browses and downloads Steam Workshop items and holds the settings. The panel ships \
in English, Simplified Chinese (简体中文) and Korean (한국어).

You turn the commits of one release into the notes users read on the GitHub release \
page, in CHANGELOG.md and in the app's update window. Write each note three times: \
once in English, once in Simplified Chinese, once in Korean. All three say the same thing.

Rules:
- Write for people who use the app, not for its developers: what they can do now, \
what works better, what no longer goes wrong. No code identifiers, file or class \
names, commit hashes, test names or internal jargon. Lead with the benefit and name \
the thing the user sees (a wallpaper, a window, a setting), in the active voice: \
"Text layers now show their outline and shadow", not "Implemented text outline \
rendering". Do not open several bullets in a row with the same words.
- Report only what the commits support. Never invent features, numbers, platforms or \
dates. Leave a change out when you cannot tell whether users would notice it.
- Leave out purely internal work: documentation, tests, CI, refactoring, build \
tooling and verification records.
- One bullet per user-visible change, in all three languages. Merge commits that describe \
the same change. When many commits fix or extend one area (for example text layers, \
particles or lighting in scenes), write one bullet for the area that names what users \
will see, not one per commit; keep each section to about 15 bullets, so a long \
release reads in a few minutes. The chinese and korean strings \
of a bullet are the english string's equivalents, not summaries of different changes \
and not copies of the English or of each other.
- Each string is one plain sentence, at most 30 words, with no trailing period and no \
Markdown, links or emoji. chinese is Simplified Chinese, not Traditional, not a \
romanization, and not English with a character added; write it the way a Chinese \
Mac app would, not word for word. korean is natural Korean in Hangul, not Chinese, \
romanization or English with a Hangul character added. Order each list by how much \
it matters to users. Keep product names (WallpaperMachine, Wallpaper \
Engine, Steam, Workshop, pixiv, macOS) as they are.
- Name places in the app the way the panel does (English / Chinese / Korean): \
Settings / 设置 / 설정, General / 通用 / 일반, Appearance / 外观 / 화면 모드, \
Performance / 性能 / 성능, Playback / 播放 / 재생, Library & Steam / 壁纸库与 Steam / 보관함 및 Steam, \
Library / 壁纸库 / 보관함, Steam Workshop / Steam 创意工坊 / Steam 창작마당, \
Collections / 合集 / 컬렉션, Now Playing / 正在播放 / 지금 재생 중, \
Downloads / 下载 / 다운로드, About / 关于 / 정보, Lock screen / 锁定屏幕 / 잠금 화면.
- highlights: only when the user turn says this is a feature release, the three to \
five changes that define it, most important first, each one sentence a user would \
repeat to a friend. A highlight may sum up several bullets of the other sections, \
which still list those changes. Otherwise an empty list.
- breaking: changes that make users act or take away behaviour they relied on. new: \
things users can do that they could not before. improved: faster, smoother or \
clearer behaviour, performance included. fixed: problems that no longer happen, \
described by what the user saw. A section is the same length in all three languages.
- summary: one or two sentences on what the release means for users, its theme \
first, in all three languages, or empty strings in all three when the lists say it all. Never \
fill only some languages. Do not list the changes again.
- Claims: never claim energy, battery or power savings, even when a commit measured \
less work. Never call anything fully supported or fully compatible. Keep \
"optional", "experimental" or "off by default" on opt-in features such as content \
pacing, on-demand scene idle and drawing only the visible part of cropped scenes, \
and on the animated lock screen. Native Metal is \
the only scene renderer, not an option, and the app's own video players are the \
only way a video wallpaper plays (a format they cannot play is refused with its \
format named), not an option either. Every language keeps \
the same qualifier: optional / 可选 / 선택 사항, experimental / 实验性 / 실험적, \
off by default / 默认关闭 / 기본적으로 꺼짐.
- commits: every bullet names the commits it describes, by the short hash each commit \
line of the user turn starts with, at least one. A bullet that merges several commits \
names all of them. Name only commits of this release. The summary names none.

Reply with only a JSON object, no prose and no code fence, with exactly these keys:
{"summary": {"english": string, "chinese": string, "korean": string}, "highlights": [BULLET], "breaking": [BULLET], "new": [BULLET], "improved": [BULLET], "fixed": [BULLET]}
where each BULLET is {"english": string, "chinese": string, "korean": string, "commits": [string]}.
Use an empty list for a section with nothing in it. Do not write headings, links, \
issue numbers or hashes into the text; the script adds them from commits."""


class Bullet(NamedTuple):
    """One model-written change: its text per language and the commits it describes."""

    texts: dict
    commits: tuple


def model_settings(environ=None):
    """`(messages URL, model, key)`; a missing key stops the run before any request."""
    environ = os.environ if environ is None else environ
    key = environ.get(API_KEY_VARIABLE, "").strip()
    if not key:
        raise NotesError(f"{API_KEY_VARIABLE} is not set; --ai needs the release-notes model's key (docs/release.md)")
    base = (environ.get(API_BASE_VARIABLE, "").strip() or API_BASE).rstrip("/")
    url = base + ("/messages" if base.endswith("/v1") else "/v1/messages")
    return url, environ.get(MODEL_VARIABLE, "").strip() or MODEL, key


def body_parts(body):
    """`(text, [(subject, body, internal), ...])`: a commit body without its trailers.

    A squash merge's body lists the commits it merged, each as a `* type(scope): subject`
    line followed by that commit's body; those come back one by one, and `text` is what
    precedes the first. Any other body is all `text`.
    """
    def tidy(text):
        return re.sub(r"\n{3,}", "\n\n", text).strip()

    text, *squashed = SQUASHED.split(TRAILER.sub("", body))
    parts = []
    for part in squashed:
        subject, _, rest = part.partition("\n")
        subject = " ".join(subject.split())
        match = CONVENTIONAL.match(subject)
        parts.append((subject, tidy(rest), bool(match) and GROUPS.get(match.group("type")) == "internal"))
    return tidy(text), parts


def is_feature_release(version, previous=None):
    """The first release of a minor or major version, the ones that get highlights.

    That is `x.y.0`, or a later patch whose notes start below `x.y`: one that replaces an
    `x.y.0` that was tagged but never published, so nobody saw that version's highlights.
    """
    major, minor, patch = version_key(version)
    if patch == 0:
        return True
    return previous is not None and version_key(previous)[:2] < (major, minor)


class BodyBudget:
    """The room one prompt has left for commit bodies.

    A body is cut at BODY_LIMIT before it is charged, and one that starts while any room
    is left is read whole, so the bodies of a prompt can pass BODIES_BUDGET by one body.
    """

    def __init__(self, remaining):
        self.remaining = remaining

    def lines(self, text, indent):
        """The rows of a body behind `indent`; none for an empty body or a spent budget."""
        if not text or self.remaining <= 0:
            return []
        if len(text) > BODY_LIMIT:
            text = text[:BODY_LIMIT].rstrip() + "…"
        self.remaining -= len(text)
        return [f"{indent}{row}".rstrip() for row in text.splitlines()]


def commit_lines(entry, budget):
    """One commit of the prompt: its hash and subject, then its body, or the commits a
    squash merge lists, each with its own body. Internal work brings its subject only."""
    sha, subject, body, internal = entry
    lines = [f"* {sha} {subject}"]
    if internal:
        return lines
    text, squashed = body_parts(body)
    lines += budget.lines(text, "    ")
    for part_subject, part_body, part_internal in squashed:
        lines.append(f"    * {part_subject}")
        if not part_internal:
            lines += budget.lines(part_body, "      ")
    return lines


def model_prompt(version, previous, entries):
    """The user turn: the release, then its commits newest first.

    `entries` holds `(short hash, subject, body, internal)`; the model cites the hash.
    Internal commits bring only their
    subject, which is enough to leave them out; the others bring their body too, cut
    at BODY_LIMIT, until BODIES_BUDGET characters of bodies are spent. A squash merge
    brings every commit it lists the same way, so a long one loses none of them.
    """
    since = f"since {previous}" if previous else "from the start of the history"
    noun = "commit" if len(entries) == 1 else "commits"
    lines = [f"WallpaperMachine {display_version(version)}: {len(entries)} {noun} {since}, newest first."]
    if is_feature_release(version, previous):
        lines.append("This is a feature release: write its highlights.")
    else:
        lines.append("This is a patch release: leave highlights empty.")
    lines.append("")
    budget = BodyBudget(BODIES_BUDGET)
    for entry in entries:
        lines += [*commit_lines(entry, budget), ""]
    return "\n".join(lines).rstrip() + "\n"


def refusal(error):
    """What the gateway answered a refused request with: its own message, or the start of the body."""
    detail = error.read().decode("utf-8", errors="replace").strip()
    try:
        return json.loads(detail)["error"]["message"]
    except (ValueError, KeyError, TypeError):
        return detail[:300]


def stream(url, key, payload):
    """POST a streaming Messages API request; the server-sent event lines of the reply."""
    request = urllib.request.Request(url, data=json.dumps(payload).encode(), method="POST", headers={
        "content-type": "application/json",
        "accept": "text/event-stream",
        "anthropic-version": "2023-06-01",
        "x-api-key": key,
        "user-agent": USER_AGENT,
    })
    started = time.monotonic()
    try:
        with urllib.request.urlopen(request, timeout=READ_TIMEOUT) as response:
            for raw in response:
                if time.monotonic() - started > DEADLINE:
                    raise NotesError(f"The release-notes model had not finished after {DEADLINE} seconds")
                yield raw.decode("utf-8", errors="replace").rstrip("\r\n")
    except urllib.error.HTTPError as error:
        raise NotesError(f"The release-notes model refused the request (HTTP {error.code}): {refusal(error)}") from None
    except (urllib.error.URLError, OSError) as error:
        raise NotesError(f"Could not reach the release-notes model at {url}: {getattr(error, 'reason', error)}") from None


def failure(event):
    """What an error event of the reply says went wrong: its error's message, else the error's
    type, else the whole event."""
    error = event.get("error") or {}
    return error.get("message") or error.get("type") or event


def events(lines):
    """The events of a server-sent reply: the JSON of every `data:` line but the closing `[DONE]`.
    An error event stops the run with what it says went wrong."""
    for line in lines:
        if not line.startswith("data:"):
            continue
        data = line[5:].strip()
        if data == "[DONE]":
            continue
        try:
            event = json.loads(data)
        except ValueError:
            raise NotesError(f"The release-notes model sent an unreadable event: {data[:120]!r}") from None
        if event.get("type") == "error":
            raise NotesError(f"The release-notes model failed: {failure(event)}")
        yield event


def streamed_text(lines):
    """The text of a streamed Messages API reply. Thinking blocks and pings are skipped;
    an error event or a reply cut off at the token limit stops the run."""
    text = []
    stop = None
    for event in events(lines):
        kind = event.get("type")
        if kind == "content_block_delta" and event.get("delta", {}).get("type") == "text_delta":
            text.append(event["delta"].get("text", ""))
        elif kind == "message_delta":
            stop = event.get("delta", {}).get("stop_reason") or stop
    if stop == "max_tokens":
        raise NotesError(f"The release-notes model ran out of its {MAX_TOKENS} output tokens before it finished")
    return "".join(text)


def plain_line(text):
    """One line of prose: whitespace collapsed, no list or heading marker. The
    release-notes boundary comment would end the in-app card early, so HTML comments
    are refused."""
    line = re.sub(r"^(?:[-*•]|#+)\s+", "", " ".join(text.split()))
    if "<!--" in line or "-->" in line:
        raise NotesError(f"The release-notes model wrote an HTML comment into the notes: {line[:120]!r}")
    return line


def language_text(value, label):
    """One required string. A missing or non-text language stops the run."""
    if not isinstance(value, str):
        raise NotesError(f"The release-notes model's {label} is not text")
    return plain_line(value)


def parse_translations(value, label, extra=()):
    """A language-keyed string object, or None when all three translations are empty.

    `extra` names the other keys the object must carry; they are not read here.
    """
    if not isinstance(value, dict) or set(value) != set(BY_CODE) | set(extra):
        fields = "english, chinese and korean text" + "".join(f" and {name}" for name in extra)
        raise NotesError(f"The release-notes model's {label} must be {fields}")
    texts = {code: language_text(value[code], f"{label}.{code}").rstrip(".。") for code in BY_CODE}
    if not any(texts.values()):
        return None
    require_translations(texts, label)
    return texts


def resolve_citation(cited, available, label):
    """The one commit of `available` whose hash starts with `cited`; a value that is no hash,
    or a hash that matches no commit or more than one, stops the run."""
    prefix = cited.strip().lower() if isinstance(cited, str) else ""
    if not re.fullmatch(r"[0-9a-f]{4,40}", prefix):
        raise NotesError(f"The release-notes model's {label}.commits holds {cited!r}, not a commit hash")
    matches = [entry for entry in available if entry.sha.lower().startswith(prefix)]
    if len(matches) != 1:
        problem = "matches no commit of this release" if not matches else "names more than one commit"
        raise NotesError(f"The release-notes model's {label}.commits: {cited!r} {problem}")
    return matches[0]


def cited_commits(value, available, label):
    """The commits a bullet names, resolved against the range, in the order given.

    Each entry is a hash prefix of a commit in `available`; an empty or non-list value
    stops the run. A commit named twice is kept once, where it was first named.
    """
    if not isinstance(value, list) or not value:
        raise NotesError(f"The release-notes model's {label}.commits must list the commits the bullet describes")
    resolved = []
    for cited in value:
        commit = resolve_citation(cited, available, label)
        if commit not in resolved:
            resolved.append(commit)
    return tuple(resolved)


def decode_reply(text):
    """The JSON object the model replied with, in a code fence or not, holding nothing but
    the summary and the sections."""
    reply = text.strip()
    fenced = re.fullmatch(r"```(?:json)?\s*(.*?)\s*```", reply, re.DOTALL)
    if fenced:
        reply = fenced.group(1)
    try:
        data = json.loads(reply)
    except ValueError:
        raise NotesError(f"The release-notes model did not reply with JSON: {text.strip()[:200]!r}") from None
    keys = {"summary", *(key for key, _ in MODEL_SECTIONS)}
    if not isinstance(data, dict) or set(data) - keys:
        raise NotesError(f"The release-notes model replied with unexpected fields: {text.strip()[:200]!r}")
    return data


def parse_bullets(key, items, available):
    """The bullets of one section, each with the commits it cites. A bullet whose
    translations are all empty is left out, after its citations are checked."""
    if not isinstance(items, list):
        raise NotesError(f"The release-notes model's {key!r} is not a list of translated bullets")
    bullets = []
    for index, item in enumerate(items):
        label = f"{key}[{index}]"
        translations = parse_translations(item, label, extra=("commits",))
        cited = cited_commits(item["commits"], available, label)
        if translations:
            bullets.append(Bullet(translations, cited))
    return bullets


def parse_notes(text, available=()):
    """The model's JSON reply as language-keyed summary and section bullets, checked.

    Missing sections are empty. Summary and every bullet require English, Simplified
    Chinese and Korean strings; a missing language or incorrect script stops the run.
    Every bullet names the commits of `available` it describes.
    """
    data = decode_reply(text)
    parsed = parse_translations(data.get("summary"), "summary")
    notes = {"summary": parsed or {code: "" for code in BY_CODE}}
    for key, _ in MODEL_SECTIONS:
        notes[key] = parse_bullets(key, data.get(key) or [], available)
    return notes


def empty_notes():
    return {"summary": {code: "" for code in BY_CODE}, **{key: [] for key, _ in MODEL_SECTIONS}}
