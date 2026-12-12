#!/usr/bin/env python3
"""Show whether a change lowered CodeScene's code health for the files it touches.

Every selected file is scored by one `cs review` call and compared with the committed baseline,
`scripts/code_health_baseline.json`, which lists only the files below 9.0, each with its score
rounded down to one decimal. The ratchet:

* a file in the baseline may not score lower than its entry;
* a file outside the baseline may not score below 9.0;
* a file CodeScene gives no score (nothing scorable in it) is ignored.

Selection. By default the files this change touches: tracked files that differ from the merge
base with `--base` (committed, staged and unstaged changes) plus untracked files, narrowed to
first-party source (`SOURCE_ROOTS`, `SOURCE_SUFFIXES`, minus what `.ignore` hides). `PATH...` reviews
exactly those files; `--all` every tracked first-party source file (about 20 seconds here). Only
`PATH...` can select a file that is gone from the working tree, whether or not its deletion is staged.

Report-only by default: findings are warnings and the exit status is 0. `--enforce` exits 1 on a
file below the ratchet, on a file that could not be reviewed, and when the check could not run at
all (`cs` not installed, not signed in or failing; git failing): an incomplete check is never a
pass. `--update-baseline` rewrites the entries of the reviewed files, drops an entry at 9.0 or
above and the entry of a file that no longer exists, and keeps the file sorted, so a change's gain
is a small diff of it. The full result is `report.json` in `artifacts/code-health/<run>/`.

It needs the CodeScene CLI, signed in, so `scripts/test.py` does not run it. Test code is scored
with the rule sets in `.codescene/code-health-rules.json`. See docs/testing/README.md.
"""
import argparse
from collections import Counter
from dataclasses import dataclass
from datetime import datetime
from decimal import ROUND_FLOOR, Decimal
import json
import os
from pathlib import Path, PurePosixPath
import re
import subprocess
from typing import NamedTuple

from lib.glyphs import markers
from lib.paths import CODE_HEALTH_ARTIFACTS, ROOT

MARK = markers()
BASELINE = "scripts/code_health_baseline.json"
# First-party source: these top-level directories and extensions, minus what the search ignore file hides.
SOURCE_ROOTS = ("App", "Extension", "Renderer", "Shared", "Tests", "scripts")
SOURCE_SUFFIXES = frozenset({".swift", ".rs", ".cpp", ".hpp", ".h", ".c", ".m", ".mm", ".py"})
SEARCH_IGNORE = ".ignore"
# One call for every file: NUL-separated paths on stdin, one JSON object per file on stdout.
REVIEW = ("cs", "review", "--file-list", "-", "--null", "--output-format", "jsonl")
HEALTHY = Decimal("9.0")  # a file outside the baseline may not score below this
STEP = Decimal("0.1")  # the precision of a baseline entry, and the gain that asks for an update
MESSAGE_LIMIT = 200
# A precaution for what cs says about a failure: a run of 32 or more letters, digits or +/=_- is masked
# before the message is printed or stored. A shorter credential, or one broken by another character, is not.
TOKEN_LIKE = re.compile(r"[A-Za-z0-9+/=_-]{32,}")


class ToolError(Exception):
    """The check could not run; the message is the reason the verdict gives."""


def run_command(command, cwd=None, env=None, input=None):
    """Run a command and capture what it prints; a missing executable raises `FileNotFoundError`."""
    return subprocess.run(list(map(str, command)), cwd=cwd, env=env, input=input, capture_output=True,
                          text=True, encoding="utf-8", errors="replace")


def first_line(text):
    """The first line of a tool's message, cut to fit a status line."""
    return next(iter(text.strip().splitlines()), "")[:MESSAGE_LIMIT]


def shown(message, root):
    """What cs said, as the check prints and stores it: paths relative to the checkout, every
    `TOKEN_LIKE` run masked (before the cut, so the cut cannot leave part of one), then one short line."""
    return first_line(TOKEN_LIKE.sub("[masked]", message.replace(f"{root}/", "")))


@dataclass(frozen=True)
class Check:
    """One run: the tree it reads, what was asked, how tools are started and where the report goes."""

    root: Path
    options: argparse.Namespace
    runner: object  # run_command, or a stand-in under test
    output: Path

    @property
    def baseline(self):
        return self.root / BASELINE

    def run(self, command, **extra):
        """Run a tool in the repository; a tool that cannot start is why the check did not run."""
        try:
            return self.runner(command, cwd=self.root, **extra)
        except FileNotFoundError:
            raise ToolError(f"{command[0]} is not installed (or not on PATH)") from None
        except OSError as error:
            raise ToolError(f"{command[0]} could not be started: {error.strerror or error}") from None

    def git(self, *arguments):
        """What a git command prints; a failing one is why the check did not run."""
        completed = self.run(["git", *arguments])
        if completed.returncode != 0:
            raise ToolError(f"git {arguments[0]} exited with status {completed.returncode}: "
                            f"{first_line(completed.stderr)}")
        return completed.stdout

    def listed(self, *arguments):
        """The paths a git command lists with `-z`."""
        return [path for path in self.git(*arguments).split("\0") if path]


