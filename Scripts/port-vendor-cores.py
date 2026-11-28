#!/usr/bin/env python3
"""Deterministic Kotlin -> Swift translator for the recovered vendor cores.

The generated Kotlin files (SibionicsExactV115GClip.kt, SibionicsExactV116A.kt) are
the output of a mechanical decompiler. They use a small, regular subset of Kotlin,
and this script translates exactly that subset. It is not a general Kotlin
transpiler: any construct outside the subset is a hard error that names the source
line, so a silent mistranslation cannot ship.

Usage (from the JugglucoNG checkout root):

    python3 Scripts/port-vendor-cores.py \
        Common/src/main/java/tk/glucodata/drivers/sibionics/SibionicsExactV115GClip.kt \
        --output SibionicsCore/Sources/SibionicsCore/Pipeline/Vendor/SibionicsExactV115GClip.swift \
        --commit "$(git rev-parse HEAD)" \
        --source-label Common/src/main/java/tk/glucodata/drivers/sibionics/SibionicsExactV115GClip.kt

    # verify the committed output is byte-identical to a fresh run
    python3 Scripts/port-vendor-cores.py <source> --output <file> --commit <sha> --check

A generated file carries the source path, source commit and source SHA-256 in its
header. Output is a pure function of (source bytes, --source-label, --commit,
translator version); nothing else is consulted.

Numeric contract (docs/superpowers/specs/2026-11-28-sibionicskit-design.md):
  Kotlin Int            -> Swift Int32, wrapping arithmetic (&+ &- &* &/ &%)
  Kotlin Long           -> Swift Int64, wrapping arithmetic
  Kotlin Double / Float -> Swift Double / Float, no silent promotion
  Kotlin f32(x)         -> Double(Float(x))           the truncation is the algorithm
  Int.toLong()          -> Int64(x)                   sign-extending
  Long.toInt()          -> Int32(truncatingIfNeeded:) truncating
  Double/Float.toInt()  -> clampToInt32(...)          Kotlin clamps, Swift traps
  Double/Float.toLong() -> clampToInt64(...)
  Integer.compareUnsigned -> compareUnsigned(...) (UInt32 bit-pattern compare)
  kotlin.math.exp/abs   -> Foundation.exp / Swift abs
  kotlin.math.pow(x, y) / x.pow(y) -> Foundation.pow(...) (Float stays Float)
  Kotlin source parens are preserved verbatim, because grouping decides the result
  of the wrapping integer arithmetic and the Float truncations.
  ByteArray             -> ByteBuffer (heap buffer, reference semantics: the
                           recovered code aliases the same bytes through more than
                           one Ptr, which Swift arrays cannot express)
  Ptr.bytes             -> Ptr.buffer (ByteBuffer member rename)
  ByteArray.size        -> ByteBuffer.count
  companion-object consts are hoisted to file scope (same file, same names)
  function parameters are unlabeled (`_`) because every Kotlin call site is
  positional, so call sites stay identical to the source

Declarations named in RUNTIME_SKIP are the shared helper preamble. They are skipped
by name and provided by VendorRuntime.swift, which this script also emits next to
the output; the runtime mirrors the Kotlin preamble line for line. Skipping is not
by name alone: each skipped declaration's token stream must match the recorded
preamble digest and its signature must match RUNTIME_FUNCS, so a core with a
different `f32`, `b`, `sBorrow4` or reader aborts instead of silently borrowing
V115G's helpers. The runtime header records that preamble digest.

File-specific rules (only these; both are required by the task, not by taste):
  * RENAMES gives the two top-level production types a Sibionics prefix:
    ExactV115GClip -> SibionicsExactV115GClip.
  * `kotlin.math.*` and `Integer.*` are the file's only Kotlin-library calls, and
    they are mapped to Foundation/stdlib equivalents (see the table above).
"""

from __future__ import annotations

import argparse
import difflib
import hashlib
import re
import sys
import tempfile
from pathlib import Path

TRANSLATOR_VERSION = "v0.1"
RUNTIME_FILENAME = "VendorRuntime.swift"

# ---------------------------------------------------------------------------
# Names provided by the shared runtime and skipped in the input
# ---------------------------------------------------------------------------

RUNTIME_SKIP = {
    "Ptr",
    "b",
    "C_DONE",
    "f32",
    "uLt",
    "uLe",
    "uGt",
    "uGe",
    "u64ToDouble",
    "sBorrow4",
    "readI32",
    "writeI32",
    "readI64",
    "writeI64",
    "readF32",
    "writeF32",
    "readF64",
    "writeF64",
}

RENAMES = {
    "ExactV115GClip": "SibionicsExactV115GClip",
    "ExactV115GClipResult": "SibionicsExactV115GClipResult",
}

KOTLIN_TO_SWIFT_TYPE = {
    "Int": "Int32",
    "Long": "Int64",
    "Double": "Double",
    "Float": "Float",
    "Boolean": "Bool",
    "ByteArray": "ByteBuffer",
    "Ptr": "Ptr",
    "String": "String",
    "Unit": "Void",
    "Nothing": "Never",
}

RUNTIME_CONSTANTS = {"C_DONE": "Int32"}

INT_TYPES = {"Int32", "Int64"}
FLOAT_TYPES = {"Double", "Float"}

# Free functions provided by the shared runtime: name -> (parameter types, return type)
RUNTIME_FUNCS = {
    "b": (["Bool"], "Int32"),
    "f32": (["Double"], "Double"),
    "uLt": (["Int32", "Int32"], "Bool"),
    "uLe": (["Int32", "Int32"], "Bool"),
    "uGt": (["Int32", "Int32"], "Bool"),
    "uGe": (["Int32", "Int32"], "Bool"),
    "sBorrow4": (["Int32", "Int32"], "Bool"),
    "u64ToDouble": (["Int64"], "Double"),
    "compareUnsigned": (["Int32", "Int32"], "Int32"),
    "readI32": (["Ptr"], "Int32"),
    "readI64": (["Ptr"], "Int64"),
    "readF32": (["Ptr"], "Double"),
    "readF64": (["Ptr"], "Double"),
    "writeI32": (["Ptr", "Int32"], "Void"),
    "writeI64": (["Ptr", "Int64"], "Void"),
    "writeF32": (["Ptr", "Double"], "Void"),
    "writeF64": (["Ptr", "Double"], "Void"),
}

MODIFIERS = {"private", "internal", "public", "protected", "const", "final", "open", "override"}
DECL_START = MODIFIERS | {"fun", "class", "data", "object", "val", "var", "init", "companion"}

# The digest below is over the token stream of the whole skipped set (names
# sorted), so a body change in any helper aborts. Both V115G and V116A declare
# exactly this preamble; a new core with different helpers must update
# VendorRuntime.swift and this digest together, on purpose.
RUNTIME_PREAMBLE_SHA256 = "05077db062898bbdad4fe43af1ff54886bad8e95b4c6a6940341e44b4c019408"

# Kotlin precedence, loosest first: disjunction, conjunction, equality,
# comparison, named checks (`in`), range, additive, multiplicative.
PRECEDENCE = {
    "||": 1,
    "&&": 2,
    "==": 3,
    "!=": 3,
    "<": 4,
    "<=": 4,
    ">": 4,
    ">=": 4,
    "in": 5,
    "..": 6,
    "..<": 6,
    "+": 7,
    "-": 7,
    "*": 8,
    "/": 8,
    "%": 8,
}

COMPARISONS = {"==", "!=", "<", "<=", ">", ">="}
ARITHMETIC = {"+", "-", "*", "/", "%"}
# Swift has no masking division/remainder operators, so `/` and `%` stay as they
# are. Kotlin only diverges from Swift for Int.MIN_VALUE / -1 (Kotlin wraps, Swift
# traps); the integer divisions in these cores are the non-negative `pc / 32`
# dispatch, so the divergence is not reachable. Double/Float keep plain operators.
WRAPPING_OP = {"+": "&+", "-": "&-", "*": "&*", "/": "/", "%": "%"}


class TranslationError(Exception):
    pass


# ---------------------------------------------------------------------------
# Lexer
# ---------------------------------------------------------------------------

TOKEN_RE = re.compile(
    r"""
      (?P<ws>\s+)
    | (?P<line_comment>//[^\n]*)
    | (?P<block_comment>/\*.*?\*/)
    | (?P<string>"(?:[^"\\]|\\.)*")
    | (?P<number>0[xX][0-9a-fA-F]+[Ll]?|\d+\.\d+(?:[eE][+-]?\d+)?[Ff]?|\d+[eE][+-]?\d+[Ff]?|\d+[Ll]?)
    | (?P<ident>[A-Za-z_][A-Za-z0-9_]*)
    | (?P<op>->|\.\.<|\.\.|!=|==|<=|>=|&&|\|\||\+=|-=|\*=|/=|[-+*/%<>=!(){}\[\],.:;@?])
    """,
    re.VERBOSE | re.S,
)


class Token:
    __slots__ = ("kind", "text", "line")

    def __init__(self, kind: str, text: str, line: int) -> None:
        self.kind = kind
        self.text = text
        self.line = line

    def __repr__(self) -> str:  # pragma: no cover - debugging aid
        return f"Token({self.kind},{self.text!r},line {self.line})"


