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
  python tools/gen_allow.py --global-api <GlobalAPI.lua> --docs <dir> [--out Data/Allow.lua]
  python tools/gen_allow.py --global-api <GlobalAPI.lua> --docs <dir> --check [--framexml <FrameXML.lua>]
      [--summary <file.md>]

--check writes nothing to Data/ and compares the client's lists with what the addon relies on (CI runs it on
every PR and weekly). It exits 1 when
  - a name in Data/Allow.lua is gone from the client, or the rules above would now drop it (it became protected,
    lost its docs entry, or Deny.lua now matches it);
  - a client function the addon's own Lua uses (C_*.X, _G.X, a capitalised call, the sandbox's BASE and EXTRAS
    lists) is in neither GlobalAPI.lua nor FrameXML.lua;
  - an example queue in LLM.md or README.md fails cprobe.py's lint, or one of its probes calls a name that is
    not on the allowlist or not in the client.
Names the rules would add are listed as candidates and never fail the check: a person adds them by regenerating
and reviewing the diff. The report goes to stdout and, as Markdown, to --summary (default $GITHUB_STEP_SUMMARY).
"""

from __future__ import annotations

import argparse
import glob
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


def read_global_api(path: str, lua_too: bool = False) -> list[str]:
    text = open(path, encoding="utf-8").read()
    block = text if lua_too else text[: text.index("local LuaAPI")]  # the C API; the Lua library list follows it
    return re.findall(r'^\s*"([^"]+)",', block, re.M)


def read_name_list(path: str) -> set[str]:
    """Every quoted name in a BlizzardInterfaceResources list (FrameXML.lua) or in Data/Allow.lua."""
    return set(re.findall(r'^\s*"([^"]+)",', open(path, encoding="utf-8").read(), re.M))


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


def classify(api: list[str], deny: list[dict], unsafe: dict[str, str], documented: set[str]):
    """(kept names, {name: why dropped}) for every read-verb name; other names are in neither."""
    kept, dropped = [], {}
    for name in sorted(set(api)):
        short = name.rsplit(".", 1)[-1]
        if not READ_VERB.match(short):
            continue
        why = denied_by(name, deny) or unsafe.get(name) or ("unit write" if UNIT_WRITE.match(short) else None)
        if not why and name not in documented and name not in REVIEWED_UNDOCUMENTED:
            why = "undocumented"
        if why:
            dropped[name] = why
        else:
            kept.append(name)
    return kept, dropped


# --- --check: what the addon relies on, against the client's current lists --------------------------------------

ADDON_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, ADDON_DIR)
import cprobe  # noqa: E402  (cprobe.py ships in the addon folder, one level up)


def addon_uses(addon_dir: str) -> dict[str, str]:
    """Client names the addon's own Lua relies on: {name: first file that uses it}. Comments and strings are
    skipped, except the sandbox's BASE and EXTRAS lists, which name what every probe gets."""
    uses: dict[str, str] = {}
    files = sorted(glob.glob(os.path.join(addon_dir, "*.lua")))
    for path in files:
        rel = os.path.basename(path)
        if rel == "Queue.lua":
            continue
        with open(path, "rb") as f:
            toks = cprobe.lex(f.read().decode("latin-1"))
        defined = set()
        for i, t in enumerate(toks):
            if t.kind == "keyword" and t.value in ("local", "function"):
                j = i + 1
                while toks[j].kind == "name" or (toks[j].kind == "symbol" and toks[j].value in (",", ".", ":")):
                    if toks[j].kind == "name":
                        defined.add(toks[j].value)
                    j += 1
        for i, t in enumerate(toks):
            prev = toks[i - 1] if i else None
            if t.kind != "name" or (prev and prev.kind == "symbol" and prev.value in (".", ":")):
                continue
            nxt, nxt2 = toks[i + 1], toks[i + 2] if i + 2 < len(toks) else toks[-1]
            dotted = nxt.kind == "symbol" and nxt.value == "." and nxt2.kind == "name"
            if t.value == "_G" and dotted:
                name = nxt2.value
            elif t.value.startswith("C_") and dotted:
                name = f"{t.value}.{nxt2.value}"
            elif t.value[:1].isupper() and nxt.kind == "symbol" and nxt.value == "(" and t.value not in defined:
                name = t.value
            else:
                continue
            uses.setdefault(name, rel)
    sandbox = os.path.join(addon_dir, "Sandbox.lua")
    for name in sorted(cprobe._lua_list(sandbox, "local BASE =") | cprobe._lua_list(sandbox, "local EXTRAS =")):
        uses.setdefault(name, "Sandbox.lua (BASE / EXTRAS)")
    return uses


_LUA_BLOCK = re.compile(r"```lua\n(.*?)```", re.S)


def example_queues(addon_dir: str) -> list[tuple[str, str]]:
    """(where, text) of every ```lua block that assigns ns.queue in LLM.md and README.md."""
    out = []
    for doc in ("LLM.md", "README.md"):
        path = os.path.join(addon_dir, doc)
        if not os.path.exists(path):
            continue
        text = open(path, encoding="utf-8").read()
        for n, m in enumerate(_LUA_BLOCK.finditer(text), 1):
            if "ns.queue" in m.group(1):
                line = text.count("\n", 0, m.start()) + 2
                out.append((f"{doc} line {line}", m.group(1)))
    return out


def probe_calls(code: str) -> set[str]:
    """Client names a probe's code calls: C_X.Y and capitalised or lowercase globals that are not locals."""
    return set(_calls(code))


