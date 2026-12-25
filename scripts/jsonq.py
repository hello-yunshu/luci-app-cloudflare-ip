#!/usr/bin/env python3
"""Small Python evaluator for the JSON filter subset used by CFI tests.

The evaluator accepts the same command-line shape as the historical filter
tool: short flags (-r, -e, -c, -n, -s, -R, -S, -j), --arg, --argjson,
--slurpfile and --rawfile.  It intentionally implements only the language
surface required by repository tests; unsupported constructs fail loudly.
"""
from __future__ import annotations

import copy
import json
import math
import re
import sys
import time

# ---------------------------------------------------------------------------
# Lexer

KEYWORDS = {
    "true", "false", "null", "if", "then", "elif", "else", "end", "as",
    "and", "or", "try", "catch",
}
MULTI_OPS = (
    "?//", "|=", "+=", "-=", "*=", "/=", "%=", "==", "!=", "<=", ">=",
    "//", "..",
)
SINGLE = set("|,;:=<>+-*/%?()[]{}.")


class FilterError(Exception):
    pass


class EvalError(Exception):
    pass


class Token:
    __slots__ = ("kind", "value")

    def __init__(self, kind, value):
        self.kind = kind
        self.value = value

    def __repr__(self):
        return f"Token({self.kind!r}, {self.value!r})"


def lex(source: str):
    tokens = []
    i = 0
    n = len(source)
    while i < n:
        ch = source[i]
        if ch.isspace():
            i += 1
            continue
        if ch == "#":
            while i < n and source[i] != "\n":
                i += 1
            continue
        if ch == '"':
            start = i
            i += 1
            depth = 0
            while i < n:
                if source[i] == "\\":
                    if i + 1 < n and source[i + 1] == "(":
                        depth += 1
                    i += 2
                    continue
                if depth and source[i] == "(":
                    depth += 1
                elif depth and source[i] == ")":
                    depth -= 1
                elif source[i] == '"' and depth == 0:
                    i += 1
                    break
                i += 1
            else:
                raise FilterError("unterminated string")
            tokens.append(Token("STRING", source[start + 1:i - 1]))
            continue
        if ch == "$":
            m = re.match(r"\$([A-Za-z_][A-Za-z0-9_]*)", source[i:])
            if not m:
                raise FilterError("bad variable")
            tokens.append(Token("VAR", m.group(1)))
            i += m.end()
            continue
        if ch == "@":
            m = re.match(r"@([A-Za-z_][A-Za-z0-9_]*)", source[i:])
            if not m:
                raise FilterError("bad format token")
            tokens.append(Token("FORMAT", m.group(1)))
            i += m.end()
            continue
        if ch.isdigit():
            m = re.match(r"(?:\d+\.\d*|\.\d+|\d+)(?:[eE][+-]?\d+)?", source[i:])
            raw = m.group(0)
            if any(c in raw for c in ".eE"):
                value = float(raw)
            else:
                value = int(raw)
            tokens.append(Token("NUMBER", value))
            i += m.end()
            if i < n and source[i] == "." and raw.endswith("."):
                raise FilterError("bad number")
            continue
        if ch.isalpha() or ch == "_":
            m = re.match(r"[A-Za-z_][A-Za-z0-9_]*", source[i:])
            word = m.group(0)
            tokens.append(Token("IDENT", word))
            i += m.end()
            continue
        for op in MULTI_OPS:
            if source.startswith(op, i):
                tokens.append(Token("OP", op))
                i += len(op)
                break
        else:
            if ch in SINGLE:
                tokens.append(Token("OP", ch))
                i += 1
            else:
                raise FilterError(f"unexpected character {ch!r}")
    tokens.append(Token("EOF", None))
    return tokens


# ---------------------------------------------------------------------------
# Parser

ASSIGN_OPS = {"=", "|=", "+=", "-=", "*=", "/=", "%="}