class Comment:
    __slots__ = ("text", "line", "block")

    def __init__(self, text: str, line: int, block: bool) -> None:
        self.text = text
        self.line = line
        self.block = block


def tokenize(source: str):
    tokens: list[Token] = []
    comments: list[Comment] = []
    pos = 0
    line = 1
    length = len(source)
    while pos < length:
        match = TOKEN_RE.match(source, pos)
        if match is None:
            raise TranslationError(f"line {line}: cannot tokenize {source[pos:pos + 40]!r}")
        text = match.group(0)
        kind = match.lastgroup
        pos = match.end()
        if kind == "ws":
            line += text.count("\n")
            continue
        if kind in ("line_comment", "block_comment"):
            comments.append(Comment(text, line, kind == "block_comment"))
            line += text.count("\n")
            continue
        tokens.append(Token(kind, text, line))
        line += text.count("\n")
    tokens.append(Token("eof", "", line))
    return tokens, comments


def parse_number(tok: Token):
    text = tok.text
    if text.startswith(("0x", "0X")):
        digits = text[2:]
        if digits.endswith(("L", "l")):
            return ("lit", text[:-1], "Int64")
        value = int(digits, 16)
        if value > 0x7FFFFFFF:
            raise TranslationError(f"line {tok.line}: hex literal {text} does not fit Kotlin Int")
        return ("lit", text, "Int32")
    if text.endswith(("L", "l")):
        return ("lit", text[:-1], "Int64")
    if "." in text or "e" in text or "E" in text:
        if text.endswith(("F", "f")):
            return ("lit", text[:-1], "Float")
        return ("lit", text, "Double")
    return ("lit", text, "Int32")


# ---------------------------------------------------------------------------
# AST
#
# Expressions:
#   ('lit', text, type) ('bool', value) ('var', name) ('paren', expr)
#   ('bin', op, a, b) ('un', op, expr) ('member', recv, name)
#   ('index', recv, index) ('call', callee, args) ('run', block)
#   args items: expr | ('named', name, expr) | ('lambda', block)
#
# Statements:
#   ('expr', e) ('assign', lhs, op, rhs) ('assign_when', lhs, switch)
#   ('local', mutable, name, type, e) ('return', e|None)
#   ('if', cond, then, else|None) ('while', cond, body) ('for', name, iterable, body)
#   ('block', stmts) ('switch', subject, branches, has_else) ('comment', Comment)
#
# Declarations (every one ends with its comments list):
#   ('fun', name, params, ret, body, mods, comments)
#   ('class', name, kind, ctor_params, members, mods, comments)
#   ('prop', name, type, expr, mods, mutable, comments)
#   ('getter', name, type, expr, mods, comments)
#   ('init', body, comments)
#   ('companion', members, comments)
#   ('comment_decl', Comment)
# ---------------------------------------------------------------------------