def _calls(code: str):
    toks = cprobe.lex(code)
    local = set()
    for i, t in enumerate(toks):
        if t.kind == "keyword" and t.value in ("local", "for", "function"):
            j = i + 1
            while toks[j].kind == "name" or (toks[j].kind == "symbol" and toks[j].value in (",", "(", ".", ":")):
                if toks[j].kind == "name":
                    local.add(toks[j].value)
                j += 1
    for i, t in enumerate(toks):
        prev = toks[i - 1] if i else None
        if t.kind != "name" or t.value in local or (prev and prev.kind == "symbol" and prev.value in (".", ":")):
            continue
        name, j = t.value, i + 1
        if t.value.startswith("C_") and toks[j].value == "." and toks[j + 1].kind == "name":
            name, j = f"{t.value}.{toks[j + 1].value}", j + 2
        if toks[j].kind == "symbol" and toks[j].value == "(" or toks[j].kind == "string":
            yield name


def check(args, kept: list[str], dropped: dict[str, str]) -> int:
    client_c = set(read_global_api(args.global_api))
    client_all = set(read_global_api(args.global_api, lua_too=True))
    if args.framexml:
        client_all |= read_name_list(args.framexml)
    allow = read_name_list(args.out) if os.path.exists(args.out) else set()
    sandbox = os.path.join(ADDON_DIR, "Sandbox.lua")
    base = cprobe._lua_list(sandbox, "local BASE =") | cprobe._lua_list(sandbox, "local EXTRAS =")
    base |= cprobe._lua_list(sandbox, "local LIBRARIES =") | {"print", "getmetatable"}

    failures: list[str] = []
    for name in sorted(allow - client_c):
        failures.append(f"`{name}` is on Data/Allow.lua and gone from the client (GlobalAPI.lua)")
    for name in sorted((allow & client_c) - set(kept)):
        why = dropped.get(name, "no longer a read verb")
        failures.append(f"`{name}` is on Data/Allow.lua and the rules now drop it: {why}")

    uses = addon_uses(ADDON_DIR)
    if args.framexml:  # FrameXML names are only known with --framexml; without it a FrameXML helper would look gone
        for name, where in sorted(uses.items()):
            if name not in client_all:
                failures.append(f"`{name}` ({where}) is in neither GlobalAPI.lua nor FrameXML.lua")

    examples = example_queues(ADDON_DIR)
    for where, text in examples:
        errors, _ = cprobe.lint_text(text)
        if errors:
            failures.append(f"the example queue at {where} fails the lint: {errors[0]}")
            continue
        queue = cprobe.parse_queue_file(text)
        for probe in queue.get("probes").as_list():
            try:
                calls = probe_calls(probe.get("code"))
            except cprobe.LuaError as e:
                failures.append(f"the example at {where}, probe {probe.get('id')}, has code that does not lex: {e}")
                continue
            for name in sorted(calls):
                if name in base:
                    continue
                if name not in client_c:
                    failures.append(f"`{name}` (example at {where}, probe {probe.get('id')}) is gone from the client")
                elif name not in allow:
                    failures.append(f"`{name}` (example at {where}, probe {probe.get('id')}) is not on the allowlist")

    new = sorted(set(kept) - allow)
    lines = [
        "## ClientProbe allowlist check",
        "",
        f"Client: {len(client_c)} C functions. Allowlist: {len(allow)} names. Generator would keep {len(kept)}.",
        f"Addon code uses {len(uses)} client names; {len(examples)} example queue(s) checked.",
        "",
    ]
    if failures:
        lines += ["### Failures", ""] + [f"- {f}" for f in failures] + [""]
    else:
        lines += ["No failures: every name the allowlist, the addon and the examples use is in the client.", ""]
    if new:
        lines += [
            f"### {len(new)} new candidate(s)",
            "",
            "Read verbs the rules would allow that Data/Allow.lua lacks. Nothing is added without a person: run "
            "tools/gen_allow.py without --check and review the diff.",
            "",
        ] + [f"- `{n}`" for n in new] + [""]
    report = "\n".join(lines)
    print(report)
    summary = args.summary or os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with open(summary, "a", encoding="utf-8") as f:
            f.write(report + "\n")
    return 1 if failures else 0


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--global-api", required=True)
    ap.add_argument("--docs", required=True)
    ap.add_argument("--deny", default=os.path.join(ADDON_DIR, "Data", "Deny.lua"))
    ap.add_argument("--out", default=os.path.join(ADDON_DIR, "Data", "Allow.lua"))
    ap.add_argument("--check", action="store_true")
    ap.add_argument("--framexml", help="FrameXML.lua, for the names the addon's own code uses (with --check)")
    ap.add_argument("--summary", help="append the --check report here as Markdown (default $GITHUB_STEP_SUMMARY)")
    args = ap.parse_args()

    deny = read_deny(args.deny)
    unsafe, documented = read_docs(args.docs)
    kept, dropped = classify(read_global_api(args.global_api), deny, unsafe, documented)
    counts: dict[str, int] = {}
    for why in dropped.values():
        counts[why] = counts.get(why, 0) + 1
    summary = ", ".join(f"{k} {v}" for k, v in sorted(counts.items()))
    print(f"gen_allow: {len(kept)} names allowed; dropped: {summary}")
    if args.check:
        return check(args, kept, dropped)
    with open(args.out, "w", encoding="utf-8", newline="\n") as f:
        f.write(render(kept))
    return 0


if __name__ == "__main__":
    sys.exit(main())
