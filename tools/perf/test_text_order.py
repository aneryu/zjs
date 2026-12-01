import argparse
import json
import tempfile
import unittest
from pathlib import Path

import text_order


class TextOrderTest(unittest.TestCase):
    def test_startup_windows_retain_unseen_selectors_and_reproduce_the_layout(self):
        with tempfile.TemporaryDirectory() as temp:
            directory = Path(temp)
            layout = directory / "input.ld"
            old = '    *(".text.legacy" ".text.unlikely.legacy")\n'
            suffix = '    *(".text.fixed")\n'
            layout.write_text(text_order.BEGIN + "  .text.zjs.ordered :\n  {\n" +
                              old + "  }\n" + text_order.END + suffix)
            link_map = directory / "input.map"
            link_map.write_text(" 1000 1000 2010 4096 .text.zjs.profile\n"
                                " 1000 1000 10 4 obj:(.text.startup)\n"
                                " 2000 2000 10 4 obj:(.text.optional)\n"
                                " 3000 3000 10 4 obj:(.text.fixed)\n")
            files = [directory / "one", directory / "two"]
            files[0].write_text("1000 3000\n0\n1\n2\n")
            files[1].write_text("1000 3000\n0\n")
            args = argparse.Namespace(layout=layout, map=link_map, trace=files,
                                      min_uses=2, window_bytes=4096, merge_previous=4)
            text_order.startup_order(args)
            result = layout.read_text()
            self.assertLess(result.index('".text.startup"'), result.index(".text.zjs.ordered.part1"))
            self.assertLess(result.index('".text.optional"'), result.index(old))
            self.assertEqual(result.count('".text.fixed"'), 1)
            text_order.startup_order(args)
            self.assertEqual(layout.read_text(), result)
            files[1].write_text("1000 3000\n")
            with self.assertRaisesRegex(ValueError, "incomplete trace"):
                text_order.startup_order(args)
            self.assertEqual(layout.read_text(), result)
            for trace, error in [("1000 3000\n0\n3\n", "page outside"),
                                 ("2000 3000\n0\n", "does not cover")]:
                files[1].write_text(trace)
                with self.assertRaisesRegex(ValueError, error):
                    text_order.startup_order(args)
                self.assertEqual(layout.read_text(), result)

    def test_supplemental_traces_preserve_startup_order_and_rank_remaining_sections(self):
        symbols = {0x100: (8, "init"), 0x200: (8, "vm"), 0x300: (8, "replace"), 0x400: (8, "slice")}
        with tempfile.TemporaryDirectory() as tmp:
            def trace(name, addresses):
                path = Path(tmp) / name
                path.write_text("".join(f"Trace 0: tb [0/{pc:x}/0/0]\n" for pc in addresses))
                return path

            startup = [trace("startup", [0x100, 0x200])]
            extra = [trace("string", [0x200, 0x400, 0x300]), trace("uri", [0x300, 0x200])]
            self.assertEqual(text_order.embed_trace_order(startup, [], symbols, "host"), ["init", "vm"])
            self.assertEqual(text_order.embed_trace_order(startup, extra, symbols, "host"),
                             ["init", "vm", "replace", "slice"])
            with self.assertRaisesRegex(ValueError, "contains no engine PCs"):
                text_order.embed_trace_order(startup, [trace("empty", [0x900])], symbols, "host")

    def test_embed_dependencies_use_outer_source_and_exclude_host_startup(self):
        locations = """0x100
/zig/lib/std/mem.zig:11
/app/main.zig:22
0x104
/zig/lib/std/hash_map.zig:38
0x108
/app/build/../src/simple_token.zig:42
0x10c
/zig/lib/std/start.zig:50
0x110
??:0
"""
        self.assertEqual(text_order.embed_source_symbols(locations, Path("/app/src"), Path("/zig/lib/std")),
                         {0x104, 0x108})

    def test_embed_trace_orders_shared_sections_once_and_skips_gaps(self):
        symbols = {0x100: (16, "parser"), 0x200: (12, "handlers"), 0x300: (8, "handlers")}
        pcs = [0x80, 0x180, 0x301, 0x10f, 0x308, 0x208, 0x110, 0x9000]
        trace = [f"Trace 0: 0xabc [0/{pc:x}/0/0]\n" for pc in pcs]
        self.assertEqual(text_order.first_embed_sections(trace, sorted(symbols), symbols),
                         {"handlers": 0, "parser": 1})
        self.assertEqual(text_order.first_embed_sections(trace[:2], sorted(symbols), symbols), {})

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
            tail = ("  .text : { *(.text .text.*) }\n}\nINSERT AFTER .bss;\n"
                    "SECTIONS { .rodata.zjs.tables : { *(.rodata.zjs.unicode) } }\nINSERT AFTER .text;\n")
            layout.write_text("SECTIONS\n{\n  .island : { KEEP(*(.island)) }\n\n"
                              + text_order.BEGIN + "  stale\n" + text_order.END + tail)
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
                + text_order.END + tail,
            )

    def test_window_groups_coexecuted_functions_and_accounts_for_wildcards(self):
        workloads = {"one": ["a", "b", "worker__func_1"], "two": ["a", "b"],
                     "three": ["c", "d"], "four": ["c", "d"]}
        sizes = {"a": 5, "c": 4, "worker__func_1": 1, "worker__func_2": 9, "b": 5, "d": 6}
        selectors = {name: tuple(text_order.section_patterns(name)) for name in sizes}
        profile = {"workloads": list(workloads), "touched": workloads}
        order = text_order.window_order([profile], sizes, selectors, 10)
        self.assertEqual(order, [selectors[name] for name in ["a", "b", "c", "d", "worker__func_1"]])
        # The unseen instantiation fills the window with its observed sibling.
        # Without it the worker fits beside 'a', before the larger singleton.
        profile["touched"] = {"one": ["a", "worker__func_1"], "two": ["a"],
                              "three": ["c"], "four": ["c"]}
        self.assertEqual(text_order.window_order([profile], sizes, selectors, 10),
                         [selectors[name] for name in ["a", "c", "worker__func_1"]])
        del sizes["worker__func_2"]
        self.assertEqual(text_order.window_order([profile], sizes, selectors, 10),
                         [selectors[name] for name in ["a", "worker__func_1", "c"]])

    def test_keep_unobserved_preserves_tail_order_and_is_idempotent(self):
        with tempfile.TemporaryDirectory() as temp:
            layout = Path(temp) / "layout.ld"
            source = Path(temp) / "profile.json"
            names = ["first", "second", "third"]
            profile = {"symbols": [[name, 4] for name in names], "workloads": ["main"],
                       "touched": {"main": names}}
            layout.write_text(text_order.BEGIN + text_order.END)
            args = argparse.Namespace(profile=[source], layout=layout)
            source.write_text(json.dumps(profile))
            text_order.write(args)
            second = '    *(".text.second" ".text.unlikely.second")\n'
            part = ("  }\n  .text.zjs.ordered.part1 (ALIGN(., 16384) + CONSTANT(MAXPAGESIZE)) : "
                    "AT(LOADADDR(.text.zjs.ordered) + (ADDR(.text.zjs.ordered.part1) - ADDR(.text.zjs.ordered)) "
                    "- 1 * CONSTANT(MAXPAGESIZE))\n  {\n")
            first = '    *(".text.first" ".text.unlikely.first")\n'
            aligned_first = "    . = ALIGN(4096);\n" + first
            layout.write_text(layout.read_text().replace(second, part + second).replace(first, aligned_first))
            profile["touched"]["main"] = ["third"]
            source.write_text(json.dumps(profile))
            text_order.write(args, keep_unobserved=True)
            result = layout.read_text()
            self.assertIn(part + second, result)
            self.assertIn(aligned_first, result)
            selectors = [line for line in result.splitlines() if line.startswith("    *(")]
            self.assertEqual(selectors, [f'    *(".text.{name}" ".text.unlikely.{name}")'
                                         for name in ["third", "first", "second"]])
            text_order.write(args, keep_unobserved=True)
            self.assertEqual(layout.read_text(), result)

    def test_profiled_function_in_fixed_suffix_stays_there(self):
        with tempfile.TemporaryDirectory() as temp:
            layout = Path(temp) / "layout.ld"
            source = Path(temp) / "profile.json"
            suffix = '    *(".text.asyncJob" ".text.unlikely.asyncJob")\n'
            source.write_text(json.dumps({"symbols": [["asyncJob", 64], ["helper", 4]],
                                          "workloads": ["module"], "touched": {"module": ["asyncJob", "helper"]},
                                          "aliases": {"helper": ["asyncJob"]}}))
            args = argparse.Namespace(profile=[source], layout=layout)
            for window in [None, 32]:
                layout.write_text(text_order.BEGIN + text_order.END + suffix)
                text_order.write(args, window_bytes=window)
                generated, fixed = layout.read_text().split(text_order.END)
                self.assertIn('".text.helper"', generated)
                self.assertNotIn("asyncJob", generated)
                self.assertEqual(fixed, suffix)

    def test_profiled_dispatch_instantiations_select_their_shared_input(self):
        with tempfile.TemporaryDirectory() as temp:
            layout = Path(temp) / "layout.ld"
            source = Path(temp) / "profile.json"
            selector = '    *(".text.zjs.dispatch.opBinary" ".text.unlikely.zjs.dispatch.opBinary")\n'
            layout.write_text(text_order.BEGIN + selector + text_order.END)
            names = ["exec.tailcall_dispatch.opBinary__struct_1.handler",
                     "exec.tailcall_dispatch.opBinary__struct_2.handler",
                     "exec.tailcall_dispatch.op_drop"]
            source.write_text(json.dumps({"symbols": [[name, 8] for name in names],
                                          "workloads": ["script"], "touched": {"script": names}}))
            text_order.write(argparse.Namespace(profile=[source], layout=layout))
            result = layout.read_text()
            self.assertEqual(result.count(selector), 1)
            self.assertNotIn("__struct_", result)
            self.assertIn('".text.exec.tailcall_dispatch.op_drop"', result)
            layout.write_text(text_order.BEGIN + text_order.END)
            text_order.write(argparse.Namespace(profile=[source], layout=layout))
            fresh = layout.read_text()
            self.assertIn('".text.exec.tailcall_dispatch.opBinary__struct_*.handler"', fresh)
            self.assertEqual(fresh.count('".text.zjs.dispatch.opBinary"'), 1)
            text_order.write(argparse.Namespace(profile=[source], layout=layout), keep_unobserved=True)
            self.assertEqual(layout.read_text(), fresh)


if __name__ == "__main__":
    unittest.main()