class Parser:
    def __init__(self, tokens: list[Token], comments: list[Comment]) -> None:
        self.toks = tokens
        self.i = 0
        self.comments = comments
        self.comment_index = 0
        self.skipped = []

    # -- token helpers ------------------------------------------------------
    def peek(self, k: int = 0) -> Token:
        return self.toks[min(self.i + k, len(self.toks) - 1)]

    def next(self) -> Token:
        tok = self.toks[self.i]
        self.i += 1
        return tok

    def at(self, text: str) -> bool:
        tok = self.peek()
        return tok.text == text and tok.kind in ("op", "ident")

    def accept(self, text: str) -> bool:
        if self.at(text):
            self.i += 1
            return True
        return False

    def expect(self, text: str) -> Token:
        if not self.at(text):
            tok = self.peek()
            raise TranslationError(f"line {tok.line}: expected {text!r}, found {tok.text!r}")
        return self.next()

    def expect_ident(self) -> str:
        tok = self.peek()
        if tok.kind != "ident":
            raise TranslationError(f"line {tok.line}: expected identifier, found {tok.text!r}")
        self.i += 1
        return tok.text

    # -- comments -----------------------------------------------------------
    def take_leading(self, line: int):
        """Comments that start before `line` (source order: caller asks in order)."""
        taken = []
        while self.comment_index < len(self.comments) and self.comments[self.comment_index].line < line:
            taken.append(self.comments[self.comment_index])
            self.comment_index += 1
        return taken

    def take_on_line(self, line: int):
        """Trailing comments that sit on `line` itself."""
        taken = []
        while self.comment_index < len(self.comments) and self.comments[self.comment_index].line <= line:
            comment = self.comments[self.comment_index]
            if comment.line != line:
                raise TranslationError(f"line {comment.line}: comment out of order")
            taken.append(comment)
            self.comment_index += 1
        return taken

    # -- file ---------------------------------------------------------------
    def parse_file(self):
        decls = []
        while self.peek().kind != "eof":
            if self.accept(";"):
                continue
            decls.extend(self.parse_declaration())
        return decls

    def declaration_name(self):
        save = self.i
        while self.peek().kind == "ident" and self.peek().text in MODIFIERS:
            self.next()
        tok = self.peek()
        name = None
        if tok.text in ("fun", "class", "val", "var", "object"):
            name = self.peek(1).text
        elif tok.text == "data":
            name = self.peek(2).text
        self.i = save
        return name

    def skip_declaration(self) -> None:
        """Skip a declaration provided by the shared runtime (RUNTIME_SKIP)."""
        depth = 0
        last_line = self.peek().line
        while True:
            tok = self.peek()
            if tok.kind == "eof":
                return
            starts_decl = tok.line > last_line and tok.kind == "ident" and tok.text in DECL_START
            if depth == 0 and starts_decl:
                return
            self.next()
            last_line = tok.line
            if tok.text == "{":
                depth += 1
            elif tok.text == "}":
                depth -= 1
                if depth < 0:
                    raise TranslationError(f"line {tok.line}: unbalanced braces while skipping")

    def parse_declaration(self):
        line = self.peek().line
        leading = self.take_leading(line)
        name = self.declaration_name()
        if name in RUNTIME_SKIP:
            start = self.i
            self.skip_declaration()
            self.skipped.append((name, self.toks[start:self.i]))
            return [("comment_decl", comment) for comment in leading]
        mods = set()
        while self.peek().kind == "ident" and self.peek().text in MODIFIERS:
            mods.add(self.next().text)
        tok = self.peek()
        if tok.kind != "ident":
            raise TranslationError(f"line {tok.line}: unsupported top-level token {tok.text!r}")
        if tok.text == "fun":
            decl = self.parse_fun(mods, line)
        elif tok.text in ("class", "data"):
            decl = self.parse_class(mods, line)
        elif tok.text in ("val", "var"):
            decl = self.parse_property(mods, line)
        else:
            raise TranslationError(f"line {tok.line}: unsupported top-level declaration {tok.text!r}")
        trailing = self.take_on_line(line)
        comments_out = [("comment_decl", comment) for comment in leading]
        if trailing and decl[0] == "prop":
            decl = decl[:-1] + (trailing,)
        else:
            comments_out.extend(("comment_decl", comment) for comment in trailing)
        return comments_out + [decl]

    def parse_property(self, mods, start_line):
        mutable = self.next().text == "var"
        name = self.expect_ident()
        type_ = None
        if self.accept(":"):
            type_ = self.parse_type()
        if self.at("get"):
            self.expect("get")
            self.expect("(")
            self.expect(")")
            self.expect("=")
            expr = self.parse_expr()
            return ("getter", name, type_, expr, mods, [])
        self.expect("=")
        expr = self.parse_expr()
        self.accept(";")
        return ("prop", name, type_, expr, mods, mutable, [])

    def parse_fun(self, mods, start_line):
        self.expect("fun")
        name = self.expect_ident()
        params = self.parse_params()
        ret = None
        if self.accept(":"):
            ret = self.parse_type()
        if self.accept("="):
            body = ("expr_body", self.parse_expr())
        else:
            body = self.parse_block_statement()
        return ("fun", name, params, ret, body, mods, [])

    def parse_params(self):
        self.expect("(")
        params = []
        while not self.at(")"):
            mutable = False
            if self.peek().text in ("val", "var"):
                mutable = self.next().text == "var"
            name = self.expect_ident()
            self.expect(":")
            type_ = self.parse_type()
            default = None
            if self.accept("="):
                default = self.parse_expr()
            params.append((mutable, name, type_, default))
            if not self.accept(","):
                break
        self.expect(")")
        return params

    def parse_type(self) -> str:
        name = self.expect_ident()
        if self.accept("<"):
            inner = self.parse_type()
            self.expect(">")
            return f"Array<{inner}>"
        return name

    def parse_class(self, mods, start_line):
        if self.at("data"):
            self.next()
            kind = "data"
            self.expect("class")
        elif self.at("object"):
            self.next()
            kind = "object"
            self.expect("object")
        else:
            kind = "class"
            self.expect("class")
        name = self.expect_ident()
        ctor_params = []
        if self.at("("):
            ctor_params = self.parse_params()
        members = []
        if self.accept("{"):
            while not self.at("}"):
                if self.accept(";"):
                    continue
                members.extend(self.parse_member())
            self.expect("}")
        return ("class", name, kind, ctor_params, members, mods, [])

    def parse_member(self):
        line = self.peek().line
        leading = self.take_leading(line)
        mods = set()
        while self.peek().kind == "ident" and self.peek().text in MODIFIERS:
            mods.add(self.next().text)
        tok = self.peek()
        if tok.kind != "ident":
            raise TranslationError(f"line {tok.line}: unsupported class member token {tok.text!r}")
        if tok.text == "init":
            self.next()
            decl = ("init", self.parse_block_statement(), [])
        elif tok.text == "companion":
            self.next()
            self.expect("object")
            inner = []
            self.expect("{")
            while not self.at("}"):
                if self.accept(";"):
                    continue
                inner.extend(self.parse_member())
            self.expect("}")
            decl = ("companion", inner, [])
        elif tok.text == "fun":
            decl = self.parse_fun(mods, line)
        elif tok.text in ("val", "var"):
            decl = self.parse_property(mods, line)
        elif tok.text in ("class", "data"):
            decl = self.parse_class(mods, line)
        else:
            raise TranslationError(f"line {tok.line}: unsupported class member {tok.text!r}")
        trailing = self.take_on_line(line)
        comments_out = [("comment_decl", comment) for comment in leading]
        if trailing and decl[0] == "prop":
            decl = decl[:-1] + (trailing,)
        else:
            comments_out.extend(("comment_decl", comment) for comment in trailing)
        return comments_out + [decl]

    # -- statements ---------------------------------------------------------
    def parse_block_statement(self):
        self.expect("{")
        stmts = []
        while not self.at("}"):
            if self.accept(";"):
                continue
            stmts.extend(self.parse_statement())
        self.expect("}")
        return ("block", stmts)

    def parse_statement(self):
        """Returns a list of statements: a statement can carry leading comments."""
        line = self.peek().line
        leading = self.take_leading(line)
        stmt = self.parse_statement_inner()
        trailing = self.take_on_line(line)
        return [("comment", comment) for comment in leading + trailing] + [stmt]

    def parse_statement_inner(self):
        tok = self.peek()
        if tok.kind == "ident":
            word = tok.text
            if word == "if":
                self.next()
                self.expect("(")
                cond = self.parse_expr()
                self.expect(")")
                then = self.parse_single_statement()
                other = None
                if self.at("else"):
                    self.next()
                    other = self.parse_single_statement()
                return ("if", cond, then, other)
            if word == "while":
                self.next()
                self.expect("(")
                cond = self.parse_expr()
                self.expect(")")
                return ("while", cond, self.parse_single_statement())
            if word == "for":
                self.next()
                self.expect("(")
                name = self.expect_ident()
                self.expect("in")
                iterable = self.parse_expr()
                self.expect(")")
                return ("for", name, iterable, self.parse_single_statement())
            if word == "return":
                self.next()
                if self.at("}"):
                    return ("return", None)
                if self.at("when"):
                    return self.parse_when_statement()
                return ("return", self.parse_expr())
            if word == "when":
                return self.parse_when_statement()
            if word in ("val", "var"):
                mutable = self.next().text == "var"
                name = self.expect_ident()
                type_ = None
                if self.accept(":"):
                    type_ = self.parse_type()
                self.expect("=")
                expr = self.parse_expr()
                return ("local", mutable, name, type_, expr)
        if tok.text == "{":
            return self.parse_block_statement()
        expr = self.parse_expr()
        if self.peek().text in ("=", "+=", "-=", "*=", "/="):
            op = self.next().text
            if self.at("when"):
                return ("assign_when", expr, self.parse_when_statement())
            rhs = self.parse_expr()
            return ("assign", expr, op, rhs)
        if self.accept(";"):
            pass
        return ("expr", expr)

    def parse_single_statement(self):
        stmts = self.parse_statement()
        if len(stmts) != 1:
            raise TranslationError(f"line {self.peek().line}: statement unexpectedly carries comments")
        return stmts[0]

    def parse_when_statement(self):
        self.expect("when")
        subject = None
        if self.accept("("):
            subject = self.parse_expr()
            self.expect(")")
        self.expect("{")
        branches = []
        has_else = False
        while not self.at("}"):
            labels = []
            if self.at("else"):
                self.next()
                has_else = True
            else:
                while True:
                    labels.append(self.parse_expr())
                    if not self.accept(","):
                        break
            self.expect("->")
            if self.at("{"):
                body = self.parse_block_statement()
            else:
                body = self.parse_single_statement()
            branches.append((labels, body))
        self.expect("}")
        if subject is None:
            raise TranslationError(f"line {self.peek().line}: subject-less 'when' is not supported")
        return ("switch", subject, branches, has_else)

    # -- expressions --------------------------------------------------------
    def parse_expr(self, min_prec: int = 0):
        left = self.parse_unary()
        while True:
            tok = self.peek()
            op = tok.text
            if tok.kind not in ("op", "ident") or op not in PRECEDENCE:
                break
            prec = PRECEDENCE[op]
            if prec < min_prec:
                break
            self.next()
            right = self.parse_expr(prec + 1)
            left = ("bin", op, left, right)
        return left

    def parse_unary(self):
        tok = self.peek()
        if tok.kind == "op" and tok.text in ("-", "+", "!"):
            self.next()
            return ("un", tok.text, self.parse_unary())
        return self.parse_postfix()

    def parse_postfix(self):
        expr = self.parse_primary()
        while True:
            if self.at("."):
                self.next()
                name = self.expect_ident()
                if self.at("("):
                    args = self.parse_arguments()
                    if self.at("{"):
                        args = args + [("lambda", self.parse_block_statement())]
                    expr = ("call", ("member", expr, name), args)
                else:
                    expr = ("member", expr, name)
            elif self.at("("):
                args = self.parse_arguments()
                if self.at("{"):
                    args = args + [("lambda", self.parse_block_statement())]
                expr = ("call", expr, args)
            elif self.at("["):
                self.next()
                index = self.parse_expr()
                self.expect("]")
                expr = ("index", expr, index)
            else:
                break
        return expr

    def parse_arguments(self):
        self.expect("(")
        args = []
        while not self.at(")"):
            if self.peek().kind == "ident" and self.peek(1).text == "=" and self.peek(2).text != "=":
                name = self.next().text
                self.expect("=")
                args.append(("named", name, self.parse_expr()))
            else:
                args.append(self.parse_expr())
            if not self.accept(","):
                break
        self.expect(")")
        return args

    def parse_primary(self):
        tok = self.peek()
        if tok.kind == "number":
            self.next()
            return parse_number(tok)
        if tok.kind == "string":
            self.next()
            return ("lit", string_literal(tok.text), "String")
        if tok.kind == "ident":
            self.next()
            if tok.text == "true":
                return ("bool", True)
            if tok.text == "false":
                return ("bool", False)
            if tok.text == "run":
                if not self.at("{"):
                    raise TranslationError(f"line {tok.line}: 'run' without a block")
                return ("run", self.parse_block_statement())
            return ("var", tok.text)
        if tok.text == "(":
            self.next()
            expr = self.parse_expr()
            self.expect(")")
            return ("paren", expr)
        raise TranslationError(f"line {tok.line}: unsupported expression start {tok.text!r}")


def string_literal(kotlin_text: str) -> str:
    """Convert Kotlin string interpolation to Swift interpolation."""
    body = kotlin_text[1:-1]
    body = re.sub(r"\$([A-Za-z_][A-Za-z0-9_]*)", r"\\(\1)", body)
    return '"' + body + '"'


# ---------------------------------------------------------------------------
# Symbol tables and type inference
# ---------------------------------------------------------------------------


class Tables:
    def __init__(self) -> None:
        self.funcs: dict[str, tuple[list, object]] = {}
        self.classes: dict[str, dict] = {}
        self.globals: dict[str, object] = {}
        self.class_stack: list[str] = []

    def add_decls(self, decls) -> None:
        for decl in decls:
            kind = decl[0]
            if kind in ("comment_decl", "comment"):
                continue
            if kind == "fun":
                _, name, params, ret, _body, _mods, _comments = decl
                self.funcs[name] = ([map_type(p[2]) for p in params], map_type(ret) if ret else "Void")
            elif kind == "class":
                self.add_class(decl)
            elif kind == "prop":
                _, name, type_, expr, _mods, _mutable, _comments = decl
                self.globals[name] = map_type(type_) if type_ else infer(expr, {}, self)
            else:
                raise TranslationError(f"unsupported top-level declaration kind {kind}")

    def add_class(self, decl) -> None:
        _, name, kind, ctor_params, members, _mods, _comments = decl
        fields: dict[str, object] = {}
        methods: dict[str, tuple[list, object]] = {}
        for _mutable, pname, ptype, _default in ctor_params:
            fields[pname] = map_type(ptype)
        for member in members:
            mkind = member[0]
            if mkind == "prop":
                _, pname, ptype, expr, _mods, _mutable, _comments = member
                fields[pname] = map_type(ptype) if ptype else infer(expr, {}, self)
            elif mkind == "getter":
                _, pname, ptype, _expr, _mods, _comments = member
                fields[pname] = map_type(ptype)
            elif mkind == "fun":
                _, fname, params, ret, _body, _mods, _comments = member
                methods[fname] = ([map_type(p[2]) for p in params], map_type(ret) if ret else "Void")
            elif mkind == "companion":
                for inner in member[1]:
                    if inner[0] == "prop":
                        _, pname, ptype, expr, _mods, _mutable, _comments = inner
                        self.globals[pname] = map_type(ptype) if ptype else infer(expr, {}, self)
                    elif inner[0] == "comment_decl":
                        continue
                    else:
                        raise TranslationError(f"unsupported companion member {inner[0]}")
            elif mkind in ("init", "comment_decl"):
                continue
            else:
                raise TranslationError(f"unsupported class member kind {mkind}")
        self.classes[name] = {"kind": kind, "fields": fields, "methods": methods}


