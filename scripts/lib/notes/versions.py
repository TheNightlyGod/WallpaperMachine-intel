"""Version numbers in release notes, and the error that stops a run.

A version tag is `vX.Y.Z` or `X.Y.Z`: `version_key` sorts tags by number rather than by
string, and `display_version` writes a version without its `v`. `NotesError` stops
`scripts/release_notes.py`; its message is the whole report.
"""

from __future__ import annotations

import re

VERSION_TAG = re.compile(r"^v?(\d+)\.(\d+)\.(\d+)$")


class NotesError(Exception):
    """A condition that stops note generation; the message is the whole report."""


def version_key(value):
    match = VERSION_TAG.match(value.strip())
    if not match:
        raise NotesError(f"Not an x.y.z version: {value!r}")
    return tuple(int(part) for part in match.groups())


def display_version(value):
    return ".".join(str(part) for part in version_key(value))
