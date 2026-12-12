"""Who a release thanks: the GitHub accounts behind the commits of the range.

A login comes from a `<id>+login@users.noreply.github.com` address or, with
RELEASE_NOTES_GITHUB_TOKEN set, from GitHub's own record of the commit. Maintainers, the
coding agents that commit for them and bots are never thanked.
"""

from __future__ import annotations

import json
import os
import re
import urllib.error
import urllib.request

from lib.notes.commits import SHORT_HASH
from lib.notes.model import USER_AGENT
from lib.notes.versions import NotesError

# Who a release thanks: the GitHub accounts behind the commits of the range, from a
# `<id>+login@users.noreply.github.com` address or, with RELEASE_NOTES_GITHUB_TOKEN set,
# GitHub's own record of each commit's author. Maintainers, the coding agents that
# commit for them and bots are not thanked; an address GitHub links to no account is
# not credited, so a maintainer's new address can never be thanked by name.
GITHUB_TOKEN_VARIABLE = "RELEASE_NOTES_GITHUB_TOKEN"
GITHUB_API = "https://api.github.com"
GITHUB_TIMEOUT = 20
MAINTAINERS = frozenset({"bobbyhuang-dev", "fzlzjerry", "t3code"})
NOREPLY = re.compile(r"^(?:\d+\+)?(?P<login>[^@\s]+)@users\.noreply\.github\.com$", re.IGNORECASE)
LOGIN = re.compile(r"^[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})$")
CO_AUTHOR = re.compile(r"^co-authored-by:[ \t]*[^<\n]*<(?P<email>[^>\n]+)>[ \t]*$", re.IGNORECASE | re.MULTILINE)


def github_author(repo, sha, token):
    """`(login, type)` GitHub records as the author of `sha`, or None when the address
    links no account or GitHub does not know the commit (one not pushed yet)."""
    request = urllib.request.Request(f"{GITHUB_API}/repos/{repo}/commits/{sha}", headers={
        "accept": "application/vnd.github+json",
        "authorization": f"Bearer {token}",
        "user-agent": USER_AGENT,
        "x-github-api-version": "2022-11-28",
    })
    try:
        with urllib.request.urlopen(request, timeout=GITHUB_TIMEOUT) as response:
            author = json.load(response).get("author") or {}
    except urllib.error.HTTPError as error:
        error.close()
        if error.code in (404, 422):
            return None
        raise NotesError(f"GitHub refused to name the author of {sha[:SHORT_HASH]} (HTTP {error.code})") from None
    except (urllib.error.URLError, OSError, ValueError) as error:
        raise NotesError(f"Could not ask GitHub who wrote {sha[:SHORT_HASH]}: {getattr(error, 'reason', error)}") from None
    return (author["login"], author.get("type")) if author.get("login") else None


class AuthorDirectory:
    """The GitHub login behind each author address of a range, found once per address.

    A GitHub noreply address names its login. Any other address is looked up with
    `lookup(sha)`, GitHub's record of a commit, when there is a lookup; a bot or an address
    GitHub links to no account gives None. The answer for an address's first commit stands
    for every later commit from it, whatever the case of the address.
    """

    def __init__(self, lookup=None):
        self.lookup = lookup
        self.logins = {}

    @classmethod
    def for_repository(cls, repo, environ=None, lookup=None):
        """The directory of a run: `lookup` when one is given, else GitHub's record when
        RELEASE_NOTES_GITHUB_TOKEN is set and the repository is known, else none."""
        if lookup is not None:
            return cls(lookup)
        environ = os.environ if environ is None else environ
        token = environ.get(GITHUB_TOKEN_VARIABLE, "").strip()
        if not (token and repo):
            return cls()
        return cls(lambda sha: github_author(repo, sha, token))

    def login(self, entry):
        """The login of `entry`'s author, or None."""
        address = entry.email.strip()
        if address.lower() not in self.logins:
            self.logins[address.lower()] = self.find(address, entry.sha)
        return self.logins[address.lower()]

    def find(self, address, sha):
        """The login a noreply `address` names, else the one GitHub records for the commit `sha`."""
        noreply = NOREPLY.match(address)
        if noreply:
            return noreply.group("login")
        if not (self.lookup and address):
            return None
        author = self.lookup(sha)
        return author[0] if author and author[1] != "Bot" else None


def is_outside(login):
    """A login a release thanks: a GitHub account name that is not a maintainer's."""
    return bool(login and LOGIN.match(login)) and login.lower() not in MAINTAINERS


def outside_contributors(entries, directory):
    """The GitHub logins a release thanks, in the order of their first commit (oldest first).

    A commit's author counts by the login `directory` finds for its address; a co-author
    only by a noreply address. Maintainers and bots are left out, and so is anyone
    without a login. A login is thanked once, as it was first written.
    """
    logins = []
    for entry in reversed(list(entries)):
        co_authors = (NOREPLY.match(match.group("email").strip()) for match in CO_AUTHOR.finditer(entry.body or ""))
        logins += [directory.login(entry), *(noreply.group("login") for noreply in co_authors if noreply)]
    thanked = {}
    for login in filter(is_outside, logins):
        thanked.setdefault(login.lower(), login)
    return tuple(thanked.values())