def map_type(name):
    if name is None:
        return None
    if name.startswith("Array<"):
        return ("array", map_type(name[6:-1]))
    if name in KOTLIN_TO_SWIFT_TYPE:
        return KOTLIN_TO_SWIFT_TYPE[name]
    # Anything else is a class declared in this file; the class table is complete
    # before emission starts, so an unknown name still fails loudly when used.
    return ("user", name)


def promote(a, b):
    if a == "Double" or b == "Double":
        return "Double"
    if a == "Float" or b == "Float":
        return "Float"
    if a == "Int64" or b == "Int64":
        return "Int64"
    if a == "Int32" and b == "Int32":
        return "Int32"
    raise TranslationError(f"cannot promote {a!r} and {b!r}")


def dotted_name(expr):
    if expr[0] == "var":
        return expr[1]
    if expr[0] == "member":
        base = dotted_name(expr[1])
        if base is None:
            return None
        return f"{base}.{expr[2]}"
    return None


def infer(expr, scope: dict, tables: Tables):
    kind = expr[0]
    if kind == "lit":
        return expr[2]
    if kind == "bool":
        return "Bool"
    if kind == "paren":
        return infer(expr[1], scope, tables)
    if kind == "var":
        name = expr[1]
        if name in scope:
            return scope[name]
        if name in tables.globals:
            return tables.globals[name]
        if name in RUNTIME_FUNCS:
            return RUNTIME_FUNCS[name][1]
        if name in RUNTIME_CONSTANTS:
            return RUNTIME_CONSTANTS[name]
        raise TranslationError(f"unknown identifier {name!r}")
    if kind == "bin":
        op = expr[1]
        if op in COMPARISONS or op in ("&&", "||", "in"):
            return "Bool"
        if op in ("..", "..<"):
            return "Range"
        return promote(infer(expr[2], scope, tables), infer(expr[3], scope, tables))
    if kind == "un":
        if expr[1] == "!":
            return "Bool"
        return infer(expr[2], scope, tables)
    if kind == "member":
        recv = infer(expr[1], scope, tables)
        name = expr[2]
        if recv == "Ptr" and name == "bytes":
            return "ByteBuffer"
        if recv == "Ptr" and name == "off":
            return "Int32"
        if recv == "ByteBuffer" and name in ("count", "size"):
            return "Int32"
        if recv == "ByteBuffer" and name == "bytes":
            return ("array", "UInt8")
        if recv in ("Double", "Float") and name == "isNaN":
            return "Bool"
        if isinstance(recv, tuple) and recv[0] == "user":
            fields = tables.classes[recv[1]]["fields"]
            if name in fields:
                return fields[name]
        raise TranslationError(f"cannot type member {name!r} of {recv!r}")
    if kind == "index":
        recv = infer(expr[1], scope, tables)
        if isinstance(recv, tuple) and recv[0] == "array":
            return recv[1]
        raise TranslationError(f"cannot index {recv!r}")
    if kind == "run":
        return infer_block_value(expr[1][1], scope, tables)
    if kind == "call":
        callee = expr[1]
        args = expr[2]
        qualified = dotted_name(callee)
        if qualified == "kotlin.math.abs":
            return infer(args[0], scope, tables)
        if qualified == "kotlin.math.exp":
            return "Double"
        if qualified == "kotlin.math.pow":
            return "Float" if any(infer(a, scope, tables) == "Float" for a in args) else "Double"
        if qualified == "Integer.compareUnsigned":
            return "Int32"
        if callee[0] == "member":
            recv = infer(callee[1], scope, tables)
            name = callee[2]
            if name == "pow":
                if recv not in FLOAT_TYPES:
                    raise TranslationError(f"cannot type pow() on {recv!r}")
                return recv
            if name == "toInt":
                return "Int32"
            if name == "toLong":
                return "Int64"
            if name == "toDouble":
                return "Double"
            if name == "toFloat":
                return "Float"
            if name == "toByte":
                return "UInt8"
            if name == "isNaN":
                return "Bool"
            if name == "plus":
                return recv
            if name in ("copyInto", "fill"):
                return "Void"
            if name in ("xor", "and", "or"):
                return recv
            if name == "inv":
                return recv
            if isinstance(recv, tuple) and recv[0] == "user":
                methods = tables.classes[recv[1]]["methods"]
                if name in methods:
                    return methods[name][1]
            raise TranslationError(f"cannot type method call {name!r} on {recv!r}")
        name = dotted_name(callee)
        if name is None:
            raise TranslationError(f"cannot type call to {callee!r}")
        if name in tables.funcs:
            return tables.funcs[name][1]
        if tables.class_stack:
            methods = tables.classes[tables.class_stack[-1]]["methods"]
            if name in methods:
                return methods[name][1]
        if name in RUNTIME_FUNCS:
            return RUNTIME_FUNCS[name][1]
        if name == "error":
            return "Never"
        if name == "require":
            return "Void"
        if name == "ByteArray":
            return "ByteBuffer"
        if name == "Ptr":
            return "Ptr"
        if name == "doubleArrayOf":
            return ("array", "Double")
        if name == "intArrayOf":
            return ("array", "Int32")
        if name in tables.classes:
            return ("user", name)
        raise TranslationError(f"cannot type call to {name!r}")
    raise TranslationError(f"cannot type expression kind {kind}")


def infer_block_value(stmts, scope, tables):
    if not stmts:
        raise TranslationError("block used as a value is empty")
    return infer_statement_value(stmts[-1], scope, tables)


def infer_statement_value(stmt, scope, tables):
    if stmt[0] == "expr":
        return infer(stmt[1], scope, tables)
    if stmt[0] == "if":
        return infer_statement_value(stmt[2], scope, tables)
    if stmt[0] == "block":
        return infer_block_value(stmt[1], scope, tables)
    raise TranslationError(f"unsupported value statement {stmt[0]}")


# ---------------------------------------------------------------------------
# Emitter
# ---------------------------------------------------------------------------


