"""Train and lay out the AArch64 Linux zjs-bolt-input executable with LLVM BOLT."""

import argparse
import os
import re
import subprocess
import tempfile
from pathlib import Path


def prepare_symbols(source, dest):
    # BOLT 19 treats Zig local names containing ".cold" or ".warm" as
    # compiler-generated fragments and looks for a nonexistent parent.
    output = subprocess.check_output(["nm", "--defined-only", source], text=True)
    occupied = set()
    local_text = set()
    for line in output.splitlines():
        parts = line.split(None, 2)
        if len(parts) == 3:
            _, kind, name = parts
            occupied.add(name)
            if kind == "t":
                local_text.add(name)
    renames = []
    for name in sorted(local_text):
        new = re.sub(r"\.(cold|warm)(?=[A-Z]|__struct_\d+\.)", r".zjs_\1", name)
        if name == new:
            continue
        while new in occupied:
            new += "_"
        occupied.add(new)
        renames.extend(["--redefine-sym", f"{name}={new}"])
    subprocess.run(["objcopy", *renames, source, dest], check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--input", required=True, type=Path, help="zjs-bolt-input with retained relocations")
    parser.add_argument("--output", required=True, type=Path, help="optimized CLI")
    parser.add_argument("--llvm-bin", type=Path, help="directory containing llvm-bolt and merge-fdata")
    parser.add_argument("scripts", nargs="+", type=Path, help="standalone classic JavaScript training workloads")
    args = parser.parse_args()
    if args.input.resolve() == args.output.resolve():
        parser.error("--input and --output must be different files")
    bolt = args.llvm_bin / "llvm-bolt" if args.llvm_bin else "llvm-bolt"
    merge = args.llvm_bin / "merge-fdata" if args.llvm_bin else "merge-fdata"
    with tempfile.TemporaryDirectory(dir=args.output.parent, prefix=".zjs-bolt-") as tmp:
        work = Path(tmp).resolve()
        source = work / "input"
        instrumented = work / "instrumented"
        profile = work / "training.fdata"
        result = work / "optimized"
        prepare_symbols(args.input, source)
        # The input is a compiler-produced executable with retained relocations.
        # Strict mode lets BOLT recognize dispatch jumps in functions without
        # internal code references as tail calls during both passes.
        subprocess.run([
            bolt, source, "--strict", "--instrument", f"--instrumentation-file={work}/counts",
            "--instrumentation-file-append-pid", "-o", instrumented,
        ], check=True)
        for script in args.scripts:
            subprocess.run([instrumented, "-s", script], check=True)
        counts = sorted(work.glob("counts.*.fdata"))
        if len(counts) != len(args.scripts) or any(p.stat().st_size == 0 for p in counts):
            raise RuntimeError("expected one nonempty BOLT profile per training process")
        with profile.open("wb") as output:
            subprocess.run([merge, *counts], stdout=output, check=True)
        subprocess.run([
            bolt, source, "--strict", f"--data={profile}", "--reorder-blocks=ext-tsp",
            "--reorder-functions=cdsort", "--split-functions", "--split-all-cold",
            "-o", result,
        ], check=True)
        os.replace(result, args.output)


if __name__ == "__main__":
    main()
