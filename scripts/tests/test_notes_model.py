#!/usr/bin/env python3
"""Unit tests for scripts/lib/notes/model.py."""
from __future__ import annotations

import http.server
import json
import sys
import threading
from types import SimpleNamespace
import unittest
from unittest import mock
import urllib.request
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
from lib.notes import commits, languages, model, versions  # noqa: E402


def model_reply(text, stop="end_turn"):
    """A streamed Messages API reply carrying `text`, the way the gateway sends it:
    a thinking block and a ping first, then the text in several deltas."""
    events = [
        {"type": "message_start", "message": {"id": "msg", "role": "assistant", "content": []}},
        {"type": "ping"},
        {"type": "content_block_start", "index": 0, "content_block": {"type": "thinking", "thinking": ""}},
        {"type": "content_block_delta", "index": 0, "delta": {"type": "thinking_delta", "thinking": "{\"not\": \"notes\"}"}},
        {"type": "content_block_stop", "index": 0},
        {"type": "content_block_start", "index": 1, "content_block": {"type": "text", "text": ""}},
    ]
    step = max(1, len(text) // 3)
    events += [{"type": "content_block_delta", "index": 1, "delta": {"type": "text_delta", "text": text[start:start + step]}}
               for start in range(0, len(text), step)]
    events += [{"type": "content_block_stop", "index": 1},
               {"type": "message_delta", "delta": {"stop_reason": stop}},
               {"type": "message_stop"}]
    lines = []
    for event in events:
        lines += [f"event: {event['type']}", "data: " + json.dumps(event), ""]
    return lines


KEY = {"RELEASE_NOTES_API_KEY": "test-key"}


def translations(english, chinese, korean):
    return {"english": english, "chinese": chinese, "korean": korean}


# The commits the model replies below may cite: the first closes two issues.
FIX_SHA = "a1b2c3d" + "4" * 33
COMMITS = (
    commits.Commit(FIX_SHA, "a1b2c3d", "fix(scene): keep layers in place (#20)", "Fixes #12\nCloses #3\n"),
    commits.Commit("a1b2c99" + "5" * 33, "a1b2c99", "feat(panel): count downloads", ""),
    commits.Commit("c0ffee1" + "6" * 33, "c0ffee1", "docs: record a run", ""),
)


def trilingual(commits=("a1b2c3d",), **sections):
    """A new model reply in the required shape. Omitted sections are empty; a bullet
    without its own `commits` cites `commits`."""
    notes = {"summary": sections.pop("summary", translations("", "", ""))}
    for key, _heading in languages.MODEL_SECTIONS:
        items = sections.pop(key, [])
        notes[key] = [dict(item, commits=list(commits)) if isinstance(item, dict) and "commits" not in item else item
                      for item in items]
    if sections:
        raise AssertionError(f"unknown sections {sorted(sections)}")
    return json.dumps(notes)


WAKE = translations("A crash on wake", "唤醒时不再崩溃", "잠자기에서 깨어날 때 충돌하지 않음")


class ModelReplyTests(unittest.TestCase):
    def test_a_commit_cited_twice_is_kept_once_where_it_was_first_named(self):
        notes = model.parse_notes(trilingual(commits=("A1B2C9", "a1b2c3d4", "a1b2c3d"), fixed=[WAKE]), COMMITS)
        self.assertEqual(notes["fixed"][0].commits, (COMMITS[1], COMMITS[0]))

    def test_a_reply_cut_off_at_the_token_limit_stops_the_run(self):
        with self.assertRaises(versions.NotesError):
            model.streamed_text(model_reply(trilingual(fixed=[WAKE]), stop="max_tokens"))

    def test_an_error_event_stops_the_run(self):
        lines = model_reply("")[:6] + ["event: error", 'data: {"type": "error", "error": {"type": "overloaded_error", "message": "Overloaded"}}']
        with self.assertRaisesRegex(versions.NotesError, "Overloaded"):
            model.streamed_text(lines)

    def test_an_error_event_says_its_message_else_its_type_else_itself(self):
        said = {"type": "error", "error": {"type": "overloaded_error", "message": "Overloaded"}}
        typed = {"type": "error", "error": {"type": "overloaded_error"}}
        bare = {"type": "error", "error": {}}
        empty = {"type": "error", "error": None}
        self.assertEqual([model.failure(event) for event in (said, typed, bare, empty)],
                         ["Overloaded", "overloaded_error", bare, empty])

    def test_the_stream_passes_events_on_until_an_error_event_ends_it(self):
        stream = model.events(['data: {"type": "ping"}', 'data: {"type": "error", "error": {"type": "overloaded_error"}}'])
        self.assertEqual(next(stream), {"type": "ping"})
        with self.assertRaisesRegex(versions.NotesError, r"^The release-notes model failed: overloaded_error$"):
            next(stream)

    def test_the_gateway_base_may_name_its_api_version(self):
        self.assertEqual(model.model_settings(KEY)[0], "https://sub2api.moraxcheng.me/v1/messages")
        with_version = dict(KEY, RELEASE_NOTES_API_BASE="https://gateway.example/v1/")
        self.assertEqual(model.model_settings(with_version)[0], "https://gateway.example/v1/messages")


class Gateway(http.server.BaseHTTPRequestHandler):
    """A local stand-in for the gateway: answers each POST with `reply`, keeps the requests."""

    reply = (200, "text/event-stream", b"")
    requests = []

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("content-length", 0)))
        Gateway.requests.append((self.path, {name.lower(): value for name, value in self.headers.items()}, json.loads(body)))
        status, kind, payload = Gateway.reply
        self.send_response(status)
        self.send_header("content-type", kind)
        self.send_header("content-length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def log_message(self, *args):
        pass


class GatewayTransportTests(unittest.TestCase):
    """The real request over HTTP, which the fake transports above never make."""

    def setUp(self):
        Gateway.reply, Gateway.requests = (200, "text/event-stream", b""), []
        # Straight to the local server whatever proxy this machine is set up with.
        urllib.request.install_opener(urllib.request.build_opener(urllib.request.ProxyHandler({})))
        self.addCleanup(urllib.request.install_opener, None)
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Gateway)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        self.url, _, self.key = model.model_settings(
            dict(KEY, RELEASE_NOTES_API_BASE=f"http://127.0.0.1:{server.server_address[1]}"))

    def ask(self):
        return model.streamed_text(model.stream(self.url, self.key, {"model": model.MODEL, "stream": True}))

    def test_the_reply_streams_back_with_the_headers_the_gateway_needs(self):
        reply = json.dumps({"summary": "", "fixed": ["A crash on wake"]})
        Gateway.reply = (200, "text/event-stream", ("\n".join(model_reply(reply)) + "\n").encode())
        self.assertEqual(self.ask(), reply)
        path, headers, payload = Gateway.requests[0]
        self.assertEqual(path, "/v1/messages")
        self.assertEqual(payload["stream"], True)
        # Cloudflare in front of the real gateway refuses urllib's default agent.
        self.assertEqual((headers["x-api-key"], headers["anthropic-version"], headers["user-agent"]),
                         ("test-key", "2023-06-01", model.USER_AGENT))

    def test_a_refusal_carries_the_gateways_own_message(self):
        Gateway.reply = (401, "application/json",
                         b'{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}')
        with self.assertRaisesRegex(versions.NotesError, "HTTP 401.*invalid x-api-key"):
            self.ask()

    def test_a_reply_past_the_deadline_stops_the_run(self):
        Gateway.reply = (200, "text/event-stream", ("\n".join(model_reply("{}")) + "\n").encode())
        deadline = model.DEADLINE
        model.DEADLINE = -1
        self.addCleanup(setattr, model, "DEADLINE", deadline)
        with self.assertRaisesRegex(versions.NotesError, "had not finished"):
            self.ask()

    def test_the_deadline_is_checked_between_the_lines_of_the_reply(self):
        # While the reply is read, before anything decodes its events: a line read in time is
        # passed on, and the next one, read after the deadline, stops the run.
        Gateway.reply = (200, "text/event-stream", ("\n".join(model_reply("{}")) + "\n").encode())
        now = [0.0]
        lines = model.stream(self.url, self.key, {"model": model.MODEL, "stream": True})
        self.addCleanup(lines.close)
        with mock.patch.object(model, "time", SimpleNamespace(monotonic=lambda: now[0])):
            next(lines)
            now[0] = model.DEADLINE + 1
            with self.assertRaisesRegex(versions.NotesError, "had not finished"):
                next(lines)


