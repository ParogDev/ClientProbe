#!/usr/bin/env python3
"""Generate Data/Allow.lua, the names a ClientProbe probe may call.

Inputs (both from Ketho/BlizzardInterfaceResources and Gethe/wow-ui-source, branch `forever`):
  --global-api  Resources/GlobalAPI.lua         every C function the client exposes
  --docs        Blizzard_APIDocumentationGenerated   argument and return types per function

Rules, in order:
  1. Keep functions whose name (the part after the namespace) starts with a read verb:
     Get, Is, Has, Can, Does, Should, Are, Unit, Find, followed by a capital letter or a digit
     (but not Unit followed by a write verb, as in UnitSetRole).
  2. Drop every name Data/Deny.lua matches (names, namespaces, prefixes).
  3. Drop functions the docs do not describe, unless they are in REVIEWED_UNDOCUMENTED.
  4. Drop what the docs say is unsafe: protected functions, functions that take a callback,
     functions that return a frame, texture, font string or other script object.
  5. A person reviews the diff of Data/Allow.lua. A read verb is a hint, not proof.

Standard library only. Usage:
  python tools/gen_allow.py --global-api <GlobalAPI.lua> --docs <dir> [--out Data/Allow.lua] [--check]
--check writes nothing and exits 1 when the file on disk differs from what would be generated.
"""

from __future__ import annotations

import argparse
import os
import re
import sys

READ_VERB = re.compile(r"^(Get|Is|Has|Can|Does|Should|Are|Unit|Find)[A-Z0-9]")
# "Unit" is a noun, not a verb: UnitSetRole writes. A write verb right after it drops the name.
UNIT_WRITE = re.compile(r"^Unit(Set|Clear|Reset|Send|Use|Delete)[A-Z]")

# Functions without a docs entry are dropped: the docs are the only check on what they return or take
# (GetGlobalEnvironment, undocumented, returns the real _G). These few were read and judged one by one.
# Add a name here only after reading what it returns in the Blizzard UI source.
REVIEWED_UNDOCUMENTED = {
    "GetInventoryItemLink",
    "GetInventoryItemID",
    "GetInventoryItemTexture",
    "GetInventoryItemCount",
    "GetInventoryItemQuality",
    "GetInventoryItemDurability",
    "GetProfessions",
    "GetProfessionInfo",
    "GetGuildInfo",
}

# Return types that are frames, regions or other script objects with methods that change the UI.
OBJECT_TYPES = {
    "ScriptObject",
    "ScriptRegion",
    "SimpleFrame",
    "SimpleButton",
    "SimpleTexture",
    "SimpleMaskTexture",
    "SimpleFont",
    "SimpleFontString",
    "SimpleRegion",
    "SimpleAnimGroup",
    "SimpleLine",
    "FrameScriptObject",
    "CScriptObject",
    "NamePlateFrame",
    "ChatBubbleFrame",
    "CooldownFrame",
    "ModelSceneFrame",
    "ModelSceneFrameActor",
    "HousingLayoutPinFrame",
    "HousingFixturePointFrame",
}


# --- A small reader for Lua table literals (data only; nothing is executed) -----------------------------------

TOKEN = re.compile(
    r"""
    (?P<ws>\s+|--\[\[.*?\]\]|--[^\n]*)
  | (?P<str>"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*')
  | (?P<num>-?0x[0-9a-fA-F]+|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)
  | (?P<name>[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*)
  | (?P<op>[{}\[\]=,;])
  | (?P<other>.)
    """,
    re.S | re.X,
)


def tokens(text: str):
    pos = 0
    while pos < len(text):
        m = TOKEN.match(text, pos)  # "other" catches the code after the table (it is never read)
        pos = m.end()
        kind = m.lastgroup
        if kind != "ws":
            yield kind, m.group(kind)


def unquote(s: str) -> str:
    body = s[1:-1]
    return re.sub(r"\\(.)", lambda m: {"n": "\n", "t": "\t"}.get(m.group(1), m.group(1)), body)


class TableReader:
    def __init__(self, toks):
        self.toks = list(toks)
        self.i = 0

    def peek(self):
        return self.toks[self.i] if self.i < len(self.toks) else (None, None)

    def take(self, value=None):
        tok = self.peek()
        if value is not None and tok[1] != value:
            raise ValueError(f"expected {value!r}, got {tok[1]!r}")
        self.i += 1
        return tok

    def value(self):
        kind, text = self.peek()
        if text == "{":
            return self.table()
        self.take()
        if kind == "str":
            return unquote(text)
        if kind == "num":
            return float(int(text, 16)) if "x" in text.lower() else float(text)
        if text in ("true", "false"):
            return text == "true"
        if text == "nil":
            return None
        return ("ref", text)  # a name such as Enum.SecretAspect.Alpha

    def table(self):
        self.take("{")
        out: dict = {}
        n = 0
        while self.peek()[1] != "}":
            kind, text = self.peek()
            if text == "[":
                self.take()
                key = self.value()
                self.take("]")
                self.take("=")
                out[key] = self.value()
            elif kind == "name" and self.toks[self.i + 1][1] == "=":
                self.take()
                self.take("=")
                out[text] = self.value()
            else:
                n += 1
                out[n] = self.value()
            if self.peek()[1] in (",", ";"):
                self.take()
        self.take("}")
        return out


