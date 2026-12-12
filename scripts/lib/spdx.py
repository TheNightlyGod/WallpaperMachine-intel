"""The SPDX license expression grammar: tokens, ids, the parse tree, and its verdict under a policy."""
import re

# Deprecated SPDX spellings and the `+` suffix.
SPDX_ALIASES = {"gpl-2.0": "GPL-2.0-only", "gpl-3.0": "GPL-3.0-only", "lgpl-2.1": "LGPL-2.1-only",
                "lgpl-3.0": "LGPL-3.0-only", "agpl-3.0": "AGPL-3.0-only"}


class ExpressionError(ValueError):
    pass


def normalise_id(token):
    token = token.strip()
    if token.endswith("+"):
        base = token[:-1]
        return base if base.lower().endswith("-or-later") else f"{base}-or-later"
    return SPDX_ALIASES.get(token.lower(), token)


def tokens_of(expression):
    """SPDX tokens; the legacy `A/B` spelling Cargo manifests still use means `A OR B`."""
    return ["OR" if token == "/" else token for token in re.findall(r"\(|\)|/|[^\s()/]+", expression)]


class _Parser:
    """Recursive descent over the tokens of one expression, a method for each rule of the grammar:

        either  = both ("OR" both)*
        both    = primary ("AND" primary)*
        primary = "(" either ")" | atom
        atom    = id ["WITH" exception]
    """

    def __init__(self, tokens):
        self.tokens = tokens
        self.position = 0

    def peek(self):
        return self.tokens[self.position].upper() if self.position < len(self.tokens) else None

    def advance(self):
        self.position += 1
        return self.tokens[self.position - 1]

    def finish(self, node):
        """The expression `node` was read from, when no token is left over after it."""
        if self.position != len(self.tokens):
            raise ExpressionError(f"unexpected {self.tokens[self.position]}")
        return node

    def either(self):
        nodes = [self.both()]
        while self.peek() == "OR":
            self.advance()
            nodes.append(self.both())
        return nodes[0] if len(nodes) == 1 else ("or", nodes)

    def both(self):
        nodes = [self.primary()]
        while self.peek() == "AND":
            self.advance()
            nodes.append(self.primary())
        return nodes[0] if len(nodes) == 1 else ("and", nodes)

    def primary(self):
        token = self.peek()
        if token is None:
            raise ExpressionError("expression ends early")
        if token == "(":
            self.advance()
            node = self.either()
            if self.peek() != ")":
                raise ExpressionError("missing )")
            self.advance()
            return node
        if token in (")", "AND", "OR", "WITH"):
            raise ExpressionError(f"unexpected {token}")
        return self.atom()

    def atom(self):
        identifier = normalise_id(self.advance())
        exception = None
        if self.peek() == "WITH":
            self.advance()
            if self.peek() in (None, "(", ")", "AND", "OR", "WITH"):
                raise ExpressionError("WITH needs an exception id")
            exception = self.advance()
        return ("atom", identifier, exception)


def parse_expression(expression):
    """Parse an SPDX expression into ("or"|"and", [nodes]) / ("atom", id, exception) tuples."""
    parser = _Parser(tokens_of(expression))
    return parser.finish(parser.either())


def evaluate(node, allowed):
    """(allowed, rejected atoms) under `allowed`, the lower-case ids a policy accepts.

    An exception never turns a rejected license into an allowed one, and a choice with an
    allowed option rejects nothing.
    """
    if node[0] == "atom":
        _, identifier, exception = node
        if identifier.lower() in allowed:
            return True, frozenset()
        return False, frozenset({identifier + (f" WITH {exception}" if exception else "")})
    results = [evaluate(child, allowed) for child in node[1]]
    verdicts = [ok for ok, _ in results]
    rejected = frozenset().union(*(atoms for _, atoms in results))
    if node[0] == "or":
        return (True, frozenset()) if any(verdicts) else (False, rejected)
    return all(verdicts), rejected