class PromptBudgetTests(unittest.TestCase):
    """How much of the commit bodies one prompt carries."""

    def prompt(self, *bodies):
        """The prompt for one user-visible commit per body, in the order given."""
        entries = [(f"{index:07x}", "fix(scene): something", body, False) for index, body in enumerate(bodies)]
        return model.model_prompt("0.2.1", "v0.2.0", entries)

    def test_the_body_that_crosses_the_budget_is_read_whole_and_the_next_is_left_out(self):
        size = model.BODY_LIMIT - 1
        started = -(-model.BODIES_BUDGET // size)
        bodies = [f"{index:03d}".ljust(size, "x") for index in range(started + 1)]
        prompt = self.prompt(*bodies)
        self.assertEqual([body[:3] for body in bodies if f"    {body}\n" in prompt], [body[:3] for body in bodies[:started]])
        self.assertGreater(started * size, model.BODIES_BUDGET, "The last body read runs past the budget")

    def test_a_long_body_is_cut_before_it_is_charged(self):
        cost = model.BODY_LIMIT + 1  # The cut body and its ellipsis.
        exactly, rest = divmod(model.BODIES_BUDGET, cost)
        long = [f"{index:03d}".ljust(model.BODY_LIMIT * 2, "x") for index in range(exactly + 1)]
        prompt = self.prompt("r" * rest, *long)
        self.assertEqual([body[:3] for body in long if f"    {body[:model.BODY_LIMIT]}…\n" in prompt],
                         [body[:3] for body in long[:exactly]], "Each body costs its cut length, so the budget ends exactly there")

    def test_a_budget_reads_bodies_until_it_is_spent(self):
        budget = model.BodyBudget(4)
        self.assertEqual(budget.lines("first\nbody", "  "), ["  first", "  body"],
                         "A body that starts inside the budget is read whole")
        self.assertEqual(budget.lines("second", "  "), [])

    def test_a_squash_merge_and_the_commits_after_it_share_one_budget(self):
        size = model.BODY_LIMIT - 1
        started = -(-model.BODIES_BUDGET // size)
        merged = [f"{index:03d}".ljust(size, "y") for index in range(started + 1)]
        prompt = self.prompt("\n\n".join(f"* fix(scene): part {body[:3]}\n\n{body}" for body in merged), "after the merge")
        self.assertEqual([body[:3] for body in merged if f"      {body}\n" in prompt], [body[:3] for body in merged[:started]])
        self.assertIn(f"    * fix(scene): part {merged[-1][:3]}\n", prompt, "A commit past the budget still brings its subject")
        self.assertNotIn("after the merge", prompt)


if __name__ == "__main__":
    unittest.main()
