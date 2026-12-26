#!/usr/bin/env python3
"""ClientProbe's lint for Queue.lua and reader for the results file. Python 3.8+, standard library only.

    python cprobe.py lint [Queue.lua]
    python cprobe.py read [ClientProbe.lua] [--queue ID] [--wow DIR]

lint   checks that Queue.lua holds `local _, ns = ...` and one assignment of a table literal to `ns.queue`, and
       nothing else, then checks the queue against the addon's rules (the same limits as QueueFile.lua). Lua
       outside the table literal would run with the addon's rights before the player sees anything, so the
       shape check is strict: no names as values, no calls, no operators, no second statement. Without a path
       it lints the Queue.lua next to this script. Warnings (unknown fields, a call that the sandbox will block,
       a loop that may not end) do not fail the lint.
read   prints the results file as JSON: {"format", "refused", "runs": {queueId: run}}. --queue prints one run.
       Without a path it looks under --wow (default: the usual install folder) for the newest
       WTF/Account/<ACCOUNT>/SavedVariables/ClientProbe.lua.

Neither command executes Lua: both files are read as text by a small parser.

Exit codes: 0 ok; 1 the lint failed; 2 the file does not parse (results: maybe read while the client wrote it);
3 --queue names no run; 4 the file cannot be read or found; 6 the results file has a format this reader does not
know. Every failure prints a `cprobe: ...` line naming the link that broke.
"""

from __future__ import annotations

import argparse
import glob
import json
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))

# The limits of QueueFile.lua. Keep the two in step.
FORMAT = 1
MAX_PROBES = 50
MAX_ACTIONS = 5
MAX_CODE = 8192
MAX_QUEUE = 131072
MAX_NOTE = 200
MAX_LABEL = 80
MAX_REASON = 120
MAX_DELAY = 30
MAX_PRELOAD = 200
MAX_WATCH_SPELLS = 40
MAX_FILE = 131072  # the spec's "Queue file 128 KiB"

KNOWN = {
    "queue": {"format", "id", "note", "ack", "delay", "preload", "probes", "actions", "watch"},
    "watch": {"spells"},
    "probe": {"id", "label", "code"},
    "action": {"action", "args", "reason"},
    "preload": {"items", "spells"},
}

KEYWORDS = {
    "and", "break", "do", "else", "elseif", "end", "false", "for", "function", "if", "in", "local", "nil", "not",
    "or", "repeat", "return", "then", "true", "until", "while",
}  # fmt: skip


class LuaError(ValueError):
    """Text that is not the Lua this module accepts; the message names the line."""


# --- Lexer: Lua 5.1, on text decoded as latin-1 so one character is one byte (Lua strings are bytes) ----------

_SYMBOLS = ("...", "..", "==", "~=", "<=", ">=", "+", "-", "*", "/", "%", "^", "#", "<", ">", "=", "(", ")", "{",
            "}", "[", "]", ";", ":", ",", ".")  # fmt: skip
_NAME = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
_NUMBER = re.compile(r"0[xX][0-9a-fA-F]+|(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?")
_LONG_OPEN = re.compile(r"\[(=*)\[")
_DIGITS = "0123456789"  # str.isdigit() also takes latin-1 superscripts such as "²"
_ESCAPES = {"n": "\n", "t": "\t", "r": "\r", "a": "\a", "b": "\b", "f": "\f", "v": "\v", "\\": "\\", '"': '"',
            "'": "'", "\n": "\n"}  # fmt: skip


class Token:
    __slots__ = ("kind", "value", "line")

    def __init__(self, kind, value, line):
        self.kind = kind  # name, keyword, string, number, symbol, eof
        self.value = value
        self.line = line

    def __repr__(self):
        return f"{self.kind} {self.value!r} (line {self.line})"


