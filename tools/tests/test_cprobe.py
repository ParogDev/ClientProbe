"""Tests for cprobe.py: the Queue.lua lint (shape, escape shapes, rules) and the results reader.

    python3 -m unittest discover -s tools/tests -v
"""

import json
import os
import subprocess
import sys
import tempfile
import unittest

ADDON = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, ADDON)
import cprobe  # noqa: E402

HEAD = "local _, ns = ...\n"
GOOD = HEAD + """ns.queue = {
	format = 1,
	id = "q-1",
	probes = {
		{ id = "build", label = "Client build", code = [[return GetBuildInfo()]] },
	},
}
"""


def queue(body: str) -> str:
    return HEAD + "ns.queue = {\n\tformat = 1,\n\tid = \"q-1\",\n" + body + "\n}\n"


def lint(text: str):
    return cprobe.lint_text(text)


class ShapeOk(unittest.TestCase):
    def test_minimal_queue_passes(self):
        self.assertEqual(lint(GOOD), ([], []))

    def test_shipped_queue_passes(self):
        with open(os.path.join(ADDON, "Queue.lua"), "rb") as f:
            self.assertEqual(lint(f.read().decode("latin-1"))[0], [])

    def test_comments_semicolons_and_long_strings_pass(self):
        text = (
            "-- a comment\n--[==[ a long\ncomment ]==]\nlocal _, ns = ...;\nns.queue = {\n"
            '\tformat = 1; id = "q-1", ["note"] = \'one line\',\n'
            '\tprobes = { { id = "a", label = "A", code = [=[return t[x[1]] ]=] } },\n};\n'
        )
        self.assertEqual(lint(text)[0], [])

    def test_crlf_and_latin1_digits(self):
        self.assertEqual(lint(GOOD.replace("\n", "\r\n"))[0], [])
        self.assertEqual(lint(queue('\tnote = "a\\\r\nb",\n\tprobes = {},'))[0], ["note must be one line of at most 200 characters"])
        self.assertIn("unexpected character", lint(queue("\t\xb2 = 1,\n\tprobes = {},"))[0][0])
        self.assertIn("not Lua 5.1", lint(queue('\tnote = "\\\xb2",\n\tprobes = {},'))[0][0])

    def test_negative_number_and_bom_pass(self):
        errors, _ = lint("\xef\xbb\xbf" + queue("\tdelay = -0,\n\tprobes = {},"))
        self.assertEqual(errors, [])


class EscapeShapes(unittest.TestCase):
    """Lua outside the table literal runs with the addon's rights: each shape must fail with a named line."""

    def assertRefused(self, text, needle):
        errors, _ = lint(text)
        self.assertTrue(errors, "lint passed")
        self.assertIn(needle, errors[0])

    def test_code_before_the_header(self):
        self.assertRefused('print("x")\n' + GOOD, "line 1")

    def test_code_between_header_and_assignment(self):
        self.assertRefused(HEAD + 'print("x")\n' + GOOD[len(HEAD) :], "ns.queue")

    def test_code_after_the_table(self):
        self.assertRefused(GOOD + 'print("x")\n', "after the table")

    def test_second_assignment(self):
        self.assertRefused(GOOD + "ns.queue = {}\n", "after the table")

    def test_second_assignment_to_other_field(self):
        self.assertRefused(GOOD + "ns.Sandbox = nil\n", "after the table")

    def test_function_call_inside_the_literal(self):
        self.assertRefused(queue('\tprobes = { os.exit() },'), "not a literal")

    def test_call_as_field_value(self):
        self.assertRefused(queue('\tnote = tostring(1),\n\tprobes = {},'), "not a literal")

    def test_function_definition_inside_the_literal(self):
        self.assertRefused(queue("\tprobes = { function() end },"), "not a literal")

    def test_global_read_inside_the_literal(self):
        self.assertRefused(queue("\tnote = SomeGlobal,\n\tprobes = {},"), "not a literal")

    def test_concatenation_inside_the_literal(self):
        self.assertRefused(queue('\tnote = "a" .. "b",\n\tprobes = {},'), "no operators")

    def test_parenthesised_value(self):
        self.assertRefused(queue('\tnote = ("a"),\n\tprobes = {},'), "not a literal")

    def test_computed_key(self):
        self.assertRefused(queue("\t[f()] = 1,\n\tprobes = {},"), "[key]")

    def test_long_string_closed_early_by_code(self):
        # out[t[i]] inside [[...]] ends the string at "]]", and what follows would be Lua.
        text = queue('\tprobes = { { id = "a", label = "A", code = [[return out[t[1]] ]] } },')
        self.assertTrue(lint(text)[0])

    def test_nested_long_bracket_refused_like_lua51(self):
        self.assertRefused(queue('\tprobes = { { id = "a", label = "A", code = [[ x = [[ ]] } },'), "[=[")

    def test_assignment_to_other_target(self):
        self.assertRefused(HEAD + "ns.other = {}\n", "ns.queue")

    def test_assignment_of_non_table(self):
        self.assertRefused(HEAD + "ns.queue = setmetatable({}, {})\n", "table literal")

    def test_renamed_namespace(self):
        self.assertRefused("local _, addon = ...\naddon.queue = {}\n", "local _, ns = ...")

    def test_duplicate_key(self):
        self.assertRefused(queue('\tid = "q-2",\n\tprobes = {},'), "twice")

    def test_unfinished_table(self):
        self.assertRefused(HEAD + "ns.queue = { format = 1,\n", "ends inside the table")

    def test_hex_escape_is_not_lua51(self):
        self.assertRefused(queue('\tnote = "\\x41",\n\tprobes = {},'), "not Lua 5.1")

    def test_file_over_128_kib(self):
        self.assertRefused(GOOD + "-- " + "x" * 131072 + "\n", "128 KiB")