# ---------------------------------------------------------------------------
# Selection
# ---------------------------------------------------------------------------
class Selection(NamedTuple):
    """The files to review, repository-relative and sorted, and how they were chosen."""

    paths: list
    scope: str


def is_source(path):
    """First-party source by top-level directory and extension."""
    return path.split("/", 1)[0] in SOURCE_ROOTS and PurePosixPath(path).suffix in SOURCE_SUFFIXES


def named_files(check):
    """The command-line paths, as the repository-relative paths cs and the baseline use."""
    paths = set()
    for argument in check.options.paths:
        try:
            paths.add(Path(argument).resolve().relative_to(check.root).as_posix())
        except ValueError:
            raise ToolError(f"{argument} is outside the repository") from None
    return Selection(sorted(paths), "the named files")


def first_party(check, candidates, ignore):
    """The candidates that are first-party source and that the search ignore file does not hide, sorted."""
    hidden = check.listed("ls-files", "-z", "--cached", "--ignored", *ignore) if ignore else []
    return sorted({path for path in candidates if is_source(path)} - set(hidden))


def select(check):
    """Choose the files: the named ones, every first-party source file, or the ones this change touches."""
    options = check.options
    if options.paths:
        return named_files(check)
    # git applies the patterns itself; it rejects a file that does not exist.
    ignore = [f"--exclude-from={SEARCH_IGNORE}"] if (check.root / SEARCH_IGNORE).is_file() else []
    if options.all:
        # The index still lists a file deleted without staging it, and there is nothing of it left to review.
        present = set(check.listed("ls-files", "-z")) - set(check.listed("ls-files", "-z", "--deleted"))
        return Selection(first_party(check, present, ignore), "every tracked first-party source file")
    merge_base = check.git("merge-base", options.base, "HEAD").strip()
    touched = (check.listed("diff", "--name-only", "-z", "--diff-filter=d", merge_base)
               + check.listed("ls-files", "-z", "--others", "--exclude-standard", *ignore))
    return Selection(first_party(check, touched, ignore),
                     f"changed since {merge_base[:8]}, the merge base with {options.base}")


# ---------------------------------------------------------------------------
# Review
# ---------------------------------------------------------------------------
class Review(NamedTuple):
    """What cs said: its JSON object for each file it reviewed, a reason for each it could not."""

    reviewed: dict
    failed: dict

    @property
    def scores(self):
        return {path: entry["score"] for path, entry in self.reviewed.items()}


def parse_review(text):
    """Read `cs review --output-format jsonl`: an object per file with a score (null: nothing scorable) or an error."""
    reviewed, failed = {}, {}
    for line in text.splitlines():
        try:
            entry = json.loads(line)
        except ValueError:
            continue
        path = entry.get("path") if isinstance(entry, dict) else None
        if not isinstance(path, str):
            continue
        if "error" in entry:
            failed[path] = str(entry["error"])
        elif isinstance(entry.get("score", ""), (int, float, type(None))):
            reviewed[path] = entry
    return Review(reviewed, failed)


def review(check, selection):
    """Score the selected files with one cs call; nothing usable back means the check did not run."""
    paths = selection.paths
    if not paths:
        return Review({}, {})
    print(f"{MARK.step} Reviewing {len(paths)} file(s) with cs review: {selection.scope}", flush=True)
    completed = check.run(REVIEW, env={**os.environ, "CS_DISABLE_VERSION_CHECK": "1"},
                          input="".join(f"{path}\0" for path in paths))
    found = parse_review(completed.stdout)
    if not found.reviewed and not found.failed:
        said = shown(completed.stderr, check.root)
        raise ToolError(f"cs exited with status {completed.returncode}"
                        + (f": {said}" if said else " and returned no result"))
    failed = {path: shown(found.failed.get(path, "cs returned no result for this file"), check.root)
              for path in paths if path not in found.reviewed}
    return Review({path: found.reviewed[path] for path in paths if path in found.reviewed}, failed)


# ---------------------------------------------------------------------------
# The ratchet
# ---------------------------------------------------------------------------
def exact(number):
    """A score as the decimal it is written as, so 8.95 compares and rounds as 8.95."""
    return Decimal(str(number))