def _long_bracket(text: str, pos: int, line: int, what: str):
    """Reads [==[ ... ]==] at pos. Returns (body, end position, lines spanned)."""
    m = _LONG_OPEN.match(text, pos)
    level = m.group(1)
    close = "]" + level + "]"
    start = m.end()
    end = text.find(close, start)
    if end < 0:
        raise LuaError(f"line {line}: unfinished long {what}")
    body = text[start:end]
    # Lua 5.1 (LUA_COMPAT_LSTR) refuses [[ inside a level-0 long string or comment.
    if level == "" and "[[" in body:
        at = line + body[: body.index("[[")].count("\n")
        raise LuaError(f'line {at}: Lua 5.1 refuses "[[" inside [[...]]: use [=[ ... ]=] for this {what}')
    if body.startswith("\r\n") or body.startswith("\n\r"):
        body = body[2:]
    elif body[:1] in ("\n", "\r"):
        body = body[1:]
    return body, end + len(close), text.count("\n", pos, end + len(close))


def _short_string(text: str, pos: int, line: int):
    quote = text[pos]
    out = []
    i = pos + 1
    while True:
        if i >= len(text) or text[i] == "\n":
            raise LuaError(f"line {line}: unfinished string")
        c = text[i]
        if c == quote:
            return "".join(out), i + 1
        if c == "\\":
            n = text[i + 1 : i + 2]
            if n and n in _DIGITS:
                j = i + 1
                while j < len(text) and j < i + 4 and text[j] in _DIGITS:
                    j += 1
                byte = int(text[i + 1 : j])
                if byte > 255:
                    raise LuaError(f"line {line}: escape \\{byte} is above 255")
                out.append(chr(byte))
                i = j
                continue
            if n == "\r" and text[i + 2 : i + 3] == "\n":  # backslash-newline in a file saved with CRLF
                out.append("\n")
                line += 1
                i += 3
                continue
            if n not in _ESCAPES:
                raise LuaError(f"line {line}: escape \\{n} is not Lua 5.1 (no \\x, \\u or \\z)")
            out.append(_ESCAPES[n])
            if n == "\n":
                line += 1
            i += 2
            continue
        out.append(c)
        i += 1


def lex(text: str) -> list:
    toks = []
    pos, line, n = 0, 1, len(text)
    while pos < n:
        c = text[pos]
        if c == "\n":
            line += 1
            pos += 1
        elif c in " \t\r\f\v":
            pos += 1
        elif text.startswith("--", pos):
            if _LONG_OPEN.match(text, pos + 2):
                _, end, lines = _long_bracket(text, pos + 2, line, "comment")
                pos, line = end, line + lines
            else:
                end = text.find("\n", pos)
                pos = n if end < 0 else end
        elif c == "[" and _LONG_OPEN.match(text, pos):
            body, end, lines = _long_bracket(text, pos, line, "string")
            toks.append(Token("string", body, line))
            pos, line = end, line + lines
        elif c in "\"'":
            value, end = _short_string(text, pos, line)
            toks.append(Token("string", value, line))
            line += text.count("\n", pos, end)
            pos = end
        elif c in _DIGITS or (c == "." and text[pos + 1 : pos + 2] in _DIGITS and pos + 1 < n):
            m = _NUMBER.match(text, pos)
            raw = m.group(0)
            if _NAME.match(text, m.end()):
                raise LuaError(f"line {line}: malformed number near {text[pos:m.end() + 1]!r}")
            toks.append(Token("number", int(raw, 16) if raw[:2] in ("0x", "0X") else _num(raw), line))
            pos = m.end()
        elif _NAME.match(text, pos):
            word = _NAME.match(text, pos).group(0)
            toks.append(Token("keyword" if word in KEYWORDS else "name", word, line))
            pos += len(word)
        else:
            for s in _SYMBOLS:
                if text.startswith(s, pos):
                    toks.append(Token("symbol", s, line))
                    pos += len(s)
                    break
            else:
                raise LuaError(f"line {line}: unexpected character {c!r}")
    toks.append(Token("eof", None, line))
    return toks


def _num(raw: str):
    if re.fullmatch(r"\d+", raw):
        return int(raw, 10)
    f = float(raw)
    return int(f) if f.is_integer() and abs(f) < 2**53 else f


# --- Table literals --------------------------------------------------------------------------------------------