class Rules(unittest.TestCase):
    def errors(self, body):
        return lint(queue(body))[0]

    def test_missing_format(self):
        errors, _ = lint(HEAD + 'ns.queue = { id = "q", probes = {} }\n')
        self.assertIn("format must be 1", errors[0])

    def test_bad_ids(self):
        self.assertIn("id must be", lint(HEAD + 'ns.queue = { format = 1, id = "a b", probes = {} }')[0][0])
        e = self.errors('\tprobes = { { id = "a", label = "A", code = "" }, { id = "a", label = "B", code = "" } },')
        self.assertIn("used twice", e[0])

    def test_limits(self):
        self.assertIn("note", self.errors('\tnote = "' + "n" * 201 + '",\n\tprobes = {},')[0])
        self.assertIn("note", self.errors('\tnote = "a\\nb",\n\tprobes = {},')[0])
        self.assertIn("delay", self.errors("\tdelay = 31,\n\tprobes = {},")[0])
        self.assertIn("label", self.errors('\tprobes = { { id = "a", label = "' + "l" * 81 + '", code = "" } },')[0])
        big = "x" * 8193
        self.assertIn("8192", self.errors('\tprobes = { { id = "a", label = "A", code = "' + big + '" } },')[0])
        many = ", ".join('{ id = "p%d", label = "L", code = "" }' % i for i in range(51))
        self.assertIn("the most is 50", self.errors("\tprobes = { " + many + " },")[0])
        acts = ", ".join('{ action = "reload" }' for _ in range(6))
        self.assertIn("actions", self.errors("\tprobes = {},\n\tactions = { " + acts + " },")[0])

    def test_code_control_bytes(self):
        e = self.errors('\tprobes = { { id = "a", label = "A", code = "return 1\\0" } },')
        self.assertIn("control character", e[0])
        self.assertEqual(self.errors('\tprobes = { { id = "a", label = "A", code = "\\treturn\\n1" } },'), [])

    def test_preload_and_ack(self):
        self.assertIn("positive whole", self.errors("\tpreload = { items = { 0 } },\n\tprobes = {},")[0])
        self.assertIn("ack", self.errors('\tack = { "bad id" },\n\tprobes = {},')[0])

    def test_watch(self):
        self.assertEqual(self.errors("\twatch = { spells = { 12042, 10060 } },\n\tprobes = {},"), [])
        self.assertIn("watch must be", self.errors("\twatch = 1,\n\tprobes = {},")[0])
        self.assertIn("positive whole", self.errors("\twatch = { spells = { 1.5 } },\n\tprobes = {},")[0])
        many = ", ".join(str(i) for i in range(1, 42))
        self.assertIn("the most is 40", self.errors("\twatch = { spells = { " + many + " } },\n\tprobes = {},")[0])

    def test_action_args(self):
        e = self.errors('\tprobes = {},\n\tactions = { { action = "open-panel", args = { { 1 } } } },')
        self.assertIn("args holds only", e[0])

    def test_probes_required(self):
        self.assertIn("probes must be a list", self.errors("")[0])

    def test_unknown_fields_warn(self):
        errors, warnings = lint(queue('\tprobes = { { id = "a", label = "A", code = "", extra = 1 } },\n\tcolour = 1,'))
        self.assertEqual(errors, [])
        self.assertIn("colour", warnings[0])
        self.assertIn("probes[1].extra", warnings[0])


