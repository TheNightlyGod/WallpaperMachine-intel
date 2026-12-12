#!/usr/bin/env python3
"""Unit tests for scripts/lib/notes/contributors.py."""
from __future__ import annotations

import http.server
import json
import sys
import threading
import unittest
import urllib.request
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
from lib.notes import commits, contributors, versions  # noqa: E402
from test_notes_commits import REPOSITORY  # noqa: E402


def authored(address, sha="f" * 40, body=""):
    """A commit of the range written from `address`."""
    return commits.Commit(sha, sha[:7], "feat(panel): something", body, address)


class ThanksTests(unittest.TestCase):
    """Who a release thanks, and the line every language block ends with."""

    def thanked(self, *entries, lookup=None):
        return contributors.outside_contributors(entries, contributors.AuthorDirectory.for_repository(REPOSITORY, {}, lookup))

    def test_outside_authors_are_thanked_by_login_oldest_first(self):
        newest_first = (
            authored("7+Second@users.noreply.github.com"),
            authored("first@users.noreply.github.com"),
            authored("12+second@users.noreply.github.com"),
        )
        self.assertEqual(self.thanked(*newest_first), ("second", "first"),
                         "One credit per login, in the order of its first commit")

    def test_maintainers_agents_and_bots_are_not_thanked(self):
        self.assertEqual(self.thanked(
            authored("1+bobbyhuang-dev@users.noreply.github.com"),
            authored("100508620+fzlzjerry@users.noreply.github.com"),
            authored("t3code@users.noreply.github.com"),
            authored("41898282+github-actions[bot]@users.noreply.github.com"),
            authored("noreply@anthropic.com", body="Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"),
        ), ())

    def test_a_co_author_is_thanked_by_a_noreply_address_only(self):
        body = ("Co-authored-by: Helper <9+helper@users.noreply.github.com>\n"
                "Co-authored-by: Someone <someone@example.com>\n")
        self.assertEqual(self.thanked(authored("1+bobbyhuang-dev@users.noreply.github.com", body=body)), ("helper",))

    def test_a_commit_thanks_its_author_before_its_co_authors(self):
        body = "Co-authored-by: Helper <9+helper@users.noreply.github.com>\n"
        self.assertEqual(self.thanked(authored("5+writer@users.noreply.github.com", body=body)), ("writer", "helper"))

    def test_any_other_address_needs_githubs_record_of_the_commit(self):
        self.assertEqual(self.thanked(authored("person@example.com")), (),
                         "Without a token nobody is asked and an address alone credits no one")
        asked = []

        def lookup(sha):
            asked.append(sha)
            return {"a" * 40: ("Person", "User"), "b" * 40: ("Maker[bot]", "Bot"), "c" * 40: ("bobbyhuang-dev", "User")}.get(sha)

        self.assertEqual(self.thanked(
            authored("person@example.com", "d" * 40), authored("PERSON@example.com", "a" * 40),
            authored("maker@example.com", "b" * 40), authored("bobby@example.com", "c" * 40),
            authored("unknown@example.com", "e" * 40), lookup=lookup), ("Person",))
        self.assertEqual(sorted(asked), ["a" * 40, "b" * 40, "c" * 40, "e" * 40],
                         "Asked once per address; GitHub's answer for the oldest commit stands for the rest")

    def test_a_directory_finds_each_address_once_a_bot_and_nobody_included(self):
        asked = []

        def lookup(sha):
            asked.append(sha)
            return {"a" * 40: ("Person", "User"), "b" * 40: ("Maker[bot]", "Bot")}.get(sha)

        directory = contributors.AuthorDirectory(lookup)
        commits = (authored("Person@example.com", "a" * 40), authored("maker@example.com", "b" * 40),
                   authored("nobody@example.com", "c" * 40), authored("PERSON@example.com", "d" * 40),
                   authored("Maker@example.com", "e" * 40), authored("nobody@example.com", "f" * 40),
                   authored("9+helper@users.noreply.github.com", "0" * 40))
        self.assertEqual([directory.login(commit) for commit in commits], ["Person", None, None, "Person", None, None, "helper"])
        self.assertEqual(asked, ["a" * 40, "b" * 40, "c" * 40], "A noreply address names its login without a lookup")

    def test_github_is_asked_once_for_each_address_oldest_commit_first(self):
        asked = []

        def lookup(sha):
            asked.append(sha)
            return {"a" * 40: ("Person", "User"), "b" * 40: ("helper", "Bot")}.get(sha)

        newest_first = (
            authored("Person@example.com", "f" * 40), authored("helper@example.com", "e" * 40),
            authored("nobody@example.com", "d" * 40), authored("nobody@example.com", "c" * 40),
            authored("helper@example.com", "b" * 40), authored("person@example.com", "a" * 40),
        )
        self.assertEqual(self.thanked(*newest_first, lookup=lookup), ("Person",))
        self.assertEqual(asked, ["a" * 40, "b" * 40, "c" * 40],
                         "A bot's address and one GitHub links to nobody are remembered like any other")


class GitHubCommits(http.server.BaseHTTPRequestHandler):
    """A local stand-in for GitHub's commit API: `replies` maps a path to `(status, body)`."""

    replies = {}
    requests = []

    def do_GET(self):
        GitHubCommits.requests.append((self.path, {name.lower(): value for name, value in self.headers.items()}))
        status, payload = GitHubCommits.replies.get(self.path, (404, {"message": "Not Found"}))
        data = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *args):
        pass


class GitHubLoopback:
    """GitHub's commit API, answered on this machine by `GitHubCommits`."""

    def setUp(self):
        GitHubCommits.replies, GitHubCommits.requests = {}, []
        urllib.request.install_opener(urllib.request.build_opener(urllib.request.ProxyHandler({})))
        self.addCleanup(urllib.request.install_opener, None)
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), GitHubCommits)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        original = contributors.GITHUB_API
        contributors.GITHUB_API = f"http://127.0.0.1:{server.server_address[1]}"
        self.addCleanup(setattr, contributors, "GITHUB_API", original)


class GitHubAuthorTests(GitHubLoopback, unittest.TestCase):
    """The request that names a commit's author when its address is not a noreply one."""

    def test_the_token_asks_github_who_wrote_the_commit(self):
        sha = "a" * 40
        GitHubCommits.replies[f"/repos/{REPOSITORY}/commits/{sha}"] = (200, {"author": {"login": "person", "type": "User"}})
        thanked = contributors.outside_contributors(
            [authored("person@example.com", sha)],
            contributors.AuthorDirectory.for_repository(REPOSITORY, {contributors.GITHUB_TOKEN_VARIABLE: "token"}))
        self.assertEqual(thanked, ("person",))
        self.assertEqual(GitHubCommits.requests[0][1]["authorization"], "Bearer token")

    def test_an_unknown_commit_or_unlinked_address_credits_nobody(self):
        sha = "b" * 40
        GitHubCommits.replies[f"/repos/{REPOSITORY}/commits/{sha}"] = (200, {"author": None})
        self.assertIsNone(contributors.github_author(REPOSITORY, sha, "token"))
        self.assertIsNone(contributors.github_author(REPOSITORY, "c" * 40, "token"), "A commit GitHub does not know")

    def test_any_other_refusal_stops_the_run(self):
        sha = "d" * 40
        GitHubCommits.replies[f"/repos/{REPOSITORY}/commits/{sha}"] = (401, {"message": "Bad credentials"})
        with self.assertRaisesRegex(versions.NotesError, "HTTP 401"):
            contributors.github_author(REPOSITORY, sha, "token")


if __name__ == "__main__":
    unittest.main()