class Emitter:
    def __init__(self, header: str) -> None:
        self.lines: list[str] = []
        self.tables = Tables()
        self.scope_stack: list[dict] = []
        self.header = header

    # -- output helpers -----------------------------------------------------
    def write(self, indent: int, text: str) -> None:
        self.lines.append("    " * indent + text if text else "")

    # -- entry --------------------------------------------------------------
    def emit_file(self, decls) -> str:
        self.tables.add_decls(decls)
        body: list[str] = []
        previous = None
        for decl in decls:
            self.lines = []
            self.emit_decl(decl, 0)
            chunk = self.lines
            if not chunk:
                continue
            if body and not (previous == "prop" and decl[0] == "prop"):
                body.append("")
            body.extend(chunk)
            previous = decl[0]
        return self.header + "\n".join(body) + "\n"

    def emit_decl(self, decl, indent: int) -> None:
        kind = decl[0]
        if kind == "comment_decl":
            self.emit_comment(decl[1], indent)
            return
        if kind == "prop":
            _, name, type_, expr, mods, mutable, comments = decl
            t = map_type(type_) if type_ else infer(expr, {}, self.tables)
            keyword = "var" if mutable and not isinstance(t, tuple) else "let"
            line = f"{self.modifier(mods)}{keyword} {name}: {self.type_text(t)} = {self.expr(expr)}"
            self.write(indent, line)
            self.append_trailing(comments)
            return
        if kind == "fun":
            self.emit_fun(decl, indent)
            return
        if kind == "class":
            self.emit_class(decl, indent)
            return
        raise TranslationError(f"unsupported top-level declaration {kind}")

    def append_trailing(self, comments) -> None:
        if not comments:
            return
        parts = []
        for comment in comments:
            if comment.block:
                raise TranslationError("block comment in trailing position is not supported")
            parts.append(comment.text.strip())
        self.lines[-1] = self.lines[-1] + " " + " ".join(parts)

    def emit_comment(self, comment: Comment, indent: int) -> None:
        text = comment.text.strip()
        if comment.block:
            lines = text.splitlines()
            if len(lines) > 1:
                body = [line for line in lines[1:] if line.strip()]
                margin = min(len(line) - len(line.lstrip()) for line in body) if body else 0
                lines = [lines[0]] + [line[margin:] if line.strip() else "" for line in lines[1:]]
            for line in lines:
                self.write(indent, line.rstrip())
        else:
            self.write(indent, text)

    def modifier(self, mods) -> str:
        if "public" in mods:
            return "public "
        if "private" in mods or "protected" in mods:
            return "private "
        return ""

    # -- classes ------------------------------------------------------------
    def emit_class(self, decl, indent: int) -> None:
        _, name, kind, ctor_params, members, mods, _comments = decl
        swift_name = RENAMES.get(name, name)
        if kind == "object":
            raise TranslationError(f"standalone object {name} is not supported")

        if kind == "data":
            self.write(indent, f"{self.modifier(mods)}struct {swift_name} {{")
            for mutable, pname, ptype, _default in ctor_params:
                keyword = "var" if mutable else "let"
                self.write(indent + 1, f"{keyword} {pname}: {self.type_text(map_type(ptype))}")
            self.write(indent, "}")
            return

        # Kotlin companion-object constants become file-scope constants: the class'
        # stored-property initializers have to be able to read them.
        companions = [m for m in members if m[0] == "companion"]
        for companion in companions:
            for inner in companion[1]:
                self.emit_decl(inner, indent)
        if companions:
            members = [m for m in members if m[0] != "companion"]
            self.lines.append("")

        self.write(indent, f"{self.modifier(mods)}final class {swift_name} {{")
        inner_scope: dict = {}
        self.scope_stack.append(inner_scope)
        self.tables.class_stack.append(name)
        for _mutable, pname, ptype, _default in ctor_params:
            t = map_type(ptype)
            inner_scope[pname] = t
            self.write(indent + 1, f"var {pname}: {self.type_text(t)}")
        for member in members:
            if member[0] == "prop":
                _, pname, ptype, expr, mmods, mutable, _comments = member
                t = map_type(ptype) if ptype else infer(expr, inner_scope, self.tables)
                inner_scope[pname] = t
                keyword = "var" if mutable and not isinstance(t, tuple) else "let"
                self.write(
                    indent + 1,
                    f"{self.modifier(mmods)}{keyword} {pname}: {self.type_text(t)} = {self.expr(expr)}",
                )
            elif member[0] == "getter":
                _, pname, ptype, expr, _mmods, _comments = member
                t = map_type(ptype)
                inner_scope[pname] = t
                self.write(indent + 1, f"var {pname}: {self.type_text(t)} {{")
                self.write(indent + 2, f"return {self.expr(expr)}")
                self.write(indent + 1, "}")
        if ctor_params:
            params = ", ".join(
                f"_ {pname}: {self.type_text(map_type(ptype))}" for _m, pname, ptype, _d in ctor_params
            )
            self.write(indent + 1, f"init({params}) {{")
            for _m, pname, _ptype, _d in ctor_params:
                self.write(indent + 2, f"self.{pname} = {pname}")
            self.write(indent + 1, "}")
        for member in members:
            if member[0] == "init":
                self.write(indent + 1, "init() {")
                self.emit_block(member[1][1], indent + 2, allow_tail=False)
                self.write(indent + 1, "}")
            elif member[0] == "fun":
                self.emit_fun(member, indent + 1)
            elif member[0] == "comment_decl":
                self.emit_comment(member[1], indent + 1)
            elif member[0] in ("prop", "getter"):
                continue
            else:
                raise TranslationError(f"unsupported class member {member[0]}")
        self.tables.class_stack.pop()
        self.scope_stack.pop()
        self.write(indent, "}")

    # -- functions ----------------------------------------------------------
    def emit_fun(self, decl, indent: int) -> None:
        _, name, params, ret, body, mods, _comments = decl
        # A method sees its class' fields; a local copy keeps locals out of it.
        scope: dict = dict(self.cur_scope())
        for _mutable, pname, ptype, _default in params:
            scope[pname] = map_type(ptype)
        self.scope_stack.append(scope)
        params_text = ", ".join(
            f"_ {pname}: {self.type_text(map_type(ptype))}" for _m, pname, ptype, _d in params
        )
        ret_text = f" -> {self.type_text(map_type(ret))}" if ret is not None else ""
        self.write(indent, f"{self.modifier(mods)}func {name}({params_text}){ret_text} {{")
        if body[0] == "expr_body":
            self.write(indent + 1, f"return {self.expr(body[1])}")
        else:
            self.emit_block(body[1], indent + 1, allow_tail=ret is not None)
        self.write(indent, "}")
        self.scope_stack.pop()

    def type_text(self, t) -> str:
        if isinstance(t, tuple):
            if t[0] == "array":
                return f"[{self.type_text(t[1])}]"
            if t[0] == "user":
                return RENAMES.get(t[1], t[1])
            raise TranslationError(f"unknown type {t!r}")
        return t

    # -- statements ---------------------------------------------------------
    def emit_block(self, stmts, indent: int, allow_tail: bool) -> None:
        if not stmts:
            return
        for stmt in stmts[:-1]:
            self.emit_stmt(stmt, indent)
        last = stmts[-1]
        if allow_tail and last[0] in ("expr", "if", "switch"):
            self.emit_tail(last, indent)
        else:
            self.emit_stmt(last, indent)

    def emit_stmt(self, stmt, indent: int) -> None:
        kind = stmt[0]
        if kind == "comment":
            self.emit_comment(stmt[1], indent)
            return
        if kind == "expr":
            self.write(indent, self.discarded(stmt[1]))
            return
        if kind == "assign":
            _, lhs, op, rhs = stmt
            if op != "=":
                raise TranslationError(f"compound assignment {op} is not supported")
            self.write(indent, f"{self.expr(lhs)} = {self.expr(rhs)}")
            return
        if kind == "assign_when":
            _, lhs, switch = stmt
            self.emit_switch(switch, indent, target=self.expr(lhs))
            return
        if kind == "local":
            _, mutable, name, type_, expr = stmt
            t = map_type(type_) if type_ else infer(expr, self.cur_scope(), self.tables)
            keyword = "var" if mutable else "let"
            self.write(indent, f"{keyword} {name}: {self.type_text(t)} = {self.expr(expr)}")
            self.cur_scope()[name] = t
            return
        if kind == "return":
            self.write(indent, "return" if stmt[1] is None else f"return {self.expr(stmt[1])}")
            return
        if kind == "if":
            self.emit_if_stmt(stmt, indent)
            return
        if kind == "while":
            _, cond, body = stmt
            self.write(indent, f"while ({self.expr(cond)}) {{")
            self.emit_nested_stmt(body, indent + 1)
            self.write(indent, "}")
            return
        if kind == "for":
            _, name, iterable, body = stmt
            elem = infer(iterable, self.cur_scope(), self.tables)
            elem_type = elem[1] if isinstance(elem, tuple) else "Int32"
            self.write(indent, f"for {name} in {self.expr(iterable)} {{")
            self.cur_scope()[name] = elem_type
            self.emit_nested_stmt(body, indent + 1)
            self.write(indent, "}")
            return
        if kind == "block":
            self.emit_block(stmt[1], indent, allow_tail=False)
            return
        if kind == "switch":
            self.emit_switch(stmt, indent, target=None)
            return
        raise TranslationError(f"unsupported statement {kind}")

    def emit_nested_stmt(self, stmt, indent: int) -> None:
        if stmt[0] == "block":
            self.emit_block(stmt[1], indent, allow_tail=False)
        else:
            self.emit_stmt(stmt, indent)

    def emit_if_stmt(self, stmt, indent: int) -> None:
        _, cond, then, other = stmt
        inline_then = self.inline_stmt(then)
        inline_else = self.inline_stmt(other)
        if inline_then is not None and (other is None or inline_else is not None):
            if other is None:
                self.write(indent, f"if ({self.expr(cond)}) {{ {inline_then} }}")
            else:
                self.write(indent, f"if ({self.expr(cond)}) {{ {inline_then} }} else {{ {inline_else} }}")
            return
        self.write(indent, f"if ({self.expr(cond)}) {{")
        self.emit_nested_stmt(then, indent + 1)
        if other is not None:
            self.write(indent, "} else {")
            self.emit_nested_stmt(other, indent + 1)
        self.write(indent, "}")

    def inline_stmt(self, stmt) -> str | None:
        if stmt is None:
            return None
        if stmt[0] == "expr":
            return self.discarded(stmt[1])
        if stmt[0] == "return":
            return "return" if stmt[1] is None else f"return {self.expr(stmt[1])}"
        if stmt[0] == "assign":
            return f"{self.expr(stmt[1])} = {self.expr(stmt[3])}"
        if stmt[0] == "block":
            parts = [self.inline_stmt(s) for s in stmt[1]]
            if any(part is None for part in parts):
                return None
            return "; ".join(parts)
        return None

    # -- tail (value-producing) statements ----------------------------------
    def emit_tail(self, stmt, indent: int) -> None:
        kind = stmt[0]
        if kind == "expr":
            value = self.expr(stmt[1])
            if infer(stmt[1], self.cur_scope(), self.tables) == "Never":
                self.write(indent, value)
            else:
                self.write(indent, f"return {value}")
            return
        if kind == "return":
            self.emit_stmt(stmt, indent)
            return
        if kind == "block":
            self.emit_block(stmt[1], indent, allow_tail=True)
            return
        if kind == "if":
            if stmt[3] is None:
                raise TranslationError("value-position 'if' without else")
            self.emit_tail_if(stmt, indent)
            return
        if kind == "switch":
            self.emit_switch(stmt, indent, target="__return__")
            return
        raise TranslationError(f"unsupported value statement {kind}")

    def emit_tail_if(self, stmt, indent: int) -> None:
        _, cond, then, other = stmt
        inline = self.tail_inline(stmt)
        if inline is not None:
            self.write(indent, inline)
            return
        self.write(indent, f"if ({self.expr(cond)}) {{")
        self.emit_tail(then, indent + 1)
        self.write(indent, "} else {")
        self.emit_tail(other, indent + 1)
        self.write(indent, "}")

    def tail_inline(self, stmt) -> str | None:
        if stmt is None:
            return None
        if stmt[0] == "expr":
            value = self.expr(stmt[1])
            if infer(stmt[1], self.cur_scope(), self.tables) == "Never":
                return value
            return f"return {value}"
        if stmt[0] == "block":
            if not stmt[1]:
                return None
            parts = [self.inline_stmt(s) for s in stmt[1][:-1]]
            if any(part is None for part in parts):
                return None
            tail = self.tail_inline(stmt[1][-1])
            if tail is None:
                return None
            parts.append(tail)
            return "; ".join(parts)
        if stmt[0] == "if" and stmt[3] is not None:
            then = self.tail_inline(stmt[2])
            other = self.tail_inline(stmt[3])
            if then is not None and other is not None:
                return f"if ({self.expr(stmt[1])}) {{ {then} }} else {{ {other} }}"
        return None

    # -- switch (Kotlin when) ----------------------------------------------
    def emit_switch(self, stmt, indent: int, target: str | None) -> None:
        _, subject, branches, has_else = stmt
        if not has_else:
            raise TranslationError("'when' without 'else' is not supported")
        mode = "return" if target == "__return__" else ("assign" if target else "statement")
        self.write(indent, f"switch {self.expr(subject)} {{")
        for labels, body in branches:
            label_text = "default" if not labels else "case " + ", ".join(self.expr(label) for label in labels)
            if mode == "return":
                inline = self.tail_inline(body)
                if inline is not None:
                    self.write(indent + 1, f"{label_text}: {inline}")
                else:
                    self.write(indent + 1, f"{label_text}:")
                    self.emit_tail(body, indent + 2)
            elif mode == "assign":
                chunk = body
                if chunk[0] == "block":
                    if len(chunk[1]) != 1:
                        raise TranslationError("multi-statement branch in assignment position")
                    chunk = chunk[1][0]
                if chunk[0] != "expr":
                    raise TranslationError(f"unsupported assignment branch {chunk[0]}")
                if infer(chunk[1], self.cur_scope(), self.tables) == "Never":
                    self.write(indent + 1, f"{label_text}: {self.expr(chunk[1])}")
                else:
                    self.write(indent + 1, f"{label_text}: {target} = {self.expr(chunk[1])}")
            else:
                self.write(indent + 1, f"{label_text}:")
                self.emit_nested_stmt(body, indent + 2)
        self.write(indent, "}")

    # -- expressions --------------------------------------------------------
    def cur_scope(self) -> dict:
        return self.scope_stack[-1] if self.scope_stack else {}

    def expr(self, e) -> str:
        kind = e[0]
        if kind == "lit":
            return e[1]
        if kind == "bool":
            return "true" if e[1] else "false"
        if kind == "var":
            return e[1]
        if kind == "paren":
            return f"({self.expr(e[1])})"
        if kind == "bin":
            return self.binary(e)
        if kind == "un":
            return self.unary(e)
        if kind == "member":
            return self.member(e)
        if kind == "index":
            idx_type = infer(e[2], self.cur_scope(), self.tables)
            idx = self.expr(e[2])
            if idx_type in INT_TYPES:
                idx = f"Int({idx})"
            return f"{self.expr(e[1])}[{idx}]"
        if kind == "call":
            return self.call(e)
        if kind == "run":
            return self.run_block(e[1])
        raise TranslationError(f"unsupported expression {kind}")

    def binary(self, e) -> str:
        _, op, a, b = e
        t = infer(e, self.cur_scope(), self.tables)
        if op in ("..", "..<"):
            spread = "..." if op == ".." else "..<"
            return f"({self.expr(a)} {spread} {self.expr(b)})"
        if op == "in":
            return f"({self.expr(b)}).contains({self.expr(a)})"
        if t in INT_TYPES and op in ARITHMETIC:
            op = WRAPPING_OP[op]
        left = self.expr(a)
        right = self.expr(b)
        if op in COMPARISONS:
            # Swift comparison operators are non-associative, so a comparison
            # nested in a comparison plane needs its own parentheses.
            if infer(a, self.cur_scope(), self.tables) == "Bool":
                left = f"({left})"
            if infer(b, self.cur_scope(), self.tables) == "Bool":
                right = f"({right})"
        return f"{left} {op} {right}"

    def unary(self, e) -> str:
        _, op, operand = e
        t = infer(operand, self.cur_scope(), self.tables)
        inner = self.expr(operand)
        if op == "-":
            if t in INT_TYPES:
                return f"(0 &- {inner})"
            return f"-{inner}"
        if op == "+":
            return inner
        return f"!{inner}"

    def member(self, e) -> str:
        _, recv, name = e
        recv_type = infer(recv, self.cur_scope(), self.tables)
        if name == "bytes" and recv_type == "Ptr":
            return f"{self.expr(recv)}.buffer"
        if name == "size" and recv_type == "ByteBuffer":
            return f"{self.expr(recv)}.count"
        if name == "isNaN":
            return f"({self.expr(recv)}).isNaN"
        return f"{self.expr(recv)}.{name}"

    def run_block(self, block) -> str:
        stmts = block[1]
        tail_type = infer_block_value(stmts, self.cur_scope(), self.tables)
        parts = [self.expr_stmt_inline(stmt) for stmt in stmts[:-1]]
        tail = self.tail_inline(stmts[-1])
        if tail is None:
            raise TranslationError("run block tail is not a simple statement")
        parts.append(tail)
        joined = "; ".join(parts)
        return f"({{ () -> {self.type_text(tail_type)} in {joined} }})()"

    def discarded(self, e) -> str:
        """A statement-position expression: discard a non-Void result explicitly."""
        if infer(e, self.cur_scope(), self.tables) in ("Void", "Never"):
            return self.expr(e)
        return f"_ = {self.expr(e)}"

    def expr_stmt_inline(self, stmt) -> str:
        if stmt[0] == "expr":
            return self.discarded(stmt[1])
        if stmt[0] == "assign":
            return f"{self.expr(stmt[1])} = {self.expr(stmt[3])}"
        raise TranslationError(f"unsupported statement inside run block: {stmt[0]}")

    def call(self, e) -> str:
        _, callee, args = e
        name = dotted_name(callee)
        if name in ("kotlin.math.abs", "kotlin.math.exp"):
            function = "abs" if name.endswith("abs") else "Foundation.exp"
            return f"{function}({self.arg(args[0])})"
        if name == "kotlin.math.pow":
            return self.pow(args, None)
        if name == "Integer.compareUnsigned":
            if len(args) != 2:
                raise TranslationError("Integer.compareUnsigned takes exactly two arguments")
            return f"compareUnsigned({self.arg(args[0])}, {self.arg(args[1])})"
        if callee[0] == "member":
            return self.method_call(callee[1], callee[2], args)
        if name is None:
            raise TranslationError("unsupported callee")
        if name == "error":
            rendered = ", ".join(self.arg(a) for a in args if a[0] != "lambda")
            return f"fatalError({rendered})"
        if name == "require":
            parts = [self.arg(a) for a in args if a[0] != "lambda"]
            for a in args:
                if a[0] == "lambda":
                    parts.append(self.lambda_message(a[1]))
            return f"precondition({', '.join(parts)})"
        if name == "ByteArray":
            return f"ByteBuffer(count: {self.arg(args[0])})"
        if name == "Ptr":
            return f"Ptr({', '.join(self.arg(a) for a in args)})"
        if name in ("doubleArrayOf", "intArrayOf"):
            elems = ", ".join(self.arg(a) for a in args)
            elem_type = "Double" if name == "doubleArrayOf" else "Int32"
            return f"([{elems}] as [{elem_type}])"
        if name == "kotlin.math.abs":
            return f"abs({self.arg(args[0])})"
        if name == "kotlin.math.exp":
            return f"Foundation.exp({self.arg(args[0])})"
        if name in self.tables.funcs or name in RUNTIME_FUNCS:
            return f"{name}({', '.join(self.arg(a) for a in args)})"
        if self.tables.class_stack:
            methods = self.tables.classes[self.tables.class_stack[-1]]["methods"]
            if name in methods:
                return f"{name}({', '.join(self.arg(a, label=True) for a in args)})"
        if name in self.tables.classes:
            return f"{RENAMES.get(name, name)}({', '.join(self.arg(a, label=True) for a in args)})"
        raise TranslationError(f"unsupported call to {name!r}")

    def lambda_message(self, block) -> str:
        stmts = block[1]
        if len(stmts) != 1 or stmts[0][0] != "expr":
            raise TranslationError("unsupported trailing lambda")
        return self.expr(stmts[0][1])

    def arg(self, a, label: bool = False) -> str:
        if a[0] == "named":
            if not label:
                raise TranslationError("named argument where a label is not allowed")
            return f"{a[1]}: {self.expr(a[2])}"
        if a[0] == "lambda":
            raise TranslationError("unexpected lambda argument")
        return self.expr(a)

    def method_call(self, recv, name, args) -> str:
        recv_type = infer(recv, self.cur_scope(), self.tables)
        if name in ("toInt", "toLong", "toDouble", "toFloat", "toByte"):
            return self.conversion(recv_type, name, recv)
        if name == "isNaN":
            return f"({self.expr(recv)}).isNaN"
        if name == "pow":
            return self.pow(args, recv)
        if name == "plus":
            return f"{self.expr(recv)}.plus({self.arg(args[0])})"
        if name in ("copyInto", "fill"):
            return f"{self.expr(recv)}.{name}({', '.join(self.arg(a) for a in args)})"
        if name in ("xor", "and", "or"):
            # Kotlin's infix bitwise functions; parenthesised because Swift's
            # `|`/`^` sit at addition precedence, so the source grouping must be
            # made explicit.
            operator = {"xor": "^", "and": "&", "or": "|"}[name]
            return f"({self.expr(recv)} {operator} {self.arg(args[0])})"
        if name == "inv":
            return f"(~{self.expr(recv)})"
        if isinstance(recv_type, tuple) and recv_type[0] == "user":
            methods = self.tables.classes[recv_type[1]]["methods"]
            if name in methods:
                return f"{self.expr(recv)}.{name}({', '.join(self.arg(a, label=True) for a in args)})"
        raise TranslationError(f"unsupported method call {name!r} on {recv_type!r}")

    def pow(self, args, recv=None) -> str:
        if recv is not None:
            if len(args) != 1:
                raise TranslationError(f"method pow() takes one argument, got {len(args)}")
            recv_type = infer(recv, self.cur_scope(), self.tables)
            if recv_type not in FLOAT_TYPES:
                raise TranslationError(f"cannot type pow() on {recv_type!r}")
            call = f"Foundation.pow({self._to_double(recv)}, {self._to_double(args[0])})"
            return f"Float({call})" if recv_type == "Float" else call
        if len(args) != 2:
            raise TranslationError(f"kotlin.math.pow() takes two arguments, got {len(args)}")
        call = f"Foundation.pow({self._to_double(args[0])}, {self._to_double(args[1])})"
        if any(infer(a, self.cur_scope(), self.tables) == "Float" for a in args):
            return f"Float({call})"
        return call

    def _to_double(self, arg) -> str:
        rendered = self.arg(arg)
        if infer(arg, self.cur_scope(), self.tables) == "Float":
            return f"Double({rendered})"
        return rendered

    def conversion(self, recv_type, name, recv) -> str:
        value = self.expr(recv)
        if name == "toInt":
            if recv_type == "Int32":
                return value
            if recv_type == "Int64":
                return f"Int32(truncatingIfNeeded: {value})"
            if recv_type in FLOAT_TYPES:
                return f"clampToInt32({value})"
        elif name == "toLong":
            if recv_type == "Int64":
                return value
            if recv_type == "Int32":
                return f"Int64({value})"
            if recv_type in FLOAT_TYPES:
                return f"clampToInt64({value})"
        elif name == "toDouble":
            if recv_type == "Double":
                return value
            if recv_type in ("Int32", "Int64", "Float"):
                return f"Double({value})"
        elif name == "toFloat":
            if recv_type == "Float":
                return value
            if recv_type in ("Double", "Int32", "Int64"):
                return f"Float({value})"
        elif name == "toByte":
            return f"UInt8(truncatingIfNeeded: {value})"
        raise TranslationError(f"unsupported conversion {name} from {recv_type!r}")