class Parser:
    def __init__(self, source: str):
        self.tokens = lex(source)
        self.pos = 0

    def peek(self, offset=0):
        return self.tokens[self.pos + offset]

    def take(self, kind=None, value=None):
        tok = self.peek()
        if kind is not None and tok.kind != kind:
            raise FilterError(f"expected {kind}, got {tok}")
        if value is not None and tok.value != value:
            raise FilterError(f"expected {value!r}, got {tok}")
        self.pos += 1
        return tok

    def accept(self, kind=None, value=None):
        tok = self.peek()
        if kind is not None and tok.kind != kind:
            return False
        if value is not None and tok.value != value:
            return False
        self.pos += 1
        return True

    def parse(self):
        node = self.parse_pipe()
        if self.peek().kind != "EOF":
            raise FilterError(f"unexpected trailing token {self.peek()}")
        return node

    def parse_pipe(self, allow_comma=True):
        # `as` binds around the input that reaches it: in
        # `a | b as $x | c`, `b` and `c` both see the outputs of `a`.
        node = self.parse_comma(allow_comma)
        if self.peek().kind == "IDENT" and self.peek().value == "as":
            self.take()
            var = self.take("VAR").value
            self.take("OP", "|")
            body = self.parse_pipe()
            return ("as", node, var, body)
        while self.accept("OP", "|"):
            rhs = self.parse_comma(allow_comma)
            if self.peek().kind == "IDENT" and self.peek().value == "as":
                self.take()
                var = self.take("VAR").value
                self.take("OP", "|")
                body = self.parse_pipe()
                rhs = ("as", rhs, var, body)
            node = ("pipe", node, rhs)
        return node

    def parse_comma(self, allow_comma=True):
        node = self.parse_assign()
        if allow_comma:
            while self.accept("OP", ","):
                rhs = self.parse_assign()
                node = ("comma", node, rhs)
        return node

    def parse_assign(self):
        node = self.parse_alt()
        if self.peek().kind == "OP" and self.peek().value in ASSIGN_OPS:
            op = self.take().value
            rhs = self.parse_assign_rhs()
            return ("assign", op, node, rhs)
        return node

    def parse_assign_rhs(self):
        # RHS of an assignment is an alternative/arithmetic expression; a
        # following pipe belongs to the enclosing pipeline.
        return self.parse_alt()

    def parse_alt(self):
        node = self.parse_or()
        while self.accept("OP", "//"):
            rhs = self.parse_or()
            node = ("alt", node, rhs)
        return node

    def parse_or(self):
        node = self.parse_and()
        while self.peek().kind == "IDENT" and self.peek().value == "or":
            self.take()
            rhs = self.parse_and()
            node = ("or", node, rhs)
        return node

    def parse_and(self):
        node = self.parse_cmp()
        while self.peek().kind == "IDENT" and self.peek().value == "and":
            self.take()
            rhs = self.parse_cmp()
            node = ("and", node, rhs)
        return node

    def parse_cmp(self):
        node = self.parse_add()
        while self.peek().kind == "OP" and self.peek().value in ("==", "!=", "<", ">", "<=", ">="):
            op = self.take().value
            rhs = self.parse_add()
            node = ("bin", op, node, rhs)
        return node

    def parse_add(self):
        node = self.parse_mul()
        while self.peek().kind == "OP" and self.peek().value in ("+", "-"):
            op = self.take().value
            rhs = self.parse_mul()
            node = ("bin", op, node, rhs)
        return node

    def parse_mul(self):
        node = self.parse_unary()
        while self.peek().kind == "OP" and self.peek().value in ("*", "/", "%"):
            op = self.take().value
            rhs = self.parse_unary()
            node = ("bin", op, node, rhs)
        return node

    def parse_unary(self):
        if self.accept("OP", "-"):
            return ("neg", self.parse_unary())
        return self.parse_postfix()

    def parse_postfix(self):
        node = self.parse_primary()
        while True:
            if self.accept("OP", "."):
                if self.peek().kind == "IDENT":
                    key = self.take().value
                    optional = bool(self.accept("OP", "?"))
                    node = ("field", node, key, optional)
                    continue
                if self.peek().kind == "STRING":
                    keytok = self.take()
                    keynode = self.build_string(keytok.value)
                    key = keynode[1] if keynode[0] == "lit" else ""
                    optional = bool(self.accept("OP", "?"))
                    node = ("field", node, key, optional)
                    continue
                if self.accept("OP", "["):
                    node = self.parse_bracket(node)
                    continue
                raise FilterError("bad postfix field")
            if self.accept("OP", "["):
                node = self.parse_bracket(node)
                continue
            if self.accept("OP", "?"):
                node = ("optional", node)
                continue
            break
        return node

    def parse_bracket(self, base):
        if self.accept("OP", "]"):
            return ("iterate", base)
        start = None
        if not (self.peek().kind == "OP" and self.peek().value == ":"):
            start = self.parse_pipe()
        if self.accept("OP", ":"):
            end = None
            if not (self.peek().kind == "OP" and self.peek().value == "]"):
                end = self.parse_pipe()
            self.take("OP", "]")
            return ("slice", base, start, end)
        self.take("OP", "]")
        return ("index", base, start)

    def parse_object_key(self):
        tok = self.peek()
        if tok.kind == "IDENT" and tok.value not in KEYWORDS:
            self.take()
            return ("lit", tok.value)
        if tok.kind == "STRING":
            self.take()
            return self.build_string(tok.value)
        if tok.kind == "OP" and tok.value == "(":
            self.take()
            node = self.parse_pipe()
            self.take("OP", ")")
            return node
        raise FilterError(f"bad object key {tok}")

    def parse_primary(self):
        tok = self.peek()
        if tok.kind == "NUMBER":
            self.take()
            return ("lit", tok.value)
        if tok.kind == "STRING":
            self.take()
            return self.build_string(tok.value)
        if tok.kind == "VAR":
            self.take()
            return ("var", tok.value)
        if tok.kind == "FORMAT":
            self.take()
            return ("format", tok.value)
        if tok.kind == "OP":
            if tok.value == ".":
                self.take()
                # `.foo`, `.[...]`, `.[]`, or bare `.`
                if self.peek().kind == "IDENT" and self.peek().value not in KEYWORDS:
                    key = self.take().value
                    optional = bool(self.accept("OP", "?"))
                    if self.accept("OP", "["):
                        node = ("field", ("input",), key, optional)
                        return self.parse_bracket(node)
                    return ("field", ("input",), key, optional)
                if self.peek().kind == "STRING":
                    raw = self.take().value
                    keynode = self.build_string(raw)
                    key = keynode[1] if keynode[0] == "lit" else ""
                    optional = bool(self.accept("OP", "?"))
                    if self.accept("OP", "["):
                        node = ("field", ("input",), key, optional)
                        return self.parse_bracket(node)
                    return ("field", ("input",), key, optional)
                if self.accept("OP", "["):
                    return self.parse_bracket(("input",))
                return ("input",)
            if tok.value == "..":
                self.take()
                return ("recurse",)
            if tok.value == "(":
                self.take()
                node = self.parse_pipe()
                self.take("OP", ")")
                return node
            if tok.value == "[":
                self.take()
                if self.accept("OP", "]"):
                    return ("array", ("empty",))
                inner = self.parse_pipe()
                self.take("OP", "]")
                return ("array", inner)
            if tok.value == "{":
                self.take()
                pairs = []
                if self.accept("OP", "}"):
                    return ("object", pairs)
                while True:
                    if self.peek().kind in ("IDENT", "STRING"):
                        if self.peek().kind == "IDENT" and self.peek().value in KEYWORDS:
                            raise FilterError("keyword as object key")
                        keytok = self.take()
                        keynode = self.build_string(keytok.value) if keytok.kind == "STRING" else ("lit", keytok.value)
                    elif self.peek().kind == "OP" and self.peek().value == "(":
                        self.take()
                        keynode = self.parse_pipe()
                        self.take("OP", ")")
                    else:
                        raise FilterError(f"bad object key {self.peek()}")
                    if self.accept("OP", ":"):
                        value = self.parse_pipe(allow_comma=False)
                    else:
                        # shorthand `{foo}` means key "foo", value .foo
                        if keynode[0] != "lit":
                            raise FilterError("bad shorthand key")
                        value = ("field", ("input",), keynode[1], False)
                    pairs.append((keynode, value))
                    if self.accept("OP", ","):
                        continue
                    self.take("OP", "}")
                    break
                return ("object", pairs)
        if tok.kind == "IDENT":
            word = tok.value
            if word == "true":
                self.take()
                return ("lit", True)
            if word == "false":
                self.take()
                return ("lit", False)
            if word == "null":
                self.take()
                return ("lit", None)
            if word == "empty":
                self.take()
                return ("empty",)
            if word == "if":
                self.take()
                cond = self.parse_pipe()
                if not (self.peek().kind == "IDENT" and self.peek().value == "then"):
                    raise FilterError("expected then")
                self.take()
                then = self.parse_pipe()
                elifs = []
                while self.peek().kind == "IDENT" and self.peek().value == "elif":
                    self.take()
                    c = self.parse_pipe()
                    if not (self.peek().kind == "IDENT" and self.peek().value == "then"):
                        raise FilterError("expected then")
                    self.take()
                    t = self.parse_pipe()
                    elifs.append((c, t))
                other = ("input",)
                if self.peek().kind == "IDENT" and self.peek().value == "else":
                    self.take()
                    other = self.parse_pipe()
                if not (self.peek().kind == "IDENT" and self.peek().value == "end"):
                    raise FilterError("expected end")
                self.take()
                return ("if", cond, then, elifs, other)
            if word == "try":
                self.take()
                body = self.parse_pipe()
                handler = ("empty",)
                if self.peek().kind == "IDENT" and self.peek().value == "catch":
                    self.take()
                    handler = self.parse_pipe()
                return ("try", body, handler)
            if word in KEYWORDS:
                raise FilterError(f"unexpected keyword {word}")
            self.take()
            if self.accept("OP", "("):
                args = []
                if not self.accept("OP", ")"):
                    args.append(self.parse_pipe())
                    while self.accept("OP", ";"):
                        args.append(self.parse_pipe())
                    self.take("OP", ")")
                return ("call", word, args)
            return ("call", word, [])
        raise FilterError(f"unexpected token {tok}")

    def build_string(self, raw):
        # JSON-style escapes plus \(expr) interpolation.
        parts = []
        lit = []
        i = 0
        n = len(raw)
        while i < n:
            if raw.startswith("\\(", i):
                if lit:
                    parts.append(("lit", "".join(lit)))
                    lit = []
                i += 2
                start = i
                depth = 1
                while i < n and depth:
                    if raw[i] == "\\":
                        i += 2
                        continue
                    if raw[i] == "(":
                        depth += 1
                    elif raw[i] == ")":
                        depth -= 1
                        if depth == 0:
                            break
                    i += 1
                expr = raw[start:i]
                i += 1
                parts.append(("expr", Parser(expr).parse()))
                continue
            if raw[i] == "\\":
                if i + 1 >= n:
                    raise FilterError("bad escape")
                nxt = raw[i + 1]
                mapping = {
                    '"': '"', "\\": "\\", "/": "/", "b": "\b",
                    "f": "\f", "n": "\n", "r": "\r", "t": "\t",
                }
                if nxt == "u":
                    hexs = raw[i + 2:i + 6]
                    if len(hexs) != 4:
                        raise FilterError("bad unicode escape")
                    lit.append(chr(int(hexs, 16)))
                    i += 6
                    continue
                if nxt in mapping:
                    lit.append(mapping[nxt])
                    i += 2
                    continue
                lit.append(nxt)
                i += 2
                continue
            lit.append(raw[i])
            i += 1
        if lit:
            parts.append(("lit", "".join(lit)))
        if not parts:
            return ("lit", "")
        if len(parts) == 1 and parts[0][0] == "lit":
            return ("lit", parts[0][1])
        return ("interp", parts)


