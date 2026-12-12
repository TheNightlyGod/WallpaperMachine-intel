#!/usr/bin/env python3
"""Unit tests for scripts/lib/spdx.py: the tokens, ids, parse trees and errors of the grammar, and its verdicts."""
import sys
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
from lib import spdx  # noqa: E402

# The policy these tests evaluate under: the lower-case ids it accepts, as check_licenses.ALLOWED holds the project's.
ALLOWED = frozenset({"mit", "apache-2.0", "gpl-2.0-or-later"})


def atom(identifier, exception=None):
    return ("atom", identifier, exception)


def evaluated(expression):
    """(allowed, rejected atoms) of an expression under ALLOWED."""
    return spdx.evaluate(spdx.parse_expression(expression), ALLOWED)


class TokenTests(unittest.TestCase):
    def test_the_legacy_slash_is_an_or_wherever_it_stands(self):
        for expression, tokens in (
            ("MIT/Apache-2.0", ["MIT", "OR", "Apache-2.0"]),
            ("MIT / Apache-2.0", ["MIT", "OR", "Apache-2.0"]),
            ("(MIT/Apache-2.0)", ["(", "MIT", "OR", "Apache-2.0", ")"]),
            ("MIT/", ["MIT", "OR"]),
            ("/MIT", ["OR", "MIT"]),
            ("MIT//Zlib", ["MIT", "OR", "OR", "Zlib"]),
            ("GPL-2.0+ WITH a/b", ["GPL-2.0+", "WITH", "a", "OR", "b"]),
        ):
            with self.subTest(expression=expression):
                self.assertEqual(spdx.tokens_of(expression), tokens)

    def test_blanks_separate_tokens_and_each_parenthesis_is_one(self):
        self.assertEqual(spdx.tokens_of("  mit   or (apache-2.0) "), ["mit", "or", "(", "apache-2.0", ")"])
        self.assertEqual(spdx.tokens_of("((MIT))"), ["(", "(", "MIT", ")", ")"])
        self.assertEqual(spdx.tokens_of(""), [])


class IdentifierTests(unittest.TestCase):
    def test_deprecated_spellings_and_the_plus_suffix_become_current_ids(self):
        for token, identifier in (
            ("GPL-2.0+", "GPL-2.0-or-later"),
            ("gpl-2.0+", "gpl-2.0-or-later"),
            ("LGPL-2.1+", "LGPL-2.1-or-later"),
            ("GPL-2.0-or-later+", "GPL-2.0-or-later"),
            ("GPL-2.0-OR-LATER+", "GPL-2.0-OR-LATER"),
            ("gpl-2.0", "GPL-2.0-only"),
            ("GPL-3.0", "GPL-3.0-only"),
            ("lgpl-2.1", "LGPL-2.1-only"),
            ("LGPL-3.0", "LGPL-3.0-only"),
            ("AGPL-3.0", "AGPL-3.0-only"),
            ("GPL-2.0-only", "GPL-2.0-only"),
            (" MIT ", "MIT"),
            ("mit", "mit"),
        ):
            with self.subTest(token=token):
                self.assertEqual(spdx.normalise_id(token), identifier)


