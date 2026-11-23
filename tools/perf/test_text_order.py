import argparse
import json
import tempfile
import unittest
from pathlib import Path

import text_order


class TextOrderTest(unittest.TestCase):
    def test_section_patterns_cover_cold_sections_and_renumbering(self):
        self.assertEqual(text_order.section_patterns("core.gc.sweep"), [".text.core.gc.sweep", ".text.unlikely.core.gc.sweep"])
        # LLD globs quoted patterns too.
        self.assertEqual(
            text_order.section_patterns("hash_map.Custom([]const u8,*T).grow")[0],
            r".text.hash_map.Custom(\[\]const u8,\*T).grow",
        )
        self.assertEqual(text_order.section_patterns('a.@"b c".d?')[0], r".text.a.@?b c?.d\?")
        # Declaration-order numbers change with any edit above them.
        self.assertEqual(text_order.section_patterns("mem.findScalar__func_105")[0], ".text.mem.findScalar__func_*")
        self.assertEqual(text_order.section_patterns("vm.cold__struct_27.withPc")[1], ".text.unlikely.vm.cold__struct_*.withPc")

    def test_widest_share_leads_and_first_touch_breaks_ties(self):
        cli = {
            "symbols": [["cli.main", 8], ["vm.run", 8], ["cli.help", 8]],
            "workloads": ["empty.js", "big.js"],
            "touched": {"empty.js": ["cli.main", "vm.run"], "big.js": ["cli.main", "vm.run", "cli.help"]},
        }
        shell = {
            "symbols": [["shell.main", 8], ["vm.run", 8], ["vm.regexp", 8], ["vm.never", 8]],
            "workloads": ["a", "b", "c", "d"],
            "touched": {"a": ["shell.main", "vm.run"], "b": ["shell.main", "vm.run", "vm.regexp"],
                        "c": ["shell.main", "vm.run"], "d": ["shell.main", "vm.run", "vm.regexp"]},
        }
        # Everything some executable always runs, in start-up order of the
        # first profile and then the second; then by share: half of the
        # shell's and of the CLI's workloads, the CLI's reached first.
        self.assertEqual(
            text_order.ordered_functions([cli, shell]),
            ["cli.main", "vm.run", "shell.main", "cli.help", "vm.regexp"],
        )

    def test_write_replaces_only_the_generated_block(self):
        profile = {
            "symbols": [["vm.run", 8], ["vm.Map([]u8).get", 8], ["vm.cold", 8]],
            "workloads": ["a"],
            "touched": {"a": ["vm.run", "vm.Map([]u8).get"]},
        }
        with tempfile.TemporaryDirectory() as temp:
            layout = Path(temp) / "layout.ld"
            layout.write_text("SECTIONS\n{\n  .island : { KEEP(*(.island)) }\n\n"
                              + text_order.BEGIN + "  stale\n" + text_order.END + "}\n\nINSERT BEFORE .text;\n")
            source = Path(temp) / "profile.json"
            source.write_text(json.dumps(profile))
            text_order.write(argparse.Namespace(profile=[source], layout=layout))
            self.assertEqual(
                layout.read_text(),
                "SECTIONS\n{\n  .island : { KEEP(*(.island)) }\n\n"
                + text_order.BEGIN
                + "  .text.zjs.ordered :\n  {\n"
                + '    *(".text.vm.run" ".text.unlikely.vm.run")\n'
                + '    *(".text.vm.Map(\\[\\]u8).get" ".text.unlikely.vm.Map(\\[\\]u8).get")\n'
                + "  }\n"
                + text_order.END + "}\n\nINSERT BEFORE .text;\n",
            )


if __name__ == "__main__":
    unittest.main()