# ---------------------------------------------------------------------------
# Evaluator


def truthy(value):
    return not (value is None or value is False)


def jq_type(value):
    if value is None:
        return "null"
    if isinstance(value, bool):
        return "boolean"
    if isinstance(value, (int, float)) and not isinstance(value, bool):
        return "number"
    if isinstance(value, str):
        return "string"
    if isinstance(value, list):
        return "array"
    if isinstance(value, dict):
        return "object"
    return "unknown"


def jq_equal(a, b):
    ta, tb = jq_type(a), jq_type(b)
    if ta != tb:
        # The legacy JSON filter treats 1 == 1.0 as true; both are numbers here.
        return False
    if ta == "array":
        return len(a) == len(b) and all(jq_equal(x, y) for x, y in zip(a, b))
    if ta == "object":
        return set(a) == set(b) and all(jq_equal(a[k], b[k]) for k in a)
    if ta == "number":
        return float(a) == float(b)
    return a == b


def sort_key(value):
    t = jq_type(value)
    order = {"null": 0, "boolean": 1, "number": 2, "string": 3, "array": 4, "object": 5}
    if t == "null":
        k = None
    elif t == "boolean":
        k = 1 if value else 0
    elif t == "number":
        k = float(value)
    elif t == "string":
        k = value
    elif t == "array":
        k = [sort_key(x) for x in value]
    else:
        k = sorted((str(k2), sort_key(v2)) for k2, v2 in value.items())
    return (order[t], k)


def to_string(value, raw_strings=False):
    if isinstance(value, str):
        return value
    if value is None:
        return "null"
    if value is True:
        return "true"
    if value is False:
        return "false"
    if isinstance(value, (int, float)):
        return format_number(value)
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"))


def format_number(value):
    if isinstance(value, int):
        return str(value)
    if math.isfinite(value) and value == int(value):
        # Preserve a decimal marker only when the original value was a float
        # literal; arithmetic in this evaluator uses ints when exact.
        return str(int(value))
    return repr(value)


def eval_path_get(value, path):
    cur = value
    for key in path:
        if isinstance(cur, dict):
            cur = cur.get(key)
        elif isinstance(cur, list) and isinstance(key, int):
            try:
                cur = cur[key]
            except IndexError:
                return None
        elif cur is None:
            return None
        else:
            raise EvalError(f"cannot index {jq_type(cur)} with {key!r}")
    return cur


def eval_path_set(value, path, new_value):
    if not path:
        return new_value
    out = copy.deepcopy(value)
    cur = out
    for idx, key in enumerate(path[:-1]):
        nxt = path[idx + 1]
        if isinstance(cur, dict):
            if key not in cur or cur[key] is None:
                cur[key] = [] if isinstance(nxt, int) else {}
            cur = cur[key]
        elif isinstance(cur, list) and isinstance(key, int):
            cur = cur[key]
        else:
            raise EvalError(f"cannot set path through {jq_type(cur)}")
        if cur is None:
            cur = [] if isinstance(nxt, int) else {}
    last = path[-1]
    if isinstance(cur, dict) and isinstance(last, str):
        cur[last] = new_value
    elif isinstance(cur, list) and isinstance(last, int):
        if last < 0:
            last = len(cur) + last
        if last < 0 or last > len(cur):
            raise EvalError("array index out of bounds")
        if last == len(cur):
            cur.append(new_value)
        else:
            cur[last] = new_value
    else:
        raise EvalError(f"cannot set {last!r} on {jq_type(cur)}")
    return out


def eval_path_delete(value, path):
    if not path:
        return None
    out = copy.deepcopy(value)
    cur = out
    for key in path[:-1]:
        if isinstance(cur, dict):
            if key not in cur:
                return out
            cur = cur[key]
        elif isinstance(cur, list) and isinstance(key, int):
            try:
                cur = cur[key]
            except IndexError:
                return out
        else:
            return out
    last = path[-1]
    if isinstance(cur, dict):
        cur.pop(last, None)
    elif isinstance(cur, list) and isinstance(last, int):
        if last < 0:
            last += len(cur)
        if 0 <= last < len(cur):
            cur.pop(last)
    return out