class LuaTable:
    """A parsed table constructor: keys in source order. Integer-valued keys are ints."""

    def __init__(self, line):
        self.items = {}
        self.line = line

    def get(self, key, default=None):
        return self.items.get(key, default)

    def is_list(self):
        return all(isinstance(k, int) and not isinstance(k, bool) for k in self.items) and sorted(self.items) == list(
            range(1, len(self.items) + 1)
        )

    def as_list(self):
        return [self.items[i] for i in range(1, len(self.items) + 1)]


class _Parser:
    def __init__(self, toks, strict: bool):
        self.toks = toks
        self.i = 0
        self.strict = strict  # lint: refuse names as values and duplicate keys

    def peek(self, ahead=0):
        return self.toks[min(self.i + ahead, len(self.toks) - 1)]

    def take(self, kind=None, value=None, what=None):
        t = self.peek()
        if (kind and t.kind != kind) or (value is not None and t.value != value):
            want = what or repr(value if value is not None else kind)
            got = "the end of the file" if t.kind == "eof" else repr(t.value)
            raise LuaError(f"line {t.line}: expected {want}, found {got}")
        self.i += 1
        return t

    def value(self):
        t = self.peek()
        if t.kind == "symbol" and t.value == "{":
            return self.table()
        if t.kind in ("string", "number"):
            self.i += 1
            return t.value
        if t.kind == "symbol" and t.value == "-" and self.peek(1).kind == "number":
            self.i += 2
            return -self.toks[self.i - 1].value
        if t.kind == "keyword" and t.value in ("true", "false"):
            self.i += 1
            return t.value == "true"
        if t.kind == "keyword" and t.value == "nil" and not self.strict:
            self.i += 1
            return None
        if t.kind == "eof":
            raise LuaError(f"line {t.line}: the file ends inside the table")
        if self.strict:
            raise LuaError(
                f"line {t.line}: {t.value!r} is not a literal. Values in Queue.lua are strings, numbers, true, false "
                "or tables: no names, calls, operators or functions"
            )
        raise LuaError(f"line {t.line}: unexpected {t.value!r}")

    def table(self):
        open_ = self.take("symbol", "{")
        out = LuaTable(open_.line)
        auto = 1
        while not (self.peek().kind == "symbol" and self.peek().value == "}"):
            t = self.peek()
            if t.kind == "symbol" and t.value == "[":
                self.i += 1
                k = self.peek()
                if k.kind not in ("string", "number"):
                    raise LuaError(f"line {k.line}: a [key] must be a string or a number")
                self.i += 1
                key = k.value
                self.take("symbol", "]")
                self.take("symbol", "=", what='"=" after the [key]')
            elif t.kind == "name" and self.peek(1).kind == "symbol" and self.peek(1).value == "=":
                key = t.value
                self.i += 2
            else:
                key = auto
                auto += 1
            line = self.peek().line
            v = self.value()
            if key in out.items and self.strict:
                raise LuaError(f"line {line}: key {key!r} appears twice in one table; Lua keeps the last one silently")
            out.items[key] = v
            sep = self.peek()
            if sep.kind == "symbol" and sep.value in (",", ";"):
                self.i += 1
            elif not (sep.kind == "symbol" and sep.value == "}"):
                got = "the end of the file" if sep.kind == "eof" else repr(sep.value)
                raise LuaError(
                    f"line {sep.line}: expected ',' or '}}' after a value, found {got}. Values in Queue.lua are literals "
                    "only: no operators, calls or concatenation"
                )
        self.take("symbol", "}")
        return out


# --- Queue.lua shape -------------------------------------------------------------------------------------------

SHAPE = "Queue.lua must hold `local _, ns = ...` and then one `ns.queue = { ... }` table literal, nothing else"


