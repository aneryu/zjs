"""Compare executed source lines in a passing and failing run of one debug binary.

python3 tools/diffcover.py src/parser/statements.zig \
    --passing 'zig-out/bin/zjs -e "function f(){return 1}"' \
    --failing 'zig-out/bin/zjs -e "return 1"'

Commands use shell quoting for arguments only. Build with DWARF. GDB places
one-shot breakpoints at line-table addresses in the selected source file.
"""

import argparse
import json
import os
from pathlib import Path
import shlex
import subprocess
import tempfile


def collect(gdb):
    source = Path(os.environ["ZJS_COVER_SOURCE"])
    gdb.execute("set pagination off")
    gdb.execute("starti")
    # Restrict breakpoints to one compilation unit so unrelated engine paths
    # can run at native speed. Resolve addresses after relocation.
    _, locations = gdb.decode_line(str(source) + ":1")
    addresses = {}
    for location in locations or ():
        symtab = location.symtab
        if Path(symtab.fullname()).resolve() == source:
            for entry in symtab.linetable():
                if entry.line > 0:
                    addresses.setdefault(entry.pc, set()).add(entry.line)
    if not addresses:
        raise ValueError(f"no executable DWARF lines for {source}")

    hit = set()

    class LineBreakpoint(gdb.Breakpoint):
        def stop(self):
            hit.update(self.lines)
            self.enabled = False
            return False

    for pc, lines in addresses.items():
        bp = LineBreakpoint(f"*{pc:#x}", internal=True)
        bp.lines = lines
    status = []
    gdb.events.exited.connect(lambda event: status.append(getattr(event, "exit_code", None)))
    gdb.execute("continue")
    if len(status) != 1 or status[0] is None:
        raise ValueError("inferior did not reach a normal exit")
    Path(os.environ["ZJS_COVER_RESULT"]).write_text(json.dumps([status[0], sorted(hit)]))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("--passing", required=True)
    parser.add_argument("--failing", required=True)
    parser.add_argument("--failure-status", type=int, default=1,
                        help="expected normal exit code of the failing case (default 1)")
    args = parser.parse_args()
    if not 1 <= args.failure_status <= 255:
        parser.error("failure status must be between 1 and 255")
    commands = [shlex.split(args.passing), shlex.split(args.failing)]
    if not all(commands) or commands[0][0] != commands[1][0]:
        parser.error("both commands must run the same executable")
    profiles = []
    source = args.source.resolve(strict=True)
    with tempfile.TemporaryDirectory() as directory:
        for i, command in enumerate(commands):
            result = Path(directory) / str(i)
            env = dict(os.environ, ZJS_COVER_SOURCE=str(source), ZJS_COVER_RESULT=str(result))
            subprocess.run(["gdb", "-nx", "-q", "-batch", "-x", __file__, "--args", *command],
                           env=env, check=True)
            if not result.exists():
                parser.exit(1, "GDB did not produce a completed profile\n")
            status, lines = json.loads(result.read_text())
            if status != (0 if i == 0 else args.failure_status):
                parser.exit(1, f"unexpected exit status {status} for {command!r}\n")
            profiles.append(set(lines))
    if not any(profiles):
        parser.exit(1, "neither run executed this file\n")
    for name, lines in [("failing only", profiles[1] - profiles[0]),
                        ("passing only", profiles[0] - profiles[1])]:
        print(f"{name} ({len(lines)} lines)")
        for line in sorted(lines):
            print(f"{source}:{line}")


if __name__ == "__main__":
    try:
        import gdb
    except ModuleNotFoundError:
        main()
    else:
        collect(gdb)