class Context:
    def __init__(self, inputs=None):
        self.inputs = list(inputs or [])
        self.input_pos = 0

    def next_input(self):
        if self.input_pos >= len(self.inputs):
            raise EvalError("break")
        value = self.inputs[self.input_pos]
        self.input_pos += 1
        return value


def eval_node(node, inp, env, ctx):
    kind = node[0]
    if kind == "input":
        return [inp]
    if kind == "lit":
        return [node[1]]
    if kind == "var":
        if node[1] in env:
            return [env[node[1]]]
        raise EvalError(f"undefined variable ${node[1]}")
    if kind == "empty":
        return []
    if kind == "recurse":
        out = [inp]
        if isinstance(inp, dict):
            for v in inp.values():
                out.extend(eval_node(("recurse",), v, env, ctx))
        elif isinstance(inp, list):
            for v in inp:
                out.extend(eval_node(("recurse",), v, env, ctx))
        return out
    if kind == "interp":
        out = []
        for part in node[1]:
            if part[0] == "lit":
                out.append(part[1])
            else:
                vals = eval_node(part[1], inp, env, ctx)
                out.append(to_string(vals[0]) if vals else "")
        return ["".join(out)]
    if kind == "field":
        base, key, optional = node[1], node[2], node[3]
        results = []
        for value in eval_node(base, inp, env, ctx):
            if isinstance(value, dict):
                results.append(value.get(key))
            elif value is None:
                results.append(None)
            elif optional:
                continue
            else:
                raise EvalError(f"cannot index {jq_type(value)} with {key!r}")
        return results
    if kind == "index":
        base, index_expr = node[1], node[2]
        results = []
        for value in eval_node(base, inp, env, ctx):
            for idx in eval_node(index_expr, inp, env, ctx):
                if isinstance(value, dict):
                    results.append(value.get(idx))
                elif isinstance(value, list):
                    if not isinstance(idx, int):
                        raise EvalError("array index must be integer")
                    try:
                        results.append(value[idx])
                    except IndexError:
                        results.append(None)
                elif isinstance(value, str):
                    if not isinstance(idx, int):
                        raise EvalError("string index must be integer")
                    try:
                        results.append(value[idx])
                    except IndexError:
                        results.append(None)
                elif value is None:
                    results.append(None)
                else:
                    raise EvalError(f"cannot index {jq_type(value)}")
        return results
    if kind == "slice":
        base, start_node, end_node = node[1], node[2], node[3]
        results = []
        for value in eval_node(base, inp, env, ctx):
            starts = [None] if start_node is None else eval_node(start_node, inp, env, ctx)
            ends = [None] if end_node is None else eval_node(end_node, inp, env, ctx)
            for start in starts:
                for end in ends:
                    if isinstance(value, (list, str)):
                        results.append(value[start:end])
                    elif value is None:
                        results.append(None)
                    else:
                        raise EvalError(f"cannot slice {jq_type(value)}")
        return results
    if kind == "iterate":
        base = node[1]
        results = []
        for value in eval_node(base, inp, env, ctx):
            if isinstance(value, list):
                results.extend(value)
            elif isinstance(value, dict):
                results.extend(value.values())
            elif value is None:
                raise EvalError("cannot iterate over null")
            else:
                raise EvalError(f"cannot iterate over {jq_type(value)}")
        return results
    if kind == "optional":
        try:
            return eval_node(node[1], inp, env, ctx)
        except EvalError:
            return []
    if kind == "pipe":
        results = []
        for value in eval_node(node[1], inp, env, ctx):
            results.extend(eval_node(node[2], value, env, ctx))
        return results
    if kind == "comma":
        return eval_node(node[1], inp, env, ctx) + eval_node(node[2], inp, env, ctx)
    if kind == "array":
        return [eval_node(node[1], inp, env, ctx)]
    if kind == "object":
        pairs = node[1]
        objects = [{}]
        for key_node, val_node in pairs:
            keys = eval_node(key_node, inp, env, ctx)
            vals = eval_node(val_node, inp, env, ctx)
            if not vals:
                continue
            key = keys[0] if keys else None
            if not isinstance(key, str):
                key = to_string(key)
            new_objects = []
            for obj in objects:
                for val in vals:
                    o = dict(obj)
                    o[key] = val
                    new_objects.append(o)
            objects = new_objects
        return objects
    if kind == "as":
        results = []
        for bound in eval_node(node[1], inp, env, ctx):
            new_env = dict(env)
            new_env[node[2]] = bound
            results.extend(eval_node(node[3], inp, new_env, ctx))
        return results
    if kind == "alt":
        left = [v for v in eval_node(node[1], inp, env, ctx) if truthy(v)]
        if left:
            return left
        return eval_node(node[2], inp, env, ctx)
    if kind in ("and", "or"):
        left = eval_node(node[1], inp, env, ctx)
        right = eval_node(node[2], inp, env, ctx)
        out = []
        for a in left:
            for b in right:
                out.append(truthy(a) and truthy(b) if kind == "and" else truthy(a) or truthy(b))
        return out
    if kind == "neg":
        out = []
        for v in eval_node(node[1], inp, env, ctx):
            if not isinstance(v, (int, float)) or isinstance(v, bool):
                raise EvalError("cannot negate non-number")
            out.append(-v)
        return out
    if kind == "bin":
        op, a_node, b_node = node[1], node[2], node[3]
        left = eval_node(a_node, inp, env, ctx)
        right = eval_node(b_node, inp, env, ctx)
        out = []
        for a in left:
            for b in right:
                out.append(binary_op(op, a, b))
        return out
    if kind == "if":
        cond, then_node, elifs, else_node = node[1], node[2], node[3], node[4]
        vals = eval_node(cond, inp, env, ctx)
        c = vals[0] if vals else None
        if truthy(c):
            return eval_node(then_node, inp, env, ctx)
        for ec, et in elifs:
            ev = eval_node(ec, inp, env, ctx)
            if ev and truthy(ev[0]):
                return eval_node(et, inp, env, ctx)
        return eval_node(else_node, inp, env, ctx)
    if kind == "try":
        try:
            return eval_node(node[1], inp, env, ctx)
        except EvalError as exc:
            return eval_node(node[2], inp, env, ctx) if node[2][0] != "empty" else []
    if kind == "assign":
        op, lhs, rhs_node = node[1], node[2], node[3]
        paths = collect_paths(lhs, inp, env, ctx)
        if op == "=":
            rhs_vals = eval_node(rhs_node, inp, env, ctx)
            out = []
            for result in rhs_vals:
                updated = copy.deepcopy(inp)
                for path in paths:
                    updated = eval_path_set(updated, path, copy.deepcopy(result))
                out.append(updated)
            return out
        if op == "|=":
            if not paths:
                return [inp]
            out = copy.deepcopy(inp)
            for path in paths:
                old = eval_path_get(out, path)
                vals = eval_node(rhs_node, old, env, ctx)
                if not vals:
                    out = eval_path_delete(out, path)
                else:
                    out = eval_path_set(out, path, copy.deepcopy(vals[0]))
            return [out]
        op_base = op[0]
        rhs_vals = eval_node(rhs_node, inp, env, ctx)
        out = []
        for result in rhs_vals:
            updated = copy.deepcopy(inp)
            for path in paths:
                old = eval_path_get(updated, path)
                updated = eval_path_set(updated, path, binary_op(op_base, old, result))
            out.append(updated)
        return out
    if kind == "format":
        return [format_value(node[1], inp)]
    if kind == "call":
        return eval_call(node[1], node[2], inp, env, ctx)
    raise EvalError(f"unknown node {kind}")