def parse_queue_file(text: str) -> LuaTable:
    """The table assigned to ns.queue. Raises LuaError naming the first thing outside the allowed shape."""
    if text.startswith("\xef\xbb\xbf"):  # UTF-8 byte order mark, read as latin-1
        text = text[3:]
    p = _Parser(lex(text), strict=True)
    header = [("keyword", "local"), ("name", "_"), ("symbol", ","), ("name", "ns"), ("symbol", "="), ("symbol", "...")]
    for kind, value in header:
        t = p.peek()
        if t.kind != kind or t.value != value:
            got = "the end of the file" if t.kind == "eof" else repr(t.value)
            raise LuaError(f"line {t.line}: {SHAPE}. The first statement must be `local _, ns = ...`; found {got}")
        p.i += 1
    _skip_semicolon(p)
    for kind, value in [("name", "ns"), ("symbol", "."), ("name", "queue"), ("symbol", "=")]:
        t = p.peek()
        if t.kind != kind or t.value != value:
            got = "the end of the file" if t.kind == "eof" else repr(t.value)
            raise LuaError(f"line {t.line}: {SHAPE}. After the first line comes `ns.queue = {{`; found {got}")
        p.i += 1
    t = p.peek()
    if not (t.kind == "symbol" and t.value == "{"):
        raise LuaError(f"line {t.line}: {SHAPE}. ns.queue must be assigned a table literal `{{ ... }}`")
    queue = p.table()
    _skip_semicolon(p)
    t = p.peek()
    if t.kind != "eof":
        raise LuaError(
            f"line {t.line}: {SHAPE}. Found {t.value!r} after the table: code there runs with the addon's rights, "
            "before the player approves anything"
        )
    return queue


def _skip_semicolon(p):
    t = p.peek()
    if t.kind == "symbol" and t.value == ";":
        p.i += 1


# --- Queue rules (QueueFile.check) -----------------------------------------------------------------------------

_ID = re.compile(r"[A-Za-z0-9_\-]{1,64}")
_CONTROL = re.compile(r"[\x00-\x1f\x7f]")
_CONTROL_CODE = re.compile(r"[\x00-\x08\x0b-\x1f\x7f]")


def _valid_id(s) -> bool:
    return isinstance(s, str) and _ID.fullmatch(s) is not None


def _is_num(v) -> bool:
    return isinstance(v, (int, float)) and not isinstance(v, bool)


def _unknown(t: LuaTable, known: set, prefix: str, out: list):
    for k in t.items:
        if k not in known:
            out.append(prefix + str(k))


