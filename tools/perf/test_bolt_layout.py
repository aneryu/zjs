import subprocess
import tempfile
import unittest
from pathlib import Path

from bolt_layout import prepare_symbols


class PrepareSymbolsTest(unittest.TestCase):
    def test_zig_local_scopes_and_compiler_fragments(self):
        names = [
            "vm.coldResume",
            "vm.zjs_coldResume",
            "vm.cold__struct_27.withPc",
            "vm.warm__struct_28.invoke",
            "vm.work.cold.1",
        ]
        assembly = ".text\n" + "".join(
            f".local {name}\n.type {name}, %function\n{name}:\n.byte 0\n"
            for name in names
        )
        with tempfile.TemporaryDirectory() as temp:
            source = Path(temp) / "input.o"
            dest = Path(temp) / "output.o"
            subprocess.run(["as", "-o", source], input=assembly, text=True, check=True)
            prepare_symbols(source, dest)
            symbols = subprocess.check_output(["nm", "--defined-only", dest], text=True)
        self.assertCountEqual(
            [name for name in (line.split()[-1] for line in symbols.splitlines()) if name.startswith("vm.")],
            [
                "vm.zjs_coldResume_",
                "vm.zjs_coldResume",
                "vm.zjs_cold__struct_27.withPc",
                "vm.zjs_warm__struct_28.invoke",
                "vm.work.cold.1",
            ],
        )