def binary_op(op, a, b):
    if op == "+":
        if a is None:
            return b
        if b is None:
            return a
        if isinstance(a, str) and isinstance(b, str):
            return a + b
        if isinstance(a, list) and isinstance(b, list):
            return a + b
        if isinstance(a, dict) and isinstance(b, dict):
            out = dict(a)
            out.update(b)
            return out
        if isinstance(a, (int, float)) and not isinstance(a, bool) and isinstance(b, (int, float)) and not isinstance(b, bool):
            return a + b
        raise EvalError("cannot add values")
    if op == "-":
        if isinstance(a, list) and isinstance(b, list):
            return [x for x in a if not any(jq_equal(x, y) for y in b)]
        if isinstance(a, (int, float)) and isinstance(b, (int, float)) and not isinstance(a, bool) and not isinstance(b, bool):
            return a - b
        raise EvalError("cannot subtract values")
    if op == "*":
        if isinstance(a, (int, float)) and isinstance(b, (int, float)) and not isinstance(a, bool) and not isinstance(b, bool):
            return a * b
        if isinstance(a, str) and isinstance(b, int):
            return a * b
        if isinstance(a, dict) and isinstance(b, dict):
            out = copy.deepcopy(a)
            for k, v in b.items():
                if k in out and isinstance(out[k], dict) and isinstance(v, dict):
                    out[k] = binary_op("*", out[k], v)
                else:
                    out[k] = copy.deepcopy(v)
            return out
        raise EvalError("cannot multiply values")
    if op == "/":
        if isinstance(a, (int, float)) and isinstance(b, (int, float)) and not isinstance(a, bool) and not isinstance(b, bool):
            if b == 0:
                raise EvalError("division by zero")
            if isinstance(a, int) and isinstance(b, int) and a % b == 0:
                return a // b
            return a / b
        if isinstance(a, str) and isinstance(b, str):
            return a.split(b)
        raise EvalError("cannot divide values")
    if op == "%":
        if isinstance(a, (int, float)) and isinstance(b, (int, float)) and not isinstance(a, bool) and not isinstance(b, bool):
            if b == 0:
                raise EvalError("modulo by zero")
            return a % b
        raise EvalError("cannot modulo values")
    if op == "==":
        return jq_equal(a, b)
    if op == "!=":
        return not jq_equal(a, b)
    if op in ("<", ">", "<=", ">="):
        ka, kb = sort_key(a), sort_key(b)
        if op == "<":
            return ka < kb
        if op == ">":
            return ka > kb
        if op == "<=":
            return ka <= kb
        return ka >= kb
    raise EvalError(f"unknown operator {op}")


def collect_paths(node, inp, env, ctx):
    if node[0] == "input":
        return [()]
    if node[0] in ("field", "index"):
        if node[0] == "field":
            base, key = node[1], node[2]
            tails = [key]
        else:
            base = node[1]
            idxs = eval_node(node[2], inp, env, ctx)
            tails = [idxs[0]] if idxs else []
        paths = []
        for p in collect_paths(base, inp, env, ctx):
            for tail in tails:
                paths.append(p + (tail,))
        return paths
    if node[0] == "optional":
        try:
            return collect_paths(node[1], inp, env, ctx)
        except EvalError:
            return []
    if node[0] == "comma":
        return collect_paths(node[1], inp, env, ctx) + collect_paths(node[2], inp, env, ctx)
    if node[0] == "iterate":
        paths = []
        for p in collect_paths(node[1], inp, env, ctx):
            value = eval_path_get(inp, p)
            if isinstance(value, list):
                paths.extend(p + (i,) for i in range(len(value)))
            elif isinstance(value, dict):
                paths.extend(p + (k,) for k in value)
        return paths
    raise EvalError(f"unsupported assignment target {node[0]}")


def format_value(name, value):
    if name == "tsv":
        if isinstance(value, list):
            def cell(v):
                if v is None:
                    return ""
                if v is True:
                    return "true"
                if v is False:
                    return "false"
                if isinstance(v, (dict, list)):
                    return json.dumps(v, ensure_ascii=False, separators=(",", ":"))
                return str(v).replace("\t", "\\t").replace("\n", "\\n").replace("\r", "\\r")
            return "\t".join(cell(v) for v in value)
        return to_string(value)
    if name == "csv":
        if isinstance(value, list):
            def cell(v):
                s = "" if v is None else to_string(v)
                if any(c in s for c in ',"\n\r'):
                    s = '"' + s.replace('"', '""') + '"'
                return s
            return ",".join(cell(v) for v in value)
        return to_string(value)
    if name == "json":
        return json.dumps(value, ensure_ascii=False, separators=(",", ":"))
    if name == "text":
        return to_string(value)
    if name == "sh":
        if isinstance(value, list):
            return " ".join("'" + str(v).replace("'", "'\\''") + "'" for v in value)
        return "'" + str(value).replace("'", "'\\''") + "'"
    if name == "uri":
        from urllib.parse import quote
        return quote(to_string(value), safe="")
    raise EvalError(f"unsupported format @{name}")