def check_queue(q: LuaTable) -> tuple[list, list]:
    """(errors, warnings). The first error is the one the addon would refuse the queue with."""
    errors, warnings, unknown = [], [], []
    if q.get("format") != FORMAT:
        f = q.get("format")
        errors.append(f"format must be {FORMAT}" + ("" if f is None else f" (found {f!r})"))
    if not _valid_id(q.get("id")):
        errors.append("id must be 1 to 64 characters from A-Z, a-z, 0-9, _ and -")
    _unknown(q, KNOWN["queue"], "", unknown)
    note = q.get("note")
    if note is not None and (not isinstance(note, str) or len(note) > MAX_NOTE or _CONTROL.search(note)):
        errors.append(f"note must be one line of at most {MAX_NOTE} characters")
    ack = q.get("ack")
    if ack is not None and not (isinstance(ack, LuaTable) and ack.is_list() and all(map(_valid_id, ack.as_list()))):
        errors.append("ack must be a list of queue ids")
    delay = q.get("delay", 0)
    if not _is_num(delay) or not 0 <= delay <= MAX_DELAY:
        errors.append(f"delay must be a number of seconds from 0 to {MAX_DELAY}")
    preload = q.get("preload")
    if preload is not None:
        if not isinstance(preload, LuaTable):
            errors.append("preload must be a table with items and spells")
        else:
            _unknown(preload, KNOWN["preload"], "preload.", unknown)
            for what in ("items", "spells"):
                ids = preload.get(what)
                if ids is None:
                    continue
                name = "preload." + what
                if not isinstance(ids, LuaTable) or not ids.is_list():
                    errors.append(f"{name} must be a list of ids")
                elif len(ids.items) > MAX_PRELOAD:
                    errors.append(f"{name} holds {len(ids.items)} ids; the most is {MAX_PRELOAD}")
                elif not all(isinstance(v, int) and not isinstance(v, bool) and v >= 1 for v in ids.as_list()):
                    errors.append(f"{name} must be a list of positive whole numbers")
    watch = q.get("watch")
    if watch is not None:
        if not isinstance(watch, LuaTable):
            errors.append("watch must be a table with spells")
        else:
            _unknown(watch, KNOWN["watch"], "watch.", unknown)
            ids = watch.get("spells")
            if ids is not None:
                if not isinstance(ids, LuaTable) or not ids.is_list():
                    errors.append("watch.spells must be a list of ids")
                elif len(ids.items) > MAX_WATCH_SPELLS:
                    errors.append(f"watch.spells holds {len(ids.items)} ids; the most is {MAX_WATCH_SPELLS}")
                elif not all(isinstance(v, int) and not isinstance(v, bool) and v >= 1 for v in ids.as_list()):
                    errors.append("watch.spells must be a list of positive whole numbers")
    total = len(note) if isinstance(note, str) else 0
    probes = q.get("probes")
    if not isinstance(probes, LuaTable) or not probes.is_list():
        errors.append("probes must be a list")
        probes = None
    elif len(probes.items) > MAX_PROBES:
        errors.append(f"probes holds {len(probes.items)} entries; the most is {MAX_PROBES}")
    seen = set()
    for i, p in enumerate(probes.as_list() if probes else [], 1):
        where = f"probes[{i}]"
        if not isinstance(p, LuaTable):
            errors.append(f"{where} must be a table")
            continue
        pid, label, code = p.get("id"), p.get("label"), p.get("code")
        if not _valid_id(pid):
            errors.append(f"{where}.id must be 1 to 64 characters from A-Z, a-z, 0-9, _ and -")
        elif pid in seen:
            errors.append(f"{where}.id {pid} is used twice")
        else:
            seen.add(pid)
        if not isinstance(label, str) or label == "" or len(label) > MAX_LABEL or _CONTROL.search(label):
            errors.append(f"{where}.label must be 1 to {MAX_LABEL} characters on one line")
        if not isinstance(code, str) or len(code) > MAX_CODE:
            errors.append(f"{where}.code must be a string of at most {MAX_CODE} bytes")
            code = None
        elif _CONTROL_CODE.search(code):
            errors.append(f"{where}.code holds a control character other than tab and newline")
        _unknown(p, KNOWN["probe"], where + ".", unknown)
        total += (len(code) if code else 0) + (len(label) if isinstance(label, str) else 0)
        if code:
            for w in code_warnings(code):
                warnings.append(f"{where} ({pid}): {w}")
    actions = q.get("actions")
    if actions is not None:
        if not isinstance(actions, LuaTable) or not actions.is_list() or len(actions.items) > MAX_ACTIONS:
            errors.append(f"actions must be a list of at most {MAX_ACTIONS} requests")
        else:
            for i, a in enumerate(actions.as_list(), 1):
                where = f"actions[{i}]"
                if not isinstance(a, LuaTable) or not isinstance(a.get("action"), str) or a.get("action") == "" or (
                    _CONTROL.search(a.get("action"))
                ):
                    errors.append(f"{where}.action must name an action")
                    continue
                reason = a.get("reason")
                if reason is not None and (
                    not isinstance(reason, str) or len(reason) > MAX_REASON or _CONTROL.search(reason)
                ):
                    errors.append(f"{where}.reason must be at most {MAX_REASON} characters on one line")
                args = a.get("args")
                if args is not None:
                    if not isinstance(args, LuaTable):
                        errors.append(f"{where}: args must be a table")
                    elif not all(
                        isinstance(k, str) and isinstance(v, (str, int, float, bool)) for k, v in args.items.items()
                    ):
                        errors.append(f"{where}: args holds only named strings, numbers and booleans")
                    else:
                        total += sum(len(k) + len(_lua_tostring(v)) for k, v in args.items.items())
                _unknown(a, KNOWN["action"], where + ".", unknown)
                total += len(a.get("action")) + (len(reason) if isinstance(reason, str) else 0)
    if total > MAX_QUEUE:
        errors.append("the queue holds more than 128 KiB of text")
    if unknown:
        warnings.insert(0, "the addon ignores these fields (listed in the run's ignoredFields): " + ", ".join(unknown))
    return errors, warnings


def _lua_tostring(v) -> str:
    if isinstance(v, bool):
        return "true" if v else "false"
    return str(v)


# --- Probe code warnings ---------------------------------------------------------------------------------------