class ParseTests(unittest.TestCase):
    def test_and_binds_tighter_than_or_and_parentheses_group(self):
        mit, apache, zlib = atom("MIT"), atom("Apache-2.0"), atom("Zlib")
        for expression, tree in (
            ("MIT", mit),
            ("MIT OR Apache-2.0 OR Zlib", ("or", [mit, apache, zlib])),
            ("MIT AND Apache-2.0 AND Zlib", ("and", [mit, apache, zlib])),
            ("MIT AND Apache-2.0 OR Zlib", ("or", [("and", [mit, apache]), zlib])),
            ("MIT OR Apache-2.0 AND Zlib", ("or", [mit, ("and", [apache, zlib])])),
            ("(MIT OR Apache-2.0) AND Zlib", ("and", [("or", [mit, apache]), zlib])),
            ("((MIT))", mit),
            ("(MIT AND (Apache-2.0 OR (Zlib)))", ("and", [mit, ("or", [apache, zlib])])),
            ("MIT/Apache-2.0 AND Zlib", ("or", [mit, ("and", [apache, zlib])])),
        ):
            with self.subTest(expression=expression):
                self.assertEqual(spdx.parse_expression(expression), tree)

    def test_operators_are_read_in_any_case_and_ids_keep_theirs(self):
        self.assertEqual(spdx.parse_expression("mit or apache-2.0"), ("or", [atom("mit"), atom("apache-2.0")]))
        self.assertEqual(spdx.parse_expression("MIT and Zlib"), ("and", [atom("MIT"), atom("Zlib")]))

    def test_an_exception_belongs_to_the_id_before_it_and_is_kept_as_written(self):
        self.assertEqual(spdx.parse_expression("GPL-2.0-only WITH Classpath-exception-2.0"),
                         atom("GPL-2.0-only", "Classpath-exception-2.0"))
        self.assertEqual(spdx.parse_expression("GPL-2.0+ with gpl-2.0 OR MIT"),
                         ("or", [atom("GPL-2.0-or-later", "gpl-2.0"), atom("MIT")]))

    def test_a_malformed_expression_is_rejected(self):
        for expression in (
            # Nothing where an id or a group must come.
            "",
            "MIT OR",
            "MIT AND",
            "MIT/",
            "(MIT OR Apache-2.0 AND",
            # A group that is never closed.
            "(MIT",
            "((MIT)",
            # An operator or a closing parenthesis where an id must come.
            ")",
            "()",
            "AND MIT",
            "and MIT",
            "MIT AND AND Apache-2.0",
            "OR MIT",
            "MIT OR or MIT",
            "/",
            "WITH Classpath-exception-2.0",
            "with Classpath-exception-2.0",
            # WITH followed by anything but an exception id.
            "MIT WITH",
            "MIT WITH AND Apache-2.0",
            "MIT WITH OR Apache-2.0",
            "MIT WITH (Classpath-exception-2.0)",
            "(MIT WITH)",
            "MIT WITH with Classpath-exception-2.0",
            # A token left over after a whole expression.
            "MIT)",
            "MIT (Apache-2.0)",
            "MIT Apache-2.0",
            "mit apache-2.0",
            "MIT WITH Classpath-exception-2.0 extra",
        ):
            with self.subTest(expression=expression), self.assertRaises(spdx.ExpressionError):
                spdx.parse_expression(expression)


class EvaluateTests(unittest.TestCase):
    """MIT, Apache-2.0 and GPL-2.0-or-later are allowed here; GPL-2.0-only, EPL-1.0 and CDDL-1.0 are not."""

    def test_a_verdict_and_the_atoms_that_are_rejected(self):
        for expression, allowed, rejected in (
            ("MIT", True, ()),
            ("EPL-1.0", False, ("EPL-1.0",)),
            # A choice needs one allowed option, and then reports nothing rejected.
            ("MIT OR GPL-2.0-only", True, ()),
            ("GPL-2.0-only OR EPL-1.0", False, ("GPL-2.0-only", "EPL-1.0")),
            # A conjunction needs every part, and reports each rejected one once.
            ("MIT AND Apache-2.0", True, ()),
            ("MIT AND GPL-2.0-only", False, ("GPL-2.0-only",)),
            ("EPL-1.0 AND MIT AND EPL-1.0", False, ("EPL-1.0",)),
            # An exception never turns a rejected license into an allowed one, and is reported with it.
            ("GPL-2.0-only WITH Classpath-exception-2.0", False, ("GPL-2.0-only WITH Classpath-exception-2.0",)),
            ("MIT WITH Classpath-exception-2.0", True, ()),
            ("GPL-2.0-only WITH Classpath-exception-2.0 OR MIT", True, ()),
            # Nested groups: what an allowed choice leaves out stays out of the expression around it.
            ("(GPL-2.0-only OR MIT) AND EPL-1.0", False, ("EPL-1.0",)),
            ("((GPL-2.0-only OR EPL-1.0) AND MIT) OR (CDDL-1.0 AND (MIT OR Apache-2.0))", False,
             ("GPL-2.0-only", "EPL-1.0", "CDDL-1.0")),
            # The legacy slash is a choice, and deprecated ids are read as the current ones.
            ("MIT/GPL-2.0-only", True, ()),
            ("GPL-2.0/EPL-1.0", False, ("GPL-2.0-only", "EPL-1.0")),
            ("GPL-2.0+", True, ()),
            # Ids are compared in any case; a rejected one is reported as it is written.
            ("epl-1.0 and mit", False, ("epl-1.0",)),
        ):
            with self.subTest(expression=expression):
                self.assertEqual(evaluated(expression), (allowed, frozenset(rejected)))

    def test_the_verdict_is_that_of_the_policy_it_is_given(self):
        node = spdx.parse_expression("GPL-2.0-only WITH Classpath-exception-2.0 OR EPL-1.0")
        self.assertEqual(spdx.evaluate(node, frozenset({"epl-1.0"})), (True, frozenset()))
        self.assertEqual(spdx.evaluate(node, frozenset({"gpl-2.0-only"})), (True, frozenset()))
        self.assertEqual(spdx.evaluate(node, ALLOWED), (False, frozenset({"GPL-2.0-only WITH Classpath-exception-2.0", "EPL-1.0"})))


if __name__ == "__main__":
    unittest.main()
