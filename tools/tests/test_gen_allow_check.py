"""Tests for gen_allow.py --check against small fake client lists: gone names fail, new candidates only report."""

import os
import shutil
import subprocess
import sys
import tempfile
import unittest

ADDON = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
GEN = os.path.join(ADDON, "tools", "gen_allow.py")

DOC = """local Doc =
{
	Name = "Test",
	Type = "System",
	Functions =
	{
%s
	},
};
APIDocumentation:AddDocumentationTable(Doc);
"""


def api_file(names):
    return "local GlobalAPI = {\n" + "".join(f'\t"{n}",\n' for n in names) + "}\n\nlocal LuaAPI = {\n}\n"


class Check(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.d)
        os.makedirs(os.path.join(self.d, "docs"))
        self.allow = os.path.join(self.d, "Allow.lua")
        self.summary = os.path.join(self.d, "summary.md")

    def run_check(self, client, documented, allow):
        with open(os.path.join(self.d, "GlobalAPI.lua"), "w") as f:
            f.write(api_file(client))
        funcs = "".join(f'\t\t{{ Name = "{n}", Type = "Function" }},\n' for n in documented)
        with open(os.path.join(self.d, "docs", "TestDocumentation.lua"), "w") as f:
            f.write(DOC % funcs)
        with open(self.allow, "w") as f:
            f.write("local _, ns = ...\nns.Allow = {\n" + "".join(f'\t"{n}",\n' for n in allow) + "}\n")
        r = subprocess.run(
            [sys.executable, GEN, "--global-api", os.path.join(self.d, "GlobalAPI.lua"), "--docs",
             os.path.join(self.d, "docs"), "--out", self.allow, "--check", "--summary", self.summary],
            capture_output=True, text=True,
        )  # fmt: skip
        with open(self.summary) as f:
            return r.returncode, f.read()

    def test_new_candidate_is_listed_and_passes(self):
        # The LLM.md example calls GetBuildInfo, UnitHealth, UnitHealthMax, C_Item.GetItemInfo,
        # C_Container.GetContainerNumFreeSlots: they must be in the fake client and on the allowlist.
        base = ["GetBuildInfo", "UnitHealth", "UnitHealthMax", "C_Item.GetItemInfo",
                "C_Container.GetContainerNumFreeSlots"]  # fmt: skip
        code, summary = self.run_check(base + ["GetNewThing"], base + ["GetNewThing"], base)
        self.assertEqual(code, 0, summary)
        self.assertIn("`GetNewThing`", summary)
        self.assertIn("new candidate", summary)

    def test_gone_allowlist_name_fails(self):
        base = ["GetBuildInfo", "UnitHealth", "UnitHealthMax", "C_Item.GetItemInfo",
                "C_Container.GetContainerNumFreeSlots"]  # fmt: skip
        code, summary = self.run_check(base, base, base + ["GetOldThing"])
        self.assertEqual(code, 1)
        self.assertIn("`GetOldThing` is on Data/Allow.lua and gone from the client", summary)

    def test_example_name_gone_fails(self):
        base = ["GetBuildInfo", "UnitHealth", "UnitHealthMax", "C_Item.GetItemInfo"]
        code, summary = self.run_check(base, base, base)
        self.assertEqual(code, 1)
        self.assertIn("`C_Container.GetContainerNumFreeSlots` (example at LLM.md", summary)

    def test_allowlist_name_now_dropped_fails(self):
        base = ["GetBuildInfo", "UnitHealth", "UnitHealthMax", "C_Item.GetItemInfo",
                "C_Container.GetContainerNumFreeSlots"]  # fmt: skip
        code, summary = self.run_check(base + ["GetUndocumented"], base, base + ["GetUndocumented"])
        self.assertEqual(code, 1)
        self.assertIn("`GetUndocumented` is on Data/Allow.lua and the rules now drop it: undocumented", summary)


if __name__ == "__main__":
    unittest.main()