# ---------------------------------------------------------------------------
# Shared runtime (mirrors the Kotlin preamble)
# ---------------------------------------------------------------------------

RUNTIME_SOURCE = """\
{header}\
// Shared runtime for the generated vendor cores. Mirrors the Kotlin preamble
// (Ptr, b, C_DONE, f32, uLt/uLe/uGt/uGe, sBorrow4, the little-endian readers and
// writers) and adds the value-type conversions the numeric contract requires.

import Foundation

/// Kotlin `ByteArray` with reference semantics: the recovered cores alias the same
/// bytes through more than one `Ptr`, so Swift arrays (value semantics) would drop
/// writes that cross a `Ptr` boundary.
final class ByteBuffer {{
    var bytes: [UInt8]

    init(_ bytes: [UInt8]) {{
        self.bytes = bytes
    }}

    init(count: Int32) {{
        self.bytes = [UInt8](repeating: 0, count: Int(count))
    }}

    var count: Int32 {{ Int32(bytes.count) }}

    var isEmpty: Bool {{ bytes.isEmpty }}

    func fill(_ value: UInt8) {{
        for index in bytes.indices {{
            bytes[index] = value
        }}
    }}

    /// Kotlin `ByteArray.copyInto(destination, destinationOffset, startIndex, endIndex)`.
    func copyInto(_ destination: ByteBuffer, _ destinationOffset: Int32 = 0, _ startIndex: Int32 = 0, _ endIndex: Int32? = nil) {{
        let start = Int(startIndex)
        let end = endIndex.map {{ Int($0) }} ?? bytes.count
        let slice = bytes[start..<end]
        let base = Int(destinationOffset)
        destination.bytes.replaceSubrange(base..<(base + slice.count), with: slice)
    }}
}}

struct Ptr {{
    let buffer: ByteBuffer
    let off: Int32

    init(_ buffer: ByteBuffer, _ off: Int32 = 0) {{
        self.buffer = buffer
        self.off = off
    }}

    private init(buffer: ByteBuffer, off: Int32) {{
        self.buffer = buffer
        self.off = off
    }}

    func plus(_ delta: Int32) -> Ptr {{
        Ptr(buffer: buffer, off: off &+ delta)
    }}
}}

let C_DONE: Int32 = -1

func b(_ value: Bool) -> Int32 {{ value ? 1 : 0 }}

func f32(_ value: Double) -> Double {{ Double(Float(value)) }}

func uLt(_ a: Int32, _ b: Int32) -> Bool {{ UInt32(bitPattern: a) < UInt32(bitPattern: b) }}

func uLe(_ a: Int32, _ b: Int32) -> Bool {{ UInt32(bitPattern: a) <= UInt32(bitPattern: b) }}

func uGt(_ a: Int32, _ b: Int32) -> Bool {{ UInt32(bitPattern: a) > UInt32(bitPattern: b) }}

func uGe(_ a: Int32, _ b: Int32) -> Bool {{ UInt32(bitPattern: a) >= UInt32(bitPattern: b) }}

/// Kotlin `Integer.compareUnsigned(a, b)`: -1, 0 or 1 from the UInt32 bit patterns.
func compareUnsigned(_ a: Int32, _ b: Int32) -> Int32 {{
    let left = UInt32(bitPattern: a)
    let right = UInt32(bitPattern: b)
    if left < right {{ return -1 }}
    if left > right {{ return 1 }}
    return 0
}}

func sBorrow4(_ a: Int32, _ b: Int32) -> Bool {{
    let r = a &- b
    return ((a ^ b) & (a ^ r)) < 0
}}

func u64ToDouble(_ value: Int64) -> Double {{ Double(UInt64(bitPattern: value)) }}

func readI32(_ p: Ptr) -> Int32 {{
    let base = Int(p.off)
    let bytes = p.buffer.bytes
    let value = UInt32(bytes[base])
        | (UInt32(bytes[base + 1]) << 8)
        | (UInt32(bytes[base + 2]) << 16)
        | (UInt32(bytes[base + 3]) << 24)
    return Int32(bitPattern: value)
}}

func writeI32(_ p: Ptr, _ value: Int32) {{
    let base = Int(p.off)
    let bits = UInt32(bitPattern: value)
    p.buffer.bytes[base] = UInt8(truncatingIfNeeded: bits)
    p.buffer.bytes[base + 1] = UInt8(truncatingIfNeeded: bits >> 8)
    p.buffer.bytes[base + 2] = UInt8(truncatingIfNeeded: bits >> 16)
    p.buffer.bytes[base + 3] = UInt8(truncatingIfNeeded: bits >> 24)
}}

func readI64(_ p: Ptr) -> Int64 {{
    let base = Int(p.off)
    let bytes = p.buffer.bytes
    var value: UInt64 = 0
    for index in 0..<8 {{
        value |= UInt64(bytes[base + index]) << (8 * UInt64(index))
    }}
    return Int64(bitPattern: value)
}}

func writeI64(_ p: Ptr, _ value: Int64) {{
    let base = Int(p.off)
    let bits = UInt64(bitPattern: value)
    for index in 0..<8 {{
        p.buffer.bytes[base + index] = UInt8(truncatingIfNeeded: bits >> (8 * UInt64(index)))
    }}
}}

func readF32(_ p: Ptr) -> Double {{ Double(Float(bitPattern: UInt32(bitPattern: readI32(p)))) }}

func writeF32(_ p: Ptr, _ value: Double) {{ writeI32(p, Int32(bitPattern: Float(value).bitPattern)) }}

func readF64(_ p: Ptr) -> Double {{ Double(bitPattern: UInt64(bitPattern: readI64(p))) }}

func writeF64(_ p: Ptr, _ value: Double) {{ writeI64(p, Int64(bitPattern: value.bitPattern)) }}

/// Kotlin `Double.toInt()`: truncates toward zero and clamps; NaN becomes 0.
func clampToInt32(_ value: Double) -> Int32 {{
    if value.isNaN {{ return 0 }}
    if value <= Double(Int32.min) {{ return Int32.min }}
    if value >= Double(Int32.max) {{ return Int32.max }}
    return Int32(value)
}}

func clampToInt32(_ value: Float) -> Int32 {{
    if value.isNaN {{ return 0 }}
    if value <= Float(Int32.min) {{ return Int32.min }}
    if value >= Float(Int32.max) {{ return Int32.max }}
    return Int32(value)
}}

/// Kotlin `Double.toLong()`: truncates toward zero and clamps; NaN becomes 0.
func clampToInt64(_ value: Double) -> Int64 {{
    if value.isNaN {{ return 0 }}
    if value <= Double(Int64.min) {{ return Int64.min }}
    if value >= Double(Int64.max) {{ return Int64.max }}
    return Int64(value)
}}

func clampToInt64(_ value: Float) -> Int64 {{
    if value.isNaN {{ return 0 }}
    if value <= Float(Int64.min) {{ return Int64.min }}
    if value >= Float(Int64.max) {{ return Int64.max }}
    return Int64(value)
}}
"""