def floor_tenth(score):
    """A score rounded down to one decimal: the value a baseline entry holds."""
    return float(exact(score).quantize(STEP, rounding=ROUND_FLOOR))


def judge(entry, score):
    """Where a reviewed file stands; `entry` is its baseline entry, None outside the baseline."""
    if score is None:
        return "unscored"
    if entry is None:
        return "healthy" if exact(score) >= HEALTHY else "new-low"
    if exact(score) < exact(entry):
        return "regressed"
    return "improved" if exact(score) >= exact(entry) + STEP else "unchanged"


class Standing(NamedTuple):
    """One reviewed file against the ratchet."""

    path: str
    score: float | None
    entry: float | None
    outcome: str


BREAKS = ("regressed", "new-low")
# What the terminal says about a file, by outcome; a file with any other outcome prints nothing.
MOVED = {
    "regressed": "{score} is below its baseline {entry}",
    "new-low": "{score} is below 9.0 and the file is not in the baseline",
    "improved": "{score}, up from its baseline {entry}",
}


def compare(baseline, scores):
    """Every reviewed file against the ratchet, by path."""
    return [Standing(path, score, baseline.get(path), judge(baseline.get(path), score))
            for path, score in sorted(scores.items())]


def read_baseline(path):
    """The committed baseline, path to lowest allowed score; no file means no entries."""
    if not path.is_file():
        return {}
    try:
        baseline = json.loads(path.read_text(encoding="utf-8"))
    except ValueError as error:
        raise ToolError(f"{BASELINE} is not valid JSON: {error}") from None
    if not isinstance(baseline, dict) or not all(isinstance(entry, (int, float)) for entry in baseline.values()):
        raise ToolError(f"{BASELINE} does not map file paths to scores")
    return baseline


def updated_baseline(baseline, scores, stale):
    """The baseline after a run. A reviewed file takes its score rounded down, or leaves at 9.0 and
    above or without a score; a `stale` entry (its file is gone) leaves; the rest stay. Sorted."""
    result = {path: entry for path, entry in baseline.items() if path not in stale}
    for path, score in scores.items():
        if score is None or exact(score) >= HEALTHY:
            result.pop(path, None)
        else:
            result[path] = floor_tenth(score)
    return dict(sorted(result.items()))


def write_baseline(path, before, after):
    """Write the baseline; returns how many entries were raised, lowered, added and removed."""
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(after, indent=2) + "\n", encoding="utf-8")
    kept = [name for name in after if name in before]
    return {"raised": sum(after[name] > before[name] for name in kept),
            "lowered": sum(after[name] < before[name] for name in kept),
            "added": len(after) - len(kept), "removed": len(before) - len(kept)}


# ---------------------------------------------------------------------------
# Verdict
# ---------------------------------------------------------------------------
class Summary(NamedTuple):
    """The numbers the verdict is computed from."""

    reviewed: int = 0
    unscored: int = 0
    breaks: int = 0  # below their baseline entry, or below 9.0 outside the baseline
    improved: int = 0
    unchecked: int = 0  # selected files cs could not review


class Verdict(NamedTuple):
    """The last line of a run and its exit status."""

    mark: str  # the Markers field that leads the line
    text: str
    status: int


def verdict(summary, enforce, not_run=""):
    """Decide the last line and the exit status. Report-only always exits 0; `enforce` fails anything
    but a clean, complete run. `not_run` is why the check could not run at all."""
    if not_run:
        return Verdict("missing", f"code health not checked: {not_run}", int(enforce))
    selected = summary.reviewed + summary.unchecked
    if not selected:
        return Verdict("ok", "code health: no first-party source file to review", 0)
    text = (f"code health{' incomplete' if summary.unchecked else ''}: {summary.reviewed} of {selected} file(s) "
            f"reviewed, {summary.breaks} below the ratchet, {summary.improved} improved, "
            f"{summary.unscored} without a score")
    if not summary.breaks and not summary.unchecked:
        return Verdict("ok", text, 0)
    if enforce:
        return Verdict("missing", text, 1)
    return Verdict("warn", f"{text} (report-only; pass --enforce to fail)", 0)


# ---------------------------------------------------------------------------
# One run
# ---------------------------------------------------------------------------
class Result(NamedTuple):
    """What a run found, for the terminal and for report.json."""

    scope: str
    standings: list
    review: Review
    stale: list  # baseline entries whose file is gone
    rewritten: dict | None  # how --update-baseline moved the baseline, None when it was not asked for

    def summary(self):
        outcomes = Counter(standing.outcome for standing in self.standings)
        return Summary(len(self.standings), outcomes["unscored"], sum(outcomes[name] for name in BREAKS),
                       outcomes["improved"], len(self.review.failed))