def eval_call(name, arg_nodes, inp, env, ctx):
    def args():
        return [eval_node(n, inp, env, ctx) for n in arg_nodes]

    if name == "length":
        if isinstance(inp, (list, dict, str)):
            return [len(inp)]
        if inp is None:
            return [0]
        if isinstance(inp, (int, float)) and not isinstance(inp, bool):
            return [abs(inp)]
        raise EvalError("length on unsupported value")
    if name == "type":
        return [jq_type(inp)]
    if name == "tostring":
        return [to_string(inp)]
    if name == "tonumber":
        if isinstance(inp, (int, float)) and not isinstance(inp, bool):
            return [inp]
        if isinstance(inp, str):
            try:
                return [json.loads(inp)]
            except Exception:
                raise EvalError("cannot parse number")
        raise EvalError("tonumber on unsupported value")
    if name == "tojson":
        return [json.dumps(inp, ensure_ascii=False, separators=(",", ":"))]
    if name == "fromjson":
        if not isinstance(inp, str):
            raise EvalError("fromjson requires string")
        try:
            return [json.loads(inp)]
        except Exception:
            raise EvalError("invalid json")
    if name == "keys":
        if isinstance(inp, dict):
            return [sorted(inp.keys())]
        if isinstance(inp, list):
            return [list(range(len(inp)))]
        raise EvalError("keys on unsupported value")
    if name == "keys_unsorted":
        if isinstance(inp, dict):
            return [list(inp.keys())]
        if isinstance(inp, list):
            return [list(range(len(inp)))]
        raise EvalError("keys on unsupported value")
    if name == "values":
        return [inp] if inp is not None else []
    if name == "objects":
        return [inp] if isinstance(inp, dict) else []
    if name == "arrays":
        return [inp] if isinstance(inp, list) else []
    if name == "iterables":
        return [inp] if isinstance(inp, (list, dict)) else []
    if name == "scalars":
        return [inp] if not isinstance(inp, (list, dict)) else []
    if name == "nulls":
        return [inp] if inp is None else []
    if name == "booleans":
        return [inp] if isinstance(inp, bool) else []
    if name == "numbers":
        return [inp] if isinstance(inp, (int, float)) and not isinstance(inp, bool) else []
    if name == "strings":
        return [inp] if isinstance(inp, str) else []
    if name == "not":
        return [not truthy(inp)]
    if name == "empty":
        return []
    if name == "has":
        out = []
        for seq in args():
            for key in seq:
                if isinstance(inp, dict):
                    out.append(key in inp)
                elif isinstance(inp, list) and isinstance(key, int):
                    out.append(0 <= key < len(inp))
                else:
                    out.append(False)
        return out
    if name == "contains":
        out = []
        for seq in args():
            for other in seq:
                if isinstance(inp, str) and isinstance(other, str):
                    out.append(other in inp)
                elif isinstance(inp, list) and isinstance(other, list):
                    out.append(all(any(jq_equal(x, y) for x in inp) for y in other))
                elif isinstance(inp, dict) and isinstance(other, dict):
                    out.append(all(k in inp and jq_equal(inp[k], v) for k, v in other.items()))
                else:
                    out.append(jq_equal(inp, other))
        return out
    if name in ("startswith", "endswith"):
        out = []
        for seq in args():
            for other in seq:
                if not isinstance(inp, str) or not isinstance(other, str):
                    raise EvalError(f"{name} requires strings")
                out.append(inp.startswith(other) if name == "startswith" else inp.endswith(other))
        return out
    if name == "index":
        out = []
        for seq in args():
            for needle in seq:
                if isinstance(inp, list):
                    found = None
                    for i, v in enumerate(inp):
                        if jq_equal(v, needle):
                            found = i
                            break
                    out.append(found)
                elif isinstance(inp, str):
                    out.append(inp.find(to_string(needle)) if inp.find(to_string(needle)) >= 0 else None)
                else:
                    out.append(None)
        return out
    if name == "rindex":
        out = []
        for seq in args():
            for needle in seq:
                if isinstance(inp, list):
                    found = None
                    for i in range(len(inp) - 1, -1, -1):
                        if jq_equal(inp[i], needle):
                            found = i
                            break
                    out.append(found)
                elif isinstance(inp, str):
                    pos = inp.rfind(to_string(needle))
                    out.append(pos if pos >= 0 else None)
                else:
                    out.append(None)
        return out
    if name == "split":
        out = []
        for seq in args():
            for sep in seq:
                if isinstance(inp, str) and isinstance(sep, str):
                    out.append(inp.split(sep) if sep else list(inp))
                else:
                    raise EvalError("split requires strings")
        return out
    if name == "join":
        out = []
        for seq in args():
            for sep in seq:
                if not isinstance(inp, list):
                    raise EvalError("join requires array")
                out.append(str(sep).join("" if v is None else to_string(v) for v in inp))
        return out
    if name == "map":
        arg = arg_nodes[0]
        if isinstance(inp, list):
            out = []
            for item in inp:
                out.extend(eval_node(arg, item, env, ctx))
            return [out]
        if isinstance(inp, dict):
            return [eval_node(arg, v, env, ctx) for v in inp.values()]
        if inp is None:
            return [None]
        raise EvalError("map on unsupported value")
    if name == "map_values":
        arg = arg_nodes[0]
        out = []
        for seq in [inp]:
            if isinstance(seq, list):
                vals = []
                for item in seq:
                    r = eval_node(arg, item, env, ctx)
                    if r:
                        vals.append(r[0])
                out.append(vals)
            elif isinstance(seq, dict):
                vals = {}
                for k, v in seq.items():
                    r = eval_node(arg, v, env, ctx)
                    if r:
                        vals[k] = r[0]
                out.append(vals)
        return out
    if name == "select":
        arg = arg_nodes[0]
        vals = eval_node(arg, inp, env, ctx)
        return [inp for v in vals if truthy(v)]
    if name in ("all", "any"):
        if len(arg_nodes) == 0:
            # jq `all` / `any` with no filter test each element of the input
            # array/object for truthiness (scalars fail to iterate).
            if isinstance(inp, list):
                items = inp
            elif isinstance(inp, dict):
                items = list(inp.values())
            else:
                raise EvalError("Cannot iterate over %s" % type(inp).__name__)
            if name == "all":
                return [all(truthy(v) for v in items)]
            return [any(truthy(v) for v in items)]
        if len(arg_nodes) == 1:
            if isinstance(inp, list):
                items = inp
            elif isinstance(inp, dict):
                items = list(inp.values())
            else:
                items = [inp]
            vals = []
            for item in items:
                vals.extend(eval_node(arg_nodes[0], item, env, ctx))
            if name == "all":
                return [all(truthy(v) for v in vals)]
            return [any(truthy(v) for v in vals)]
        gen = eval_node(arg_nodes[0], inp, env, ctx)
        results = []
        for g in gen:
            pred = eval_node(arg_nodes[1], g, env, ctx)
            results.append(all(truthy(v) for v in pred) if name == "all" else any(truthy(v) for v in pred))
        return [all(results) if name == "all" else any(results)]
    if name == "sort":
        if not isinstance(inp, list):
            raise EvalError("sort requires array")
        return [sorted(inp, key=sort_key)]
    if name == "sort_by":
        arg = arg_nodes[0]
        if not isinstance(inp, list):
            raise EvalError("sort_by requires array")
        decorated = []
        for i, item in enumerate(inp):
            keys = eval_node(arg, item, env, ctx)
            decorated.append((sort_key(keys[0] if len(keys) == 1 else keys), i, item))
        decorated.sort(key=lambda x: (x[0], x[1]))
        return [[x[2] for x in decorated]]
    if name == "group_by":
        arg = arg_nodes[0]
        if not isinstance(inp, list):
            raise EvalError("group_by requires array")
        groups = {}
        order = []
        for item in inp:
            keys = eval_node(arg, item, env, ctx)
            keyval = keys[0] if len(keys) == 1 else keys
            k = json.dumps(keyval, sort_keys=True, ensure_ascii=False)
            if k not in groups:
                groups[k] = []
                order.append(k)
            groups[k].append(item)
        return [[groups[k] for k in sorted(order, key=lambda x: sort_key(json.loads(x)))]]
    if name == "unique":
        if not isinstance(inp, list):
            raise EvalError("unique requires array")
        out = []
        for item in sorted(inp, key=sort_key):
            if not out or not jq_equal(out[-1], item):
                out.append(item)
        return [out]
    if name == "unique_by":
        arg = arg_nodes[0]
        if not isinstance(inp, list):
            raise EvalError("unique_by requires array")
        decorated = []
        for i, item in enumerate(inp):
            keys = eval_node(arg, item, env, ctx)
            decorated.append((sort_key(keys[0] if len(keys) == 1 else keys), i, item))
        decorated.sort(key=lambda x: (x[0], x[1]))
        out = []
        last = None
        for key, _, item in decorated:
            if not out or key != last:
                out.append(item)
                last = key
        return [out]
    if name == "flatten":
        depth = None
        if arg_nodes:
            vals = eval_node(arg_nodes[0], inp, env, ctx)
            depth = vals[0] if vals else None
        def flat(v, d):
            if not isinstance(v, list) or d == 0:
                return [v]
            out = []
            for x in v:
                if isinstance(x, list):
                    out.extend(flat(x, None if d is None else d - 1))
                else:
                    out.append(x)
            return out
        if not isinstance(inp, list):
            raise EvalError("flatten requires array")
        return [flat(inp, depth)]
    if name == "add":
        if not isinstance(inp, list):
            raise EvalError("add requires array")
        if not inp:
            return [None]
        acc = inp[0]
        for item in inp[1:]:
            acc = binary_op("+", acc, item)
        return [acc]
    if name == "reverse":
        if isinstance(inp, list):
            return [list(reversed(inp))]
        if isinstance(inp, str):
            return [inp[::-1]]
        raise EvalError("reverse requires array or string")
    if name == "first":
        if arg_nodes:
            vals = eval_node(arg_nodes[0], inp, env, ctx)
            return vals[:1]
        if isinstance(inp, list):
            return [inp[0]] if inp else []
        return [inp]
    if name == "last":
        if arg_nodes:
            vals = eval_node(arg_nodes[0], inp, env, ctx)
            return vals[-1:]
        if isinstance(inp, list):
            return [inp[-1]] if inp else []
        return [inp]
    if name == "nth":
        if len(arg_nodes) == 2:
            nvals = eval_node(arg_nodes[0], inp, env, ctx)
            idx = nvals[0] if nvals else 0
            vals = eval_node(arg_nodes[1], inp, env, ctx)
            return vals[idx:idx + 1] if isinstance(idx, int) else []
        vals = eval_node(arg_nodes[0], inp, env, ctx)
        idx = vals[0] if vals else 0
        if isinstance(inp, list):
            return [inp[idx]]
        raise EvalError("nth on non-array")
    if name == "limit":
        nvals = eval_node(arg_nodes[0], inp, env, ctx)
        count = int(nvals[0]) if nvals else 0
        vals = eval_node(arg_nodes[1], inp, env, ctx)
        return vals[:count]
    if name == "range":
        seqs = [eval_node(n, inp, env, ctx) for n in arg_nodes]
        if len(seqs) == 1:
            start, stop, step = 0, seqs[0][0], 1
        elif len(seqs) == 2:
            start, stop, step = seqs[0][0], seqs[1][0], 1
        else:
            start, stop, step = seqs[0][0], seqs[1][0], seqs[2][0]
        out = []
        cur = start
        if step > 0:
            while cur < stop:
                out.append(cur)
                cur += step
        else:
            while cur > stop:
                out.append(cur)
                cur += step
        return out
    if name == "floor":
        return [math.floor(inp)]
    if name == "ceil":
        return [math.ceil(inp)]
    if name == "round":
        return [int(math.floor(inp + 0.5))]
    if name == "sqrt":
        return [math.sqrt(inp)]
    if name == "pow":
        vals = eval_node(arg_nodes[0], inp, env, ctx)
        return [inp ** (vals[0] if vals else 1)]
    if name == "now":
        return [int(time.time())]
    if name == "explode":
        if not isinstance(inp, str):
            raise EvalError("explode requires string")
        return [[ord(c) for c in inp]]
    if name == "implode":
        if not isinstance(inp, list):
            raise EvalError("implode requires array")
        return ["".join(chr(int(x)) for x in inp)]
    if name == "to_entries":
        if isinstance(inp, dict):
            return [[{"key": k, "value": v} for k, v in inp.items()]]
        if isinstance(inp, list):
            return [[{"key": i, "value": v} for i, v in enumerate(inp)]]
        raise EvalError("to_entries requires object or array")
    if name == "from_entries":
        if not isinstance(inp, list):
            raise EvalError("from_entries requires array")
        out = {}
        for entry in inp:
            if not isinstance(entry, dict):
                raise EvalError("from_entries item must be object")
            if "key" in entry:
                k = entry["key"]
            elif "name" in entry:
                k = entry["name"]
            else:
                raise EvalError("from_entries missing key")
            if not isinstance(k, str):
                k = to_string(k)
            out[k] = entry.get("value")
        return [out]
    if name == "with_entries":
        arg = arg_nodes[0]
        if not isinstance(inp, dict):
            raise EvalError("with_entries requires object")
        entries = [{"key": k, "value": v} for k, v in inp.items()]
        out = []
        for entry in entries:
            vals = eval_node(arg, entry, env, ctx)
            out.extend(vals)
        obj = eval_call("from_entries", [], out, env, ctx)[0]
        return [obj]
    if name == "del":
        arg = arg_nodes[0]
        paths = collect_paths(arg, inp, env, ctx)
        out = copy.deepcopy(inp)
        for path in sorted(paths, key=lambda p: [str(x) for x in p], reverse=True):
            out = eval_path_delete(out, path)
        return [out]
    if name == "error":
        vals = eval_node(arg_nodes[0], inp, env, ctx) if arg_nodes else [inp]
        raise EvalError(to_string(vals[0]) if vals else "error")
    if name in ("inputs", "input"):
        if name == "inputs":
            out = []
            while True:
                try:
                    out.append(ctx.next_input())
                except EvalError:
                    break
            return out
        try:
            return [ctx.next_input()]
        except EvalError:
            return []
    if name in ("test", "match", "capture", "scan", "sub", "gsub"):
        vals = eval_node(arg_nodes[0], inp, env, ctx) if arg_nodes else [""]
        pattern = vals[0] if vals else ""
        if not isinstance(inp, str):
            raise EvalError(f"{name} requires string input")
        if name == "test":
            return [re.search(pattern, inp) is not None]
        if name == "gsub":
            repl = eval_node(arg_nodes[1], inp, env, ctx)[0] if len(arg_nodes) > 1 else ""
            return [re.sub(pattern, repl, inp)]
        if name == "sub":
            repl = eval_node(arg_nodes[1], inp, env, ctx)[0] if len(arg_nodes) > 1 else ""
            return [re.sub(pattern, repl, inp, count=1)]
        m = re.search(pattern, inp)
        if not m:
            return []
        if name == "scan":
            return [x.group(0) for x in re.finditer(pattern, inp)]
        if name == "capture":
            return [m.groupdict()]
        return [{"offset": m.start(), "length": len(m.group(0)), "string": m.group(0), "captures": []}]
    if name == "walk":
        arg = arg_nodes[0]
        def walk(v):
            if isinstance(v, list):
                v = [walk(x) for x in v]
            elif isinstance(v, dict):
                v = {k: walk(x) for k, x in v.items()}
            vals = eval_node(arg, v, env, ctx)
            return vals[0] if vals else None
        return [walk(inp)]
    if name == "in":
        return []
    raise EvalError(f"unsupported filter function {name}")