def _runtime_decl_signature(name: str, tokens) -> None:
    """Reject a skipped declaration whose shape disagrees with the runtime."""
    texts = [token.text for token in tokens]
    index = 0
    while index < len(texts) and texts[index] in MODIFIERS:
        index += 1
    if name == "Ptr":
        if texts[index] == "data":
            index += 1
        if texts[index] != "class":
            raise TranslationError(
                f"shared preamble mismatch: runtime type {name!r} is not a class"
            )
        return
    if name == "C_DONE":
        if texts[index] != "val" or texts[index + 1] != name:
            raise TranslationError(
                f"shared preamble mismatch: runtime constant {name!r} is not a val"
            )
        if texts[index + 2] == ":":
            actual = KOTLIN_TO_SWIFT_TYPE.get(texts[index + 3], texts[index + 3])
        else:
            actual = RUNTIME_CONSTANTS[name]
        if actual != RUNTIME_CONSTANTS[name]:
            raise TranslationError(
                f"shared preamble mismatch: {name}: {actual}, runtime has "
                f"{RUNTIME_CONSTANTS[name]}"
            )
        return
    if texts[index] != "fun" or texts[index + 1] != name or texts[index + 2] != "(":
        raise TranslationError(
            f"shared preamble mismatch: runtime helper {name!r} is not a fun"
        )
    index += 3
    params = []
    while index < len(texts) and texts[index] != ")":
        if texts[index] in ("val", "var"):
            index += 1
        index += 1  # parameter name
        if index >= len(texts) or texts[index] != ":":
            raise TranslationError(
                f"shared preamble mismatch: {name}: malformed parameter list"
            )
        index += 1
        type_name = texts[index]
        index += 1
        params.append(KOTLIN_TO_SWIFT_TYPE.get(type_name, type_name))
        if index < len(texts) and texts[index] == "=":
            depth = 0
            while index < len(texts):
                token = texts[index]
                if token in ("(", "[", "{"):
                    depth += 1
                elif token in (")", "]", "}"):
                    if depth == 0:
                        break
                    depth -= 1
                elif token == "," and depth == 0:
                    break
                index += 1
        if index < len(texts) and texts[index] == ",":
            index += 1
    if index >= len(texts) or texts[index] != ")":
        raise TranslationError(
            f"shared preamble mismatch: {name}: unterminated parameter list"
        )
    index += 1
    returns = "Void"
    if index < len(texts) and texts[index] == ":":
        returns = KOTLIN_TO_SWIFT_TYPE.get(texts[index + 1], texts[index + 1])
    expected = RUNTIME_FUNCS[name]
    if (params, returns) != expected:
        raise TranslationError(
            f"shared preamble mismatch: {name}({', '.join(params)}) -> {returns}, "
            f"runtime has ({', '.join(expected[0])}) -> {expected[1]}"
        )