class CodeWarnings(unittest.TestCase):
    def test_blocked_call_and_endless_loop_warn(self):
        w = cprobe.code_warnings('while true do end return C_ChatInfo.SendChatMessage("x"), loadstring("y")')
        text = "\n".join(w)
        self.assertIn("while true", text)
        self.assertIn("C_ChatInfo.SendChatMessage", text)
        self.assertIn("loadstring", text)

    def test_allowed_calls_and_locals_do_not_warn(self):
        code = (
            "local function Count(t) local n = 0 for _ in pairs(t) do n = n + 1 end return n end\n"
            'local out = {} for bag = 0, 4 do out[bag] = C_Container.GetContainerNumFreeSlots(bag) end\n'
            'return GetBuildInfo(), Count(out), string.format("%d", 1), ("x"):rep(2), strsplit(",", "a,b")'
        )
        self.assertEqual(cprobe.code_warnings(code), [])

    def test_unlexable_code_warns(self):
        self.assertIn("does not lex", cprobe.code_warnings('return "open')[0])


SV = """ClientProbeDB = {
	["format"] = 1,
	["selftest"] = { ["queue"] = { ["id"] = "q-2", ["state"] = "done" } },
	["refused"] = nil,
	["runs"] = {
		{
			["queueId"] = "q-1",
			["probes"] = {
				{ ["id"] = "slots", ["values"] = { { [0] = 4, 12, 0 } }, ["status"] = "ok" },
				{ ["id"] = "name", ["values"] = { "\\228\\184\\173", "a\\"b" }, ["status"] = "ok" },
				{ ["id"] = "neg", ["values"] = { -1.5, 1e+300 }, ["status"] = "ok" },
			},
		},
	},
}
"""


class Reader(unittest.TestCase):
    def test_runs_by_queue_id(self):
        code, out = cprobe.read_results(SV)
        self.assertEqual(code, 0)
        self.assertEqual(out["selftestQueue"]["id"], "q-2")
        probes = out["runs"]["q-1"]["probes"]
        self.assertEqual(probes[0]["values"][0], {"0": 4, "1": 12, "2": 0})
        self.assertEqual(probes[1]["values"], ["\u4e2d", 'a"b'])
        self.assertEqual(probes[2]["values"], [-1.5, 1e300])
        json.dumps(out)

    def test_one_run_and_missing_run(self):
        self.assertEqual(cprobe.read_results(SV, "q-1")[1]["queueId"], "q-1")
        code, msg = cprobe.read_results(SV, "q-9")
        self.assertEqual(code, 3)
        self.assertIn("q-1", msg)

    def test_higher_format_stops(self):
        self.assertEqual(cprobe.read_results('ClientProbeDB = { ["format"] = 2 }')[0], 6)

    def test_half_written_file(self):
        self.assertEqual(cprobe.read_results(SV[:-40])[0], 2)

    def test_no_code_executes(self):
        self.assertEqual(cprobe.read_results('ClientProbeDB = { ["x"] = os.exit(1) }')[0], 2)


class CommandLine(unittest.TestCase):
    def run_cli(self, *args):
        return subprocess.run(
            [sys.executable, os.path.join(ADDON, "cprobe.py"), *args], capture_output=True, text=True, encoding="utf-8"
        )

    def test_lint_exit_codes(self):
        with tempfile.TemporaryDirectory() as d:
            good, bad = os.path.join(d, "good.lua"), os.path.join(d, "bad.lua")
            with open(good, "w", encoding="utf-8") as f:
                f.write(GOOD)
            with open(bad, "w", encoding="utf-8") as f:
                f.write(GOOD + 'print("x")\n')
            self.assertEqual(self.run_cli("lint", good).returncode, 0)
            r = self.run_cli("lint", bad)
            self.assertEqual(r.returncode, 1)
            self.assertIn("cprobe:", r.stderr)
            self.assertEqual(self.run_cli("lint", os.path.join(d, "absent.lua")).returncode, 4)

    def test_read_finds_newest_results(self):
        with tempfile.TemporaryDirectory() as d:
            sv = os.path.join(d, "_forever_", "WTF", "Account", "ACC", "SavedVariables")
            os.makedirs(sv)
            with open(os.path.join(sv, "ClientProbe.lua"), "w", encoding="utf-8") as f:
                f.write(SV)
            r = self.run_cli("read", "--wow", d, "--queue", "q-1")
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(json.loads(r.stdout)["queueId"], "q-1")
            self.assertEqual(self.run_cli("read", "--wow", os.path.join(d, "none")).returncode, 4)


if __name__ == "__main__":
    unittest.main()