# ---------------------------------------------------------------------------
# CLI


def parse_args(argv):
    flags = {"raw": False, "exit_status": False, "compact": False, "null_input": False,
             "slurp": False, "raw_input": False, "sort_keys": False, "join": False}
    vars = {}
    filter_text = None
    files = []
    end_opts = False
    i = 0
    while i < len(argv):
        arg = argv[i]
        if not end_opts and arg == "--":
            end_opts = True
            i += 1
            continue
        if not end_opts and arg.startswith("--"):
            if arg == "--arg":
                vars[argv[i + 1]] = argv[i + 2]
                i += 3
                continue
            if arg == "--argjson":
                vars[argv[i + 1]] = json.loads(argv[i + 2])
                i += 3
                continue
            if arg == "--slurpfile":
                with open(argv[i + 2], encoding="utf-8") as f:
                    vars[argv[i + 1]] = list(parse_json_stream(f.read()))
                i += 3
                continue
            if arg == "--rawfile":
                with open(argv[i + 2], encoding="utf-8") as f:
                    vars[argv[i + 1]] = f.read()
                i += 3
                continue
            if arg == "--version":
                print("jsonq 1.0")
                sys.exit(0)
            raise SystemExit(f"jsonq: unsupported option {arg}")
        if not end_opts and arg.startswith("-") and arg != "-":
            for ch in arg[1:]:
                if ch == "r":
                    flags["raw"] = True
                elif ch == "e":
                    flags["exit_status"] = True
                elif ch == "c":
                    flags["compact"] = True
                elif ch == "n":
                    flags["null_input"] = True
                elif ch == "s":
                    flags["slurp"] = True
                elif ch == "R":
                    flags["raw_input"] = True
                elif ch == "S":
                    flags["sort_keys"] = True
                elif ch == "j":
                    flags["join"] = True
                elif ch in ("a", "M"):
                    pass
                else:
                    raise SystemExit(f"jsonq: unsupported option -{ch}")
            i += 1
            continue
        if filter_text is None:
            filter_text = arg
        else:
            files.append(arg)
        i += 1
    if filter_text is None:
        raise SystemExit("jsonq: missing filter")
    return flags, vars, filter_text, files


