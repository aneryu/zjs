"""Build a native Linux AArch64 zjs CLI with profile-guided LLVM optimization."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shlex
import shutil
import subprocess
import tarfile
import tempfile


ROOT = Path(__file__).resolve().parents[2]


def zjs_compile_command(trace):
    commands = []
    with trace.open() as log:
        for line in log:
            argv = re.search(r'execve\("[^"]*", \[(.*?)\],', line)
            if not argv:
                continue
            args = [os.fsdecode(bytes.fromhex(word.replace(r"\x", "")))
                    for word in re.findall(r'"([^"]*)"', argv[1])]
            if args[1:2] == ["build-exe"] and "--name" in args and args[args.index("--name") + 1] == "zjs":
                commands.append(args)
    if len(commands) != 1:
        raise RuntimeError(f"expected one zjs compiler invocation, found {len(commands)}")
    return commands[0]


def capture_release(work, *, scalar_arguments_length=False):
    # Zig's verbose output joins arguments with spaces. Capture the actual
    # compiler argv so module paths, cache paths and build options survive.
    trace = work / "exec.log"
    scalar_option = ["-Dzjs_scalar_arguments_length=true"] if scalar_arguments_length else []
    subprocess.run([
        "strace", "-f", "-qq", "--seccomp-bpf", "-s", "131072", "-xx", "-e", "trace=execve",
        "-o", trace, "zig", "build", "zjs", "-Doptimize=ReleaseFast",
        "-Dzjs_compiler_layout=short", *scalar_option, "--cache-dir", work / "cache",
        "-p", work / "baseline",
    ], cwd=ROOT, check=True)
    args = zjs_compile_command(trace)
    args.remove("--listen=-")
    args[args.index("--cache-dir") + 1] = str(work / "ir-cache")
    raw = work / "input.bc"
    archive = work / "link.tar"
    subprocess.run([*args, f"--verbose-llvm-bc={raw}", f"-femit-bin={work}/input-zjs"],
                   cwd=ROOT, env={**os.environ, "LLD_REPRODUCE": str(archive)}, check=True)
    with tarfile.open(archive) as tar:
        objects = [m for m in tar.getmembers() if Path(m.name).name == "zjs_zcu.o" and m.isfile()]
        if len(objects) != 1:
            raise RuntimeError("missing zjs compile unit in the linker reproduction")
        tar.extractall(work, filter="data")
    return args[0], raw, work / objects[0].name


def target_options(ir):
    cpu = triple = None
    with ir.open() as source:
        for line in source:
            if line.startswith("target triple = "):
                triple = line.split('"')[1]
            if line.startswith("attributes ") and (match := re.search(r'"target-cpu"="([^"]+)"', line)):
                cpu = match[1]
                if triple:
                    break
    if not cpu or not triple or not triple.startswith("aarch64-"):
        raise RuntimeError(f"unexpected release target: {triple}, CPU {cpu}")
    return ["-triple", triple, "-target-cpu", cpu]


def separate_handlers(source, output):
    section = re.compile(r' section "(\.text\.zjs\.(?:op_handlers(?:\.(?:tail|infrequent))?|infrequent))"')
    count = 0
    for line in source:
        if line.startswith("define ") and (match := section.search(line)):
            # Give each explicitly placed handler its own ELF input section.
            # Keep the calling convention, symbol, and required alignment.
            count += 1
            end = match.end(1)
            line = line[:end] + f".u{count:04d}" + line[end:]
        output.write(line)
    if not count:
        raise RuntimeError("no opcode handler sections in the release module")


def use_hfsort(lines):
    layout = []
    for i, line in enumerate(lines):
        if line.startswith("--script "):
            args = shlex.split(line)
            if len(args) == 2 and Path(args[1]).name == "tail_hot_layout_aarch64.ld":
                layout.append(i)
    if len(layout) != 1:
        raise RuntimeError("expected the AArch64 opcode layout script in the release linker response")
    lines[layout[0]] = "--call-graph-profile-sort=hfsort"


def link(zig, directory, instrument, *, hfsort=False, layout_script=None):
    lines = (directory / "response.txt").read_text().splitlines()
    # LLD spells the original -L/ as an empty relative path in --chroot mode.
    lines = ["-L ." if line == "-L " else line for line in lines]
    output = directory / "trained-zjs"
    output_args = [i for i, line in enumerate(lines) if line.startswith("-o ")]
    if len(output_args) != 1:
        raise RuntimeError("expected a single output in the release linker response")
    lines[output_args[0]] = f"-o {output.name}"
    if instrument:
        pos = lines.index("--as-needed")
        lines[pos:pos] = ["-u __llvm_profile_runtime", "training-rt.a"]
    if hfsort:
        use_hfsort(lines)
    if layout_script is not None:
        shutil.copyfile(layout_script, directory / "cache-layout.ld")
        lines.append("--script cache-layout.ld")
    response = directory / "local.rsp"
    response.write_text("\n".join(lines) + "\n")
    subprocess.run([zig, "ld.lld", "@" + response.name], cwd=directory, check=True)
    return output


def text_identity(exe, llvm):
    headers = json.loads(subprocess.check_output(
        [llvm / "llvm-readobj", "--sections", "--elf-output-style=JSON", exe],
    ))[0]["Sections"]
    section, = (s["Section"] for s in headers if s["Section"]["Name"]["Name"] == ".text")
    with exe.open("rb") as image:
        image.seek(section["Offset"])
        code = image.read(section["Size"])
    if not code or len(code) != section["Size"]:
        raise RuntimeError(f"missing or truncated .text in {exe}")
    return {"address": section["Address"], "sha256": hashlib.sha256(code).hexdigest()}


def verify_layout(exe, llvm, manifest, stage):
    if text_identity(exe, llvm) != manifest.get(stage):
        raise RuntimeError(f"{stage} .text differs from the measured layout profile")


def train(exe, profdata, scripts, work):
    inputs = []
    for i, script in enumerate(scripts):
        raw = work / f"input-{i}.profraw"
        subprocess.run([exe, "-s", script], env={**os.environ, "LLVM_PROFILE_FILE": str(raw)}, check=True)
        summary = subprocess.check_output([profdata, "show", "--detailed-summary", raw], text=True)
        count = re.search(r"^Total count: (\d+)$", summary, re.MULTILINE)
        if not count or int(count[1]) == 0:
            raise RuntimeError(f"empty execution profile for {script}")
        inputs.append((int(count[1]), raw))
    # Give short inputs comparable influence over the shared runtime paths.
    largest = max(count for count, _ in inputs)
    merged = work / "training.profdata"
    weights = [f"-weighted-input={max(1, round(largest / count))},{path}" for count, path in inputs]
    subprocess.run([profdata, "merge", "-o", merged, *weights], check=True)
    return merged


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--scalar-arguments-length", action="store_true",
                        help="compile private strict arguments.length reads to the actual arity")
    parser.add_argument("--llvm-bin", required=True, type=Path, help="matching LLVM tools directory")
    parser.add_argument("--profile-runtime", type=Path, help="AArch64 compiler-rt profile archive for training")
    parser.add_argument("--layout-profile", type=Path, help="replay a measured HFSort basic-block and cache-line layout directory")
    parser.add_argument("--hfsort", action="store_true",
                        help="order individual opcode handlers and runtime functions using the trained call graph")
    value_storage = {
        "default": [],
        "static48": ["-mllvm", "-vp-counters-per-site=48"],
        "dynamic": ["-mllvm", "-vp-static-alloc=false"],
    }
    parser.add_argument("--value-profile-storage", choices=value_storage, default="default",
                        help="indirect-call counters during training: compiler default, enlarged static pool, or on demand")
    parser.add_argument("scripts", nargs="*", type=Path, help="standalone classic JS inputs (default: bundled workloads)")
    args = parser.parse_args()
    if platform.system() != "Linux" or platform.machine() != "aarch64":
        parser.error("this build targets native Linux AArch64")
    output = args.output.absolute()
    layout = args.layout_profile.resolve(strict=True) if args.layout_profile else None
    llvm = args.llvm_bin.resolve(strict=True)
    inputs = []
    if args.profile_runtime:
        inputs.append(args.profile_runtime.resolve())
    if layout:
        if args.scripts or args.value_profile_storage != "default":
            parser.error("--layout-profile reuses training.profdata and cannot accept training scripts or counter storage")
        manifest = json.loads((layout / "images.json").read_text())
        inputs.extend((layout / name).resolve(strict=True) for name in
                      ("training.profdata", "blocks.list", "layout.ld", "images.json"))
    else:
        if not args.profile_runtime:
            parser.error("--profile-runtime is required for training")
        runtime = args.profile_runtime.resolve(strict=True)
        bundled = Path(__file__).with_name("pgo_inputs")
        scripts = [script.resolve(strict=True) for script in
                   (args.scripts or [bundled / "records.js", bundled / "index.js"])]
        inputs.extend(scripts)
    if output.resolve() in inputs:
        parser.error("the output must be distinct from the build inputs")
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".zjs-pgo-", dir=output.parent) as tmp:
        work = Path(tmp)
        zig, raw, obj = capture_release(work, scalar_arguments_length=args.scalar_arguments_length)
        linker_dir = work / "link"
        ir = work / "input.ll"
        subprocess.run([llvm / "llvm-dis", raw, "-o", ir], check=True)
        cc = [zig, "clang", "-cc1", *target_options(ir), "-O3", "-emit-obj"]
        profile_input = raw
        hfsort = args.hfsort or layout is not None
        if hfsort:
            profile_input = work / "handlers.ll"
            with ir.open() as source, profile_input.open("w") as output_ir:
                separate_handlers(source, output_ir)
        ir.unlink()
        if layout:
            profile = layout / "training.profdata"
        else:
            shutil.copyfile(runtime, linker_dir / "training-rt.a")
            subprocess.run([*cc, "-fprofile-instrument=llvm", *value_storage[args.value_profile_storage],
                            "-x", "ir", raw, "-o", obj], check=True)
            instrumented = link(zig, linker_dir, True)
            profile = train(instrumented, llvm / "llvm-profdata", scripts, work)
        tuning = ["-disable-icp", "-inline-threshold=75", "-hot-callsite-threshold=100",
                  "-locally-hot-callsite-threshold=75", "-inline-enable-cost-benefit-analysis=false"]
        flags = [arg for option in tuning for arg in ("-mllvm", option)]
        sections = ["-ffunction-sections"] if hfsort else []
        if layout:
            sections.extend(["-funique-basic-block-section-names", f"-fbasic-block-sections=list={layout / 'blocks.list'}"])
        subprocess.run([*cc, *sections, "-fprofile-instrument-use=llvm", f"-fprofile-instrument-use-path={profile}",
                        *flags, "-x", "ir", profile_input, "-o", obj], check=True)
        result = link(zig, linker_dir, False, hfsort=hfsort)
        if layout:
            verify_layout(result, llvm, manifest, "before")
            result = link(zig, linker_dir, False, hfsort=True, layout_script=layout / "layout.ld")
            verify_layout(result, llvm, manifest, "after")
        result.replace(output)


if __name__ == "__main__":
    main()