def examine(check):
    """The stages in order: baseline, selection, review, ratchet and, when asked, the baseline update."""
    baseline = read_baseline(check.baseline)
    selection = select(check)
    found = review(check, selection)
    scores = found.scores
    stale = [path for path in baseline if not (check.root / path).is_file()]
    rewritten = None
    if check.options.update_baseline:
        rewritten = write_baseline(check.baseline, baseline, updated_baseline(baseline, scores, stale))
    return Result(selection.scope, compare(baseline, scores), found, stale, rewritten)


def baseline_line(result):
    """What happened to the baseline, or what should; None when it already says what the tree does."""
    if result.rewritten is not None:
        moved = ", ".join(f"{count} {change}" for change, count in result.rewritten.items() if count)
        return f"{BASELINE}: {moved or 'already up to date'}"
    improved, stale = result.summary().improved, len(result.stale)
    reasons = [reason for count, reason in ((improved, f"{improved} file(s) improved by 0.1 or more"),
                                            (stale, f"{stale} file(s) in the baseline are gone"))
               if count]
    return f"{'; '.join(reasons)}: record it with --update-baseline" if reasons else None


def announce(result, enforce):
    """Print a line per file that moved, broke the ratchet or could not be reviewed, then the baseline's state."""
    finding = MARK.missing if enforce else MARK.warn
    for standing in result.standings:
        if standing.outcome in MOVED:
            said = MOVED[standing.outcome].format(score=standing.score, entry=standing.entry)
            print(f"{finding if standing.outcome in BREAKS else MARK.ok} {standing.path}: {said}")
    for path, reason in sorted(result.review.failed.items()):
        print(f"{MARK.missing} {path}: {reason}")
    line = baseline_line(result)
    if line:
        print(f"{MARK.step} {line}")


def write_report(check, result, outcome):
    """Write report.json: the verdict, the counts and every reviewed file with what cs found in it."""
    report = {
        "generated": datetime.now().isoformat(timespec="seconds"),
        "selection": result.scope,
        "enforce": check.options.enforce,
        "verdict": outcome.text,
        "exit": outcome.status,
        "summary": result.summary()._asdict(),
        "baseline": BASELINE,
        "baseline_rewritten": result.rewritten,
        "stale_baseline_entries": result.stale,
        "files": [{"path": standing.path, "score": standing.score, "baseline": standing.entry,
                   "outcome": standing.outcome, "review": result.review.reviewed[standing.path].get("review", [])}
                  for standing in result.standings],
        "not_reviewed": result.review.failed,
    }
    check.output.mkdir(parents=True, exist_ok=True)
    path = check.output / "report.json"
    path.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    return path.relative_to(check.root).as_posix() if path.is_relative_to(check.root) else str(path)


def run_checks(check):
    """Run the stages, print the findings and the verdict, write the report. Returns the exit status."""
    enforce = check.options.enforce
    try:
        result = examine(check)
    except ToolError as error:
        outcome = verdict(Summary(), enforce, not_run=str(error))
        print(f"{getattr(MARK, outcome.mark)} {outcome.text}")
        return outcome.status
    announce(result, enforce)
    outcome = verdict(result.summary(), enforce)
    print(f"{getattr(MARK, outcome.mark)} {outcome.text}; report: {write_report(check, result, outcome)}")
    return outcome.status


def main(argv=None, runner=run_command, root=ROOT, output=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("paths", nargs="*", metavar="PATH",
                        help="Review exactly these files (default: the files this change touches).")
    parser.add_argument("--base", default="origin/main",
                        help="Compare with the merge base of this revision and HEAD (default: origin/main).")
    parser.add_argument("--all", action="store_true",
                        help="Review every tracked first-party source file (about 20 seconds).")
    parser.add_argument("--enforce", action="store_true",
                        help="Exit 1 on a file below the ratchet or when the check is incomplete (default: report only).")
    parser.add_argument("--update-baseline", action="store_true",
                        help=f"Rewrite the entries of the reviewed files in {BASELINE}.")
    options = parser.parse_args(argv)
    if options.all and options.paths:
        parser.error("--all reviews every file; name paths or pass --all, not both")
    output = output or CODE_HEALTH_ARTIFACTS / datetime.now().strftime("%Y%m%d-%H%M%S-%f")
    return run_checks(Check(Path(root).resolve(), options, runner, Path(output)))


if __name__ == "__main__":
    raise SystemExit(main())