def first_table_after(text: str, marker: str):
    at = text.index(marker) + len(marker)
    return TableReader(tokens(text[text.index("{", at) :])).table()


def as_list(t) -> list:
    if not isinstance(t, dict):
        return []
    return [t[k] for k in sorted(k for k in t if isinstance(k, int))]


# --- Inputs -----------------------------------------------------------------------------------------------------


def read_global_api(path: str) -> list[str]:
    text = open(path, encoding="utf-8").read()
    block = text[: text.index("local LuaAPI")]  # the C API; the Lua library list follows it
    return re.findall(r'^\s*"([^"]+)",', block, re.M)


def read_deny(path: str) -> list[dict]:
    rows = []
    for row in as_list(first_table_after(open(path, encoding="utf-8").read(), "ns.Deny =")):
        rows.append(
            {
                "id": row["id"],
                "names": set(as_list(row.get("names"))),
                "namespaces": set(as_list(row.get("namespaces"))),
                "prefixes": as_list(row.get("prefixes")),
            }
        )
    return rows


def denied_by(name: str, rows: list[dict]) -> str | None:
    ns = name.split(".", 1)[0] if "." in name else None
    for row in rows:
        if name in row["names"] or ns in row["namespaces"]:
            return row["id"]
        if ns is None and any(name.startswith(p) for p in row["prefixes"]):
            return row["id"]
    return None


def read_docs(folder: str) -> tuple[dict[str, str], set[str]]:
    """(full function name -> why the docs make it unsafe, every documented function name)."""
    unsafe: dict[str, str] = {}
    documented: set[str] = set()
    for fname in sorted(os.listdir(folder)):
        if not fname.endswith(".lua"):
            continue
        text = open(os.path.join(folder, fname), encoding="utf-8").read()
        if "AddDocumentationTable" not in text:
            continue
        try:
            doc = first_table_after(text, "=")
        except (ValueError, IndexError) as e:
            raise SystemExit(f"gen_allow: {fname} did not parse as a table literal: {e}")
        ns = doc.get("Namespace")
        for fn in as_list(doc.get("Functions")):
            name = f"{ns}.{fn['Name']}" if isinstance(ns, str) else fn["Name"]
            documented.add(name)
            if fn.get("IsProtectedFunction"):
                unsafe[name] = "protected"
                continue
            for arg in as_list(fn.get("Arguments")):
                t = str(arg.get("Type", ""))
                if t.endswith("Callback") or t in ("function", "luaFunction"):
                    unsafe[name] = "takes a callback"
            for ret in as_list(fn.get("Returns")):
                if ret.get("Type") in OBJECT_TYPES or ret.get("InnerType") in OBJECT_TYPES:
                    unsafe[name] = "returns a script object"
    return unsafe, documented


# --- Output -----------------------------------------------------------------------------------------------------

HEADER = """-- Generated by tools/gen_allow.py from BlizzardInterfaceResources (GlobalAPI.lua) and
-- Blizzard_APIDocumentationGenerated, branch forever. Do not edit by hand: change Data/Deny.lua or the script,
-- regenerate, and review the diff. A name here is callable from a probe; anything else is blocked.
local _, ns = ...

ns.Allow = {
"""


def render(names: list[str]) -> str:
    return HEADER + "".join(f'\t"{n}",\n' for n in names) + "}\n"


def main() -> int:
    here = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--global-api", required=True)
    ap.add_argument("--docs", required=True)
    ap.add_argument("--deny", default=os.path.join(here, "Data", "Deny.lua"))
    ap.add_argument("--out", default=os.path.join(here, "Data", "Allow.lua"))
    ap.add_argument("--check", action="store_true")
    args = ap.parse_args()

    deny = read_deny(args.deny)
    unsafe, documented = read_docs(args.docs)
    kept, dropped = [], {}
    for name in sorted(set(read_global_api(args.global_api))):
        short = name.rsplit(".", 1)[-1]
        if not READ_VERB.match(short):
            continue
        why = denied_by(name, deny) or unsafe.get(name) or ("unit write" if UNIT_WRITE.match(short) else None)
        if not why and name not in documented and name not in REVIEWED_UNDOCUMENTED:
            why = "undocumented"
        if why:
            dropped[why] = dropped.get(why, 0) + 1
        else:
            kept.append(name)

    out = render(kept)
    summary = ", ".join(f"{k} {v}" for k, v in sorted(dropped.items()))
    print(f"gen_allow: {len(kept)} names allowed; dropped: {summary}")
    if args.check:
        current = open(args.out, encoding="utf-8").read() if os.path.exists(args.out) else ""
        if current != out:
            print(f"gen_allow: {args.out} is stale; regenerate and review the diff", file=sys.stderr)
            return 1
        return 0
    with open(args.out, "w", encoding="utf-8", newline="\n") as f:
        f.write(out)
    return 0


if __name__ == "__main__":
    sys.exit(main())
