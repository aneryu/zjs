import hashlib
import io
import json
import os
from contextlib import redirect_stderr
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from pgo_build import main, separate_handlers, train, use_hfsort, verify_layout, zjs_compile_command


def exec_event(args):
    def quoted(arg):
        return '"' + "".join(f"\\x{b:02x}" for b in os.fsencode(arg)) + '"'

    return f'42 execve({quoted(args[0])}, [{", ".join(map(quoted, args))}], 0xffff /* 15 vars */) = 0\n'


class PgoBuildTest(unittest.TestCase):
    def test_replay_rejects_an_output_aliasing_a_profile_input(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            (work / "images.json").write_text("{}")
            for name in ("blocks.list", "layout.ld", "training.profdata"):
                (work / name).write_text(name)
            output = work / "alias"
            output.symlink_to(work / "layout.ld")
            argv = ["pgo_build", "--output", str(output), "--llvm-bin", tmp, "--layout-profile", tmp]
            error = io.StringIO()
            with (
                patch("sys.argv", argv),
                patch("platform.system", return_value="Linux"),
                patch("platform.machine", return_value="aarch64"),
                redirect_stderr(error),
                self.assertRaises(SystemExit),
            ):
                main()
            self.assertIn("distinct from the build inputs", error.getvalue())
            self.assertEqual(output.read_text(), "layout.ld")

    def test_layout_verifies_text_bytes_and_address_at_each_link(self):
        header = {"Name": {"Name": ".text"}, "Address": 4096, "Offset": 4, "Size": 4}
        sections = json.dumps([{"Sections": [{"Section": header}]}]).encode()
        expected = {"address": 4096, "sha256": hashlib.sha256(b"code").hexdigest()}
        with tempfile.TemporaryDirectory() as tmp, patch("pgo_build.subprocess.check_output", return_value=sections):
            exe = Path(tmp) / "zjs"
            exe.write_bytes(b"headcode")
            verify_layout(exe, Path(tmp), {"before": expected}, "before")
            with self.assertRaisesRegex(RuntimeError, "after .text"):
                verify_layout(exe, Path(tmp), {"after": {**expected, "address": 8192}}, "after")
            exe.write_bytes(b"headedit")
            with self.assertRaisesRegex(RuntimeError, "before .text"):
                verify_layout(exe, Path(tmp), {"before": expected}, "before")
            exe.write_bytes(b"head")
            with self.assertRaisesRegex(RuntimeError, "truncated"):
                verify_layout(exe, Path(tmp), {"before": expected}, "before")

    def test_hfsort_splits_only_handler_definitions(self):
        original = ('define void @head() section ".text.zjs.op_handlers" align 64 {\n'
                    'define void @tail() section ".text.zjs.op_handlers.tail" align 16 {\n'
                    'define void @getter() section ".text.zjs.op_handlers.infrequent" align 16 {\n'
                    'define void @proxy() section ".text.zjs.infrequent" align 16 {\n'
                    'define void @other() section ".text.zjs.op_handlers.extra" {\n'
                    '; section ".text.zjs.op_handlers"\n')
        output = io.StringIO()
        separate_handlers(io.StringIO(original), output)
        self.assertEqual(output.getvalue(), original.replace('handlers" align', 'handlers.u0001" align')
                         .replace('handlers.tail" align', 'handlers.tail.u0002" align')
                         .replace('handlers.infrequent" align', 'handlers.infrequent.u0003" align')
                         .replace('zjs.infrequent" align', 'zjs.infrequent.u0004" align'))
        with self.assertRaisesRegex(RuntimeError, "no opcode handler sections"):
            separate_handlers(io.StringIO("define void @other() {\n"), io.StringIO())

    def test_hfsort_replaces_only_the_opcode_linker_script(self):
        script = '--script "path with space/tail_hot_layout_aarch64.ld"'
        lines = ["--gc-sections", script, "--script host.ld", "-o cli"]
        use_hfsort(lines)
        self.assertEqual(lines, ["--gc-sections", "--call-graph-profile-sort=hfsort", "--script host.ld", "-o cli"])
        for invalid in (["--script host.ld"], [script, script]):
            with self.assertRaisesRegex(RuntimeError, "opcode layout script"):
                use_hfsort(invalid)

    def test_release_command_preserves_paths_and_module_arguments(self):
        expected = ["/tools/z ig", "build-exe", "-Mroot=src/cli/zjs.zig", "--cache-dir",
                    "cache with 'quotes' and 空格", "--name", "zjs", "--listen=-"]
        with tempfile.TemporaryDirectory() as tmp:
            trace = Path(tmp) / "exec.log"
            trace.write_text(exec_event(["zig", "build", "zjs"]) + exec_event(expected))
            self.assertEqual(zjs_compile_command(trace), expected)

    def test_missing_or_ambiguous_release_command_is_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            trace = Path(tmp) / "exec.log"
            for count in (0, 2):
                with self.subTest(count=count):
                    trace.write_text(exec_event(["zig", "build-exe", "--name", "zjs"]) * count)
                    with self.assertRaisesRegex(RuntimeError, f"found {count}"):
                        zjs_compile_command(trace)

    def test_failed_training_script_stops_before_profile_merge(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            with self.assertRaises(subprocess.CalledProcessError):
                train("/bin/false", work / "unused-profdata", [work / "training.js"], work)
            self.assertFalse((work / "training.profdata").exists())