def validate_runtime_preamble(skipped) -> str | None:
    """Fail when the input's shared helpers are not the ones the runtime provides."""
    if not skipped:
        return None
    names = [name for name, _tokens in skipped]
    if len(names) != len(set(names)):
        raise TranslationError("shared preamble mismatch: a runtime helper is declared twice")
    missing = RUNTIME_SKIP - set(names)
    if missing:
        raise TranslationError(
            "shared preamble mismatch: missing runtime helper(s): "
            + ", ".join(sorted(missing))
        )
    signatures = {}
    for name, tokens in skipped:
        _runtime_decl_signature(name, tokens)
        signatures[name] = " ".join(token.text for token in tokens)
    payload = "\n".join(f"{name} {signatures[name]}" for name in sorted(signatures))
    digest = hashlib.sha256(payload.encode("utf-8")).hexdigest()
    if digest != RUNTIME_PREAMBLE_SHA256:
        raise TranslationError(
            f"shared preamble mismatch: sha256 {digest}, expected "
            f"{RUNTIME_PREAMBLE_SHA256}; VendorRuntime.swift no longer matches this "
            "source (update both together if the preamble changed on purpose)"
        )
    return digest


def runtime_source(version: str, preamble_digest: str | None = None) -> str:
    if preamble_digest is None:
        source = "// Source: shared Kotlin preamble, sha256 unavailable\n"
    else:
        source = (
            "// Source: shared Kotlin preamble declared by the generated cores, "
            f"sha256 {preamble_digest}\n"
        )
    header = (
        "// GENERATED — do not edit.\n"
        f"{source}"
        f"// Translator: Scripts/port-vendor-cores.py {version}\n"
        "\n"
    )
    return RUNTIME_SOURCE.format(header=header)


# ---------------------------------------------------------------------------
# Driver
# ---------------------------------------------------------------------------


def strip_prologue(source: str) -> str:
    """Drop the file annotation and package line; the generated header replaces them."""
    kept = []
    for line in source.splitlines():
        stripped = line.strip()
        if stripped.startswith("@file:") or stripped.startswith("package "):
            continue
        kept.append(line)
    return "\n".join(kept) + "\n"


def header_for(source_label: str, commit: str, digest: str, version: str) -> str:
    return (
        "// GENERATED — do not edit.\n"
        f"// Source: {source_label} @ {commit}, sha256 {digest}\n"
        f"// Translator: Scripts/port-vendor-cores.py {version}\n"
        "\n"
        "import Foundation\n"
        "\n"
    )


def translate(source_text: str, source_label: str, commit: str, version: str):
    digest = hashlib.sha256(source_text.encode("utf-8")).hexdigest()
    tokens, comments = tokenize(strip_prologue(source_text))
    parser = Parser(tokens, comments)
    decls = parser.parse_file()
    preamble_digest = validate_runtime_preamble(parser.skipped)
    emitter = Emitter(header_for(source_label, commit, digest, version))
    output = emitter.emit_file(decls)
    stats = {
        "sha256": digest,
        "preamble_sha256": preamble_digest,
        "declarations": len(decls),
        "lines": output.count("\n"),
        "functions": sum(1 for d in decls if d[0] == "fun"),
        "classes": sum(1 for d in decls if d[0] == "class"),
    }
    return output, stats


def check_file(text: str, path: Path) -> bool:
    if not path.exists():
        print(f"missing generated file: {path}", file=sys.stderr)
        return False
    existing = path.read_text(encoding="utf-8")
    if existing == text:
        return True
    diff = difflib.unified_diff(
        existing.splitlines(keepends=True),
        text.splitlines(keepends=True),
        fromfile=str(path),
        tofile="<regenerated>",
    )
    sys.stderr.writelines(diff)
    return False


def main(argv) -> int:
    parser = argparse.ArgumentParser(
        description="Translate a generated vendor core from Kotlin to Swift.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument("source", help="Kotlin source file")
    parser.add_argument("--output", required=True, help="Swift output path")
    parser.add_argument("--commit", required=True, help="source repository commit")
    parser.add_argument("--source-label", default=None, help="path recorded in the header (default: source as given)")
    parser.add_argument("--check", action="store_true", help="regenerate and diff instead of writing")
    args = parser.parse_args(argv)

    source_text = Path(args.source).read_text(encoding="utf-8")
    output, stats = translate(
        source_text, args.source_label or args.source, args.commit, TRANSLATOR_VERSION
    )
    runtime = runtime_source(TRANSLATOR_VERSION, stats["preamble_sha256"])

    out_path = Path(args.output)
    runtime_path = out_path.with_name(RUNTIME_FILENAME)

    if args.check:
        with tempfile.TemporaryDirectory() as scratch:
            fresh = Path(scratch)
            pairs = [
                (fresh / out_path.name, out_path, output),
                (fresh / runtime_path.name, runtime_path, runtime),
            ]
            for temp_path, _committed, text in pairs:
                temp_path.write_text(text, encoding="utf-8")
            drifted = False
            for temp_path, committed, _text in pairs:
                if not check_file(temp_path.read_text(encoding="utf-8"), committed):
                    drifted = True
            if drifted:
                print("drift detected: regenerate with the command in the script docstring", file=sys.stderr)
                return 1
            print(f"unchanged: {out_path} (+{RUNTIME_FILENAME})")
            return 0

    for needle, violation in (("print(", "print()"), ("Trio", '"Trio"'), ("UIKit", "UIKit")):
        if needle in output:
            raise TranslationError(f"generated output violates the plan constraints: {violation}")

    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(output, encoding="utf-8")
    runtime_path.write_text(runtime, encoding="utf-8")
    print(
        f"wrote {out_path} ({stats['lines']} lines, {stats['functions']} functions, "
        f"{stats['classes']} types) and {runtime_path.name}; source sha256 {stats['sha256']}"
    )
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except TranslationError as error:
        print(f"error: {error}", file=sys.stderr)
        sys.exit(2)