def parse_json_stream(text):
    decoder = json.JSONDecoder()
    idx = 0
    n = len(text)
    while idx < n:
        while idx < n and text[idx].isspace():
            idx += 1
        if idx >= n:
            break
        try:
            value, end = decoder.raw_decode(text, idx)
        except json.JSONDecodeError as exc:
            raise EvalError(f"invalid JSON input: {exc}")
        yield value
        idx = end


def read_input_values(flags, files):
    paths = files or ["-"]
    values = []
    raw_chunks = []
    for path in paths:
        if path == "-":
            text = sys.stdin.read()
        else:
            with open(path, encoding="utf-8") as f:
                text = f.read()
        if flags["raw_input"]:
            raw_chunks.append(text)
        else:
            values.extend(parse_json_stream(text))
    if flags["raw_input"]:
        if flags["slurp"]:
            return ["".join(raw_chunks)]
        lines = []
        for chunk in raw_chunks:
            lines.extend(chunk.splitlines())
        return lines
    if flags["slurp"]:
        return [values]
    return values


def render(value, flags):
    if flags["raw"] and isinstance(value, str):
        return value
    if flags["compact"]:
        return json.dumps(value, ensure_ascii=False, separators=(",", ":"), sort_keys=flags["sort_keys"])
    return json.dumps(value, ensure_ascii=False, indent=2, sort_keys=flags["sort_keys"])


def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    try:
        flags, vars, filter_text, files = parse_args(argv)
        ast = Parser(filter_text).parse()
        if flags["null_input"]:
            if re.search(r"\binputs?\b", filter_text):
                raw_inputs = read_input_values(flags, files)
            else:
                raw_inputs = []
            ctx = Context(raw_inputs)
            inputs = [None]
        else:
            raw_inputs = read_input_values(flags, files)
            ctx = Context([])
            inputs = raw_inputs
        last = None
        had_output = False
        pending = []
        for inp in inputs:
            env = dict(vars)
            outputs = eval_node(ast, inp, env, ctx)
            for out in outputs:
                pending.append(out)
        for out in pending:
            text = render(out, flags)
            if flags["join"]:
                sys.stdout.write(text)
            else:
                sys.stdout.write(text + "\n")
            last = out
            had_output = True
        if flags["exit_status"]:
            if not had_output:
                return 4
            if last is None or last is False:
                return 1
        return 0
    except FilterError as exc:
        print(f"jsonq: filter error: {exc}", file=sys.stderr)
        return 3
    except EvalError as exc:
        print(f"jsonq: error: {exc}", file=sys.stderr)
        return 5
    except SystemExit as exc:
        if isinstance(exc.code, int):
            return exc.code
        print(exc, file=sys.stderr)
        return 2
    except (OSError, json.JSONDecodeError) as exc:
        print(f"jsonq: {exc}", file=sys.stderr)
        return 5


if __name__ == "__main__":
    sys.exit(main())