def _lua_list(path: str, marker: str) -> set:
    """The strings of the first {...} after marker in a Lua file, or an empty set when the file is absent."""
    try:
        with open(path, encoding="utf-8") as f:
            text = f.read()
    except OSError:
        return set()
    at = text.find(marker)
    start = text.find("{", at) if at >= 0 else -1
    end = text.find("\n}", start) if start >= 0 else -1  # the list's closing brace starts a line
    if end < 0:
        return set()
    body = text[start:end]
    return set(re.findall(r'"([^"]+)"', body))


_KNOWN_NAMES = None


def _known_names():
    """(allowlist, base names) from the addon files next to this script; empty when they are not there."""
    global _KNOWN_NAMES
    if _KNOWN_NAMES is None:
        allow = _lua_list(os.path.join(HERE, "Data", "Allow.lua"), "ns.Allow =")
        sandbox = os.path.join(HERE, "Sandbox.lua")
        base = _lua_list(sandbox, "local BASE =") | _lua_list(sandbox, "local EXTRAS =")
        base |= _lua_list(sandbox, "local LIBRARIES =") | {"print", "getmetatable", "Enum", "self", "_G"}
        _KNOWN_NAMES = (allow, base)
    return _KNOWN_NAMES


def code_warnings(code: str) -> list:
    """What the sandbox will do that the assistant may not expect. Never fails the lint."""
    try:
        toks = lex(code)
    except LuaError as e:
        return [f"code does not lex ({e}); the probe will end with status error"]
    out = []
    allow, base = _known_names()
    local = set()
    for i, t in enumerate(toks):
        prev = toks[i - 1] if i else None
        if t.kind == "keyword" and t.value in ("local", "for", "function"):
            j = i + 1
            while toks[j].kind == "name" or (toks[j].kind == "symbol" and toks[j].value in (",", "(", ".", ":")):
                if toks[j].kind == "name":
                    local.add(toks[j].value)
                j += 1
        if t.kind == "keyword" and t.value == "while" and toks[i + 1].value == "true":
            out.append("`while true` loop: if it never breaks, the player's game freezes")
        if t.kind == "keyword" and t.value == "until" and toks[i + 1].value == "false":
            out.append("`until false` loop: if it never breaks, the player's game freezes")
        if t.kind != "name" or (prev and prev.kind == "symbol" and prev.value in (".", ":")):
            continue
        if prev and prev.kind == "keyword" and prev.value == "function":
            continue
        name, j = t.value, i + 1
        while toks[j].kind == "symbol" and toks[j].value == "." and toks[j + 1].kind == "name":
            name += "." + toks[j + 1].value
            j += 2
        if not (toks[j].kind == "symbol" and toks[j].value == "(" or toks[j].kind == "string"):
            continue
        root = name.split(".", 1)[0]
        if root in local or root in base or name in allow or not allow:
            continue
        if "." in name and not root.startswith("C_"):
            continue  # a field of a table the probe built, or a library function (string.format)
        out.append(f"calls {name}, which is not on the read allowlist: the probe will end with status blocked")
    return sorted(set(out), key=out.index)


def lint_text(text: str) -> tuple[list, list]:
    if len(text) > MAX_FILE:
        return [f"Queue.lua is {len(text)} bytes; the most is {MAX_FILE} (128 KiB)"], []
    try:
        queue = parse_queue_file(text)
    except LuaError as e:
        return [str(e)], []
    return check_queue(queue)


# --- Results file (SavedVariables) -----------------------------------------------------------------------------


def parse_saved_variables(text: str) -> dict:
    """NAME = value statements, as the client writes them. Values are literals; nothing is executed."""
    p = _Parser(lex(text), strict=False)
    out = {}
    while p.peek().kind != "eof":
        name = p.take("name", what="a variable name").value
        p.take("symbol", "=")
        out[name] = p.value()
    return out


def to_json(v):
    """LuaTable -> list (keys 1..n) or dict with string keys; strings back from latin-1 to UTF-8."""
    if isinstance(v, LuaTable):
        if v.items and v.is_list():
            return [to_json(x) for x in v.as_list()]
        return {_key(k): to_json(x) for k, x in v.items.items()}
    if isinstance(v, str):
        return v.encode("latin-1").decode("utf-8", errors="replace")
    return v


def _key(k) -> str:
    if isinstance(k, str):
        return to_json(k)
    return _lua_tostring(k)


def default_wow_dirs() -> list:
    if sys.platform == "darwin":
        return ["/Applications/World of Warcraft"]
    return [r"C:\Program Files (x86)\World of Warcraft"]


def find_results(wow: str):
    pattern = os.path.join(wow, "_forever_", "WTF", "Account", "*", "SavedVariables", "ClientProbe.lua")
    found = sorted(glob.glob(pattern), key=os.path.getmtime, reverse=True)
    return found[0] if found else None


def read_results(text: str, queue_id=None):
    """(exit code, JSON-ready value or message)."""
    try:
        db = parse_saved_variables(text).get("ClientProbeDB")
    except LuaError as e:
        return 2, f"the results file does not parse (read while the client was writing it?): {e}"
    if not isinstance(db, LuaTable):
        return 2, "the results file holds no ClientProbeDB table (the addon has not saved yet)"
    fmt = db.get("format")
    if _is_num(fmt) and fmt > FORMAT:
        return 6, f"the results file uses format {fmt}; this reader knows format {FORMAT}. Stop: do not guess"
    runs = {}
    raw = db.get("runs")
    for run in raw.as_list() if isinstance(raw, LuaTable) and raw.is_list() else []:
        if isinstance(run, LuaTable) and isinstance(run.get("queueId"), str):
            runs[to_json(run.get("queueId"))] = to_json(run)
    if queue_id is not None:
        if queue_id not in runs:
            have = ", ".join(runs) or "none"
            return 3, f"no run with queueId {queue_id} (runs in the file: {have})"
        return 0, runs[queue_id]
    return 0, {
        "format": fmt,
        "refused": to_json(db.get("refused")),
        "selftestQueue": to_json((db.get("selftest") or LuaTable(0)).get("queue"))
        if isinstance(db.get("selftest"), LuaTable)
        else None,
        "runs": runs,
    }


# --- Command line ----------------------------------------------------------------------------------------------


def _read(path: str):
    with open(path, "rb") as f:
        return f.read().decode("latin-1")


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(prog="cprobe.py", description=__doc__.splitlines()[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    lp = sub.add_parser("lint", help="check Queue.lua before asking the player to reload")
    lp.add_argument("path", nargs="?", default=os.path.join(HERE, "Queue.lua"))
    rp = sub.add_parser("read", help="print the results file as JSON by queueId")
    rp.add_argument("path", nargs="?")
    rp.add_argument("--queue", help="print only the run with this queueId")
    rp.add_argument("--wow", help="the World of Warcraft folder (holds _forever_)")
    a = ap.parse_args(argv)
    sys.stdout.reconfigure(encoding="utf-8")

    if a.cmd == "lint":
        try:
            text = _read(a.path)
        except OSError as e:
            print(f"cprobe: cannot read {a.path}: {e.strerror or e}", file=sys.stderr)
            return 4
        errors, warnings = lint_text(text)
        for w in warnings:
            print(f"warning: {w}")
        for e in errors:
            print(f"cprobe: {a.path}: {e}", file=sys.stderr)
        if errors:
            return 1
        print(f"ok: {a.path} holds one queue literal and passes the addon's rules")
        return 0

    path = a.path
    if path is None:
        dirs = [a.wow] if a.wow else default_wow_dirs()
        for d in dirs:
            path = find_results(d)
            if path:
                break
        if not path:
            print(
                f"cprobe: no ClientProbe.lua under {' or '.join(dirs)}\\_forever_\\WTF\\Account\\*\\SavedVariables "
                "(the addon has not saved yet, or pass --wow or the file path)",
                file=sys.stderr,
            )
            return 4
    try:
        text = _read(path)
    except OSError as e:
        print(f"cprobe: cannot read {path}: {e.strerror or e}", file=sys.stderr)
        return 4
    code, out = read_results(text, a.queue)
    if code:
        print(f"cprobe: {out}", file=sys.stderr)
        return code
    print(json.dumps(out, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
