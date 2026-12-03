# GUIDE.md — Project Development Guide

Engineering rules and command reference for the Zig JavaScript / TypeScript
engine. Read the sections relevant to the change.

[AGENTS.md](AGENTS.md) defines task execution; [verification-policy](docs/verification-policy.md)
defines verification obligations. ECMA-262 governs JavaScript semantics;
QuickJS comparisons inform diagnosis and performance, not implementation form.

## Part A. Zig Engineering Rules

### A.0 Core Principles

1. Internal code must be Zig-style, not "C with syntax sugar".
2. Ownership must be explicit: whoever allocates, releases.
3. Errors must be explicit: error sets, not implicit error codes.
4. Pointers must converge: prefer slices internally.
5. C ABI exists only at boundary layers.

### A.1 Types

- Prefer slices internally (`[]const u8`, `[]T`); convert C pointer+len at
  the boundary. Default string parameters to `[]const u8`.
- Nullable is `?*T`; non-null is `*T` / `*const T`. C strings are
  `[:0]const u8` / `[*:0]const u8`.
- Internal structs are plain `struct`. `extern struct` is C ABI only.
  `packed struct` is only for required bit layout.
- Do not retain `[*c]T` or propagate `void*` / `anyopaque` internally.

### A.2 Memory

- Allocating functions take `allocator: std.mem.Allocator`. No hidden or
  global allocator in library code.
- `[]u8` is owned (caller frees with the same allocator). `[]const u8` is
  usually a borrowed view. `*T` / `?*T` lifetime must be documented.
- Document ownership on every allocating or borrow-returning function.
- Bind `errdefer` / `defer` immediately after allocation. Free with the
  same allocator. Never return stack memory. Never disguise arena values as
  long-lived owned objects.
- Library code: caller-injected allocator. CLI / short-lived flows: arena.
  Tests: `std.testing.allocator`.

### A.3 Errors

- Internal code returns `error{...}!T`, not C error codes or out-params.
- Avoid `anyerror`. Do not use `catch unreachable` without proven safety.
- C error codes exist only at the ABI boundary; they do not flow back into
  Zig.

### A.4 C Interop

- Contain `extern` / `export`, C pointer types, errno-style codes, and
  `anyopaque` in a small boundary layer. Convert all boundary input to Zig
  types immediately.
- `translate-c` is for headers, bootstrap, and ABI understanding only;
  never ship raw output as business code.
- Macro order: constants → `fn` / `inline fn` → comptime / generics →
  manual rewrite.
- Document API mappings and ABI assumptions where boundary code relies on them.

### A.5 Zig 0.17.1

- Pin **Zig 0.17.1**. Do not copy old blogs or master-doc patterns.
- Use `std.Io` I/O (`main(init: std.process.Init)`). Do not copy
  old `std.io.getStdOut()` or old managed-container examples.
- `@cImport` no longer exists; C headers go through translate-c in
  `build.zig`.
- `@bitCast` reinterprets logical bits and rejects `extern` structs and
  unions. Read their memory as another type with `core.reinterpret` (or a
  `@ptrCast` of the address on a hot path).
- `@hasDecl` sees public declarations only. A capability a generic probes
  for (`gc_kind_tag`, visitor methods, `gc_visit_policy`) must be `pub`, or
  the probe silently answers false.
- Plain `struct` field order is the compiler's and changes between
  releases; `std.ArrayList` carries a lock word in safety-checked builds.
  Pin an offset only where the layout is a contract, and use `extern struct`
  when it is.

### A.6 Build System

- `build.zig` owns target / optimize, modules, remaining C, flags,
  `translate-c`, and test / install steps.
- Keep build changes with the module they affect and test the owning target.

### A.7 Style

- Functions `camelCase`, types `TitleCase`, variables `snake_case`.
  4-space indent. Run `zig fmt` on changed Zig files.
- Default bindings to `const`; use `var` when mutation is required.
- Documented exemptions from the naming rule (mirror names beat local style):
  - Opcode dispatch handlers named `op_<opcode>` mirror the `bytecode.op`
    table, which itself mirrors upstream QuickJS `OP_*`; keep the literal
    spelling so all three stay grep-linked.
  - Ported C code (`src/libs/number_format.zig` dtoa/libbf) and `export fn`
    C-ABI symbols keep their upstream names.
  - Constants that mirror JavaScript identifiers (the predefined atom table,
    enum tags like `Atomics.compareExchange`) keep the JavaScript spelling.
  - Struct fields that store function pointers follow the function rule
    (`camelCase`), so a vtable field and its wrapper function share one name
    (e.g. `HostScheduler.traceRoots`).
- Ownership suffixes (`*Owned` / `*Borrowed`) are annotations for
  counter-intuitive cases only; most functions follow the A.2 ownership
  rules without a suffix, so the **absence** of a suffix carries no
  ownership information.
- No unmarked helper duplication. When a helper must be re-implemented in
  another layer (e.g. layering forbids the import), the copy carries a
  `// mirror of <owner>, keep in sync` comment; otherwise reuse or forward
  to the single owner.
- Sort with `std.sort.heap` unless stability is observable. Use
  `std.mem.sort` only when distinguishable equal elements must retain order;
  document that requirement at the call site.
- Small modules; ABI and business logic do not share a large file.
  Lifetime clarity beats short code.
- Discard unused values with `_ = ...`. Never silently discard errors or
  allocations.

### A.8 Safety Rules (Hard)

**Forbidden.** Stack escapes; implicit error-path leaks; internal `[*c]T`;
unjustified `catch unreachable`; borrowed data disguised as owned; mixed
allocators; version-unverified copy-paste.

**Special care.** Pointer lifetimes; sentinels; ABI alignment; C/Zig
integer widths; mutable shared buffers under concurrency.

**Runtime thread ownership.** A `JSRuntime` is initialized, mutated, collected,
and destroyed on one owner thread. Context construction/publication/release,
class definition growth/unregistration, context-list and prototype-slot
mutation, and GC commits all follow that token. Checked
host boundaries reject a foreign caller with `error.WrongRuntimeThread` before
allocation or mutation; infallible internal teardown paths assert the same
precondition. Host entry points that cannot fail panic off the owner thread
in every build mode; engine primitives that are also hot internal paths
(`internAtom`, `symbolValue`) check only in safety-checked builds. Same-thread callback reentry is supported and must use the normal
generation/reconciliation rules—thread ownership is not a non-reentrancy
guard. No broad Runtime structural lock substitutes for this contract.

Class IDs are allocated per Runtime (its `ClassTable`), so they need no
cross-thread synchronization. A foreign `Atomics.waitAsync` notifier or test262 broadcast may
only publish a mutex-protected, no-allocation completion signal. Promise/Realm
mutation, settlement, cleanup, GC, and JavaScript callbacks run later on the
Runtime owner thread, with no waiter/structural mutex held. test262
workers and agents therefore create, use, and destroy their own Runtime inside
the worker thread.

## Part B. Validation And Tracking Workflow

### B.1 What To Record

Keep the reproducer, source/configuration identity, command exit status,
relevant output, and unresolved findings with the owning change, issue, or PR.
Record interrupted runs explicitly. Historical results do not validate the
current tree; typo-only fixes need no separate evidence ledger.

### B.2 Durable Decisions

Update the relevant contract when changing object/finalizer or GC rules,
module semantics, public APIs/CLI, or runner behavior. Explain deliberate
QuickJS divergences against the spec. Temporary investigation notes belong
with the task, not in a new project-wide status file.

### B.3 Status Vocabulary

| Status | Meaning |
| --- | --- |
| `open` | Work or failure not yet understood |
| `investigating` | Reproduction or diagnosis underway |
| `in_progress` | Implementation started |
| `blocked` | Named dependency or decision prevents progress |
| `validated` | Relevant regression and command evidence recorded |
| `parked` | Deferred for a named reason |
| `superseded` | Replaced by a newer task, decision, or implementation |
| `out_of_scope` | Outside the agreed task or product boundary |

These describe implementation progress. For ticket triage, use `needs-triage`,
`needs-info`, `ready-for-agent`, `ready-for-human`, or `wontfix` separately.

### B.4 Classification Vocabulary

Use an existing label when it fits; a reference difference alone is not proof
of a spec violation.

| Label | Meaning |
| --- | --- |
| `semantic_gap` | Behavior violates the applicable language specification |
| `quickjs_parity_gap` | Difference from pinned QuickJS requiring classification |
| `object_model_gap` | Incorrect object, class, payload, exotic, or property behavior |
| `cycle_gc_gap` | Incomplete tracing, cycle collection, finalization, or weak edges |
| `module_semantics_gap` | Incorrect parse, link, resolve, namespace, or evaluation behavior |
| `parser_gap` | Incorrect lexer/parser acceptance |
| `emitter_gap` | Incorrect bytecode or metadata after parsing |
| `opcode_gap` | Missing or incorrect VM operation |
| `builtin_gap` | Builtin behavior or descriptors violate the spec |
| `lifetime_bug` | Rooting, use-after-free, leak, or double-free |
| `runner_bug` | Incorrect runner, smoke, comparison, or CLI tooling |
| `docs_tracking_gap` | Missing or incorrect documentation/evidence |
| `interrupted_validation` | Incomplete command; no passing verdict |

### B.5 Workflow

Follow [AGENTS.md](AGENTS.md): reproduce, identify the owner, fix the mechanism,
add focused coverage, validate, and report the result. For JavaScript semantics,
compare the focused probe with pinned QuickJS and resolve disagreements against
ECMA-262. TypeScript behavior follows the supported scope in
[LIMITATIONS.md](LIMITATIONS.md) and the parser contract.

### B.6 Validation Tiers

[Verification policy](docs/verification-policy.md) determines which checks are
required. This section explains the instruments; it adds no gates.

**Inner loop.** Default builds use Debug:

```sh
zig build check
mise run test-fast -- 'test-name substring'
zig build test-fast -Dtest-filter='test-name substring'
```

`test-fast` uses the unified test root and compile-time `--test-filter`. The
substring is the `-Dtest-filter` option: arguments after `--` reach a run
step only when it executes, too late to select what is compiled.
The unified root file-imports every non-CLI `src/` file that contains a column-0 `test "`, and `--test-filter` selects among those tests.
Missing, empty, or unmatched filters fail. Use fully qualified substrings
such as `tests.exec.` or `src.compiler.tests.`; titles containing `:` are
unreliable filters. Changing the filter requires a new compile. Do not add
separate subsystem compile roots. `zig build test -Dtest-filter=<substring>`
is another filtered diagnostic selection.

For a CLI reproducer, build with `zig build zjs`. For a test262 reproducer,
build its separate runner first, then select the relevant directory (`-d`)
or file (`-f`); an old executable under `zig-out/bin` is not fresh evidence:

```sh
zig build run-test262
./zig-out/bin/run-test262 -c test262.conf -d test262/test/built-ins/RegExp
```

**Targeted diagnostics.**

For a deterministic TDZ-elision regression, build a Debug CLI and run
`python3 tools/tdz_bisect.py -- ./reproduce`. Forward the engine's stderr.
The reproducer must return 1 only for the observed failure, 0 for success,
and another code for setup errors. The tool checks both controls and prints
the minimal set's source locations, pre-rewrite offsets and replay selector.

To compare source-line coverage of two cases, run
`python3 tools/diffcover.py src/parser/statements.zig --passing 'zig-out/bin/zjs pass.js' --failing 'zig-out/bin/zjs fail.js'`.
Use the same executable with DWARF and matching sources. The tool uses GDB
with Python support and reports lines unique to each execution. Optimized
code can map a machine address to several lines. For test262, supply the
runner with `-t 1 -f <case>` in each command and check its test counts.

For Debug RegExp measurements, run the same workload with
`ZJS_REGEXP_SURVEY=baseline` and `ZJS_REGEXP_SURVEY=candidate`. Each
`[regexp-survey]` line describes one execution entering the matcher:
`eligible` records whether it reached a qualifying greedy class loop,
and `frames` counts all backtrack frames pushed during that execution.
Both modes classify the same loops. Baseline runs their original executor.

**Per-change close-out.** After implementation stabilizes:

```sh
zig build test
git diff --check
```

`test` runs the engine suite (`test_root.zig`) and CLI tests
(`src/cli/tests.zig`). Full tests strip DWARF by default; use
`-Dtest-strip=false` for symbolic full-suite failure stacks. Filtered tests
and `test-fast` keep DWARF. The test seed is the build runner's: pass
`zig build --seed=<u32>` to fix it; it is not part of the cache key, so
repeated runs stay cached.
Preserve exit status when piping output.

**Aggregate checks.** Invoke gates through mise so they use the configured
build worker count. Select the aggregate required by the policy; do not run
its subsets again as prerequisites.

| Command | Coverage / use |
| --- | --- |
| `mise run quick-gate` | CLI/runtime smoke beyond the focused test; no test262 runner |
| `mise run checkpoint-gate` | Debug suite, GC-stress rerun, CLI smoke, sema-only public-root embedding check |
| `mise run batch-gate` | Debug checkpoint and ReleaseFast test262, run concurrently; once per merge batch |
| `mise run batch-gate-profile` | Batch gate plus ReleaseFast CLI/profile smoke |
| `mise run production-gate` | ReleaseFast suite, smoke, embedding tests, and test262 for release |

Debug results do not replace production validation. Full test262 is a
zero-failure batch/CI gate, not a per-edit loop. Local results are written to
`reports/test262-latest/`; do not stage generated reports unintentionally.

**Diagnostics.** Use the tool matching the changed invariant or failure;
consult the policy and [release checklist](docs/release-checklist.md) for
required release coverage.

| Command | Purpose |
| --- | --- |
| `zig build test -Doptimize=ReleaseSafe --summary all` | Optimized code with safety checks |
| `zig build test-oom --summary all` | Allocation-failure injection and cleanup |
| `zig build test-leak-census --summary all` | Allocation-leak census |
| `zig build test -Dzjs_ownership_audit=true --summary all` | Borrowed-atom ownership audit |
| `zig build test -Dzjs_force_gc=true` | GC-timing diagnosis; not a gate |

ReleaseSafe, OOM, leak-census, and ownership-audit checks also run in nightly
CI. Targeted local runs provide feedback on the corresponding changes.
Performance and size tools are diagnostic; retired gates are listed only in
the verification policy.

### B.7 Durable Lessons

- Standard globals are engine bootstrap using native records and function
  lists. Preserve this layer boundary; do not add a generic descriptor
  registry to hide engine operations.
- Partial stack-pop cleanup and post-pop call cleanup need distinct lifetime
  states. Builtin results must remain reachable through VM call cleanup.
- Constructor/prototype cycles require real traced edges. Follow
  [GC invariants](docs/gc-invariants.md) and public handle rules, not historical
  reference-counting conventions.
- Check runner selection before changing engine semantics for an excluded
  case. Isolate broad failures to the smallest reproducer.

- Worktrees share Git refs and the stash stack. Transfer work with named commits
  or patches; keep concurrent edits and build outputs isolated.
- Hot-path moves and type-layout changes can alter native code generation even
  when bytecode is unchanged. Split by ownership or dependency, not line count.

Other contracts: [documentation index](docs/README.md).

### B.8 Performance Investigation

With short bytecode, `-Dzjs_scalar_arguments_length=true` lets strict functions
that only read `arguments.length` use the actual argument count directly.
The PGO builder accepts `--scalar-arguments-length` for the same optimization.
Functions that expose the arguments object keep its usual allocation.

Performance tools are diagnostic, not additional merge gates. For a claim,
record source revision and dirty state, build configuration, immutable binary
hashes, host/compiler, workload, output checksum, measurement window, raw
samples, and process exit status. Do not measure a binary another build can
replace; record affinity and PMU selection when used.

Compare equal work under controlled conditions. Include startup, parsing,
warmup, and teardown only when they belong to the claim. Shared-resource
interference can invalidate attribution. Fewer instructions, smaller code,
or a faster microbenchmark alone do not prove a workload-level speedup.
Count event frequency and inspect call/address context before assigning cost
to a symbol. Historical results and inconclusive runs are not current passes.

For small scripts, measure the first evaluation in a cold process separately
from the anonymous RSS added by another live Context. A shared executable page
can be charged once on first use, while a per-Realm allocation recurs with
each Realm. In the cold run, record the cgroup peak, anonymous RSS and main
executable file-cache pages at runtime creation, context creation and first
result. The three measurements have different scopes and need not add up.

Check which inputs actually incur a cost before scaling up an experiment.
In the [November cold-memory comparison](STATUS.md#small-script-cold-memory-2026-11-26),
`minisearch` and `jsbi` accounted for about 44% of the net peak gap across
16 ESM entries on each CPU. `parse-ms` already used less than QuickJS on both.
Those inputs make a useful diagnostic set. Reserve other packages for checking
whether a change generalizes. If fewer allocations leave the dominant file
pages unchanged, trace the first use that brings those pages into cache.

For layout experiments, relink the same objects to isolate placement, then
check the result in both the release CLI and a default-linked embedding host.
The CLI build sets the final ELF linker script. Importing the engine module
leaves the host in control of its final link.

When threaded dispatch dominates an embedding profile, disassemble a short
handler such as `op_push_i32` in that host. AArch64 frame-pointer builds
can save and restore a native frame on every opcode. Compare the same host
with only the engine's frame-pointer setting changed. Rerun both literal
and variable operands before attributing the difference to an operator.

When a traced embedding repeatedly faults outside the ordered text section,
check which source files own those functions. Zig standard-library generics
such as `HashMap` and `ArrayList` can execute during engine startup under
their standard-library symbol names. Pass the profiling toolchain's
`std_dir` to `text_order.py embed-order --std-dir` when regenerating the
embedding layout. Keep the core startup traces as positional inputs.
Use a repeatable `--supplemental-trace FILE` for additional libraries
profiled with the same executable. Their previously unseen sections follow
the primary order. Check both classic script and ESM hosts through the
package's normal link, and reserve separate packages for validation.

On AArch64 Linux, build a separate ReleaseFast CLI for profile-guided code
layout with LLVM BOLT. Supply representative classic scripts that exit on
completion. The trainer runs each script once and uses its basic-block and
call counts to place code. Measure the output on independent workloads.
The tool uses GNU nm and objcopy, llvm-bolt, its instrumentation runtime,
and merge-fdata (tested with LLVM 19). Both passes use BOLT strict mode on
the compiler-produced input so register-indirect opcode tail calls can be
profiled and laid out. Pass `--llvm-bin` when the LLVM tools are installed
outside PATH.

```sh
mise exec -- zig build zjs-bolt-input -Doptimize=ReleaseFast
python3 tools/perf/bolt_layout.py --input zig-out/bin/zjs-bolt-input \
    --output zig-out/bin/zjs-bolt train-a.js train-b.js
```

For an instruction-cache-oriented native AArch64 Linux build, train LLVM
before inlining. The builder uses the regular ReleaseFast/short module graph
and linker inputs. It keeps indirect opcode dispatch and limits hot-callsite
inlining. The default inputs exercise binary record streams and object
indexing. To train on a particular application mix, pass standalone classic JS
scripts after the options. Each script runs once and receives a weight based
on its execution count. Measure the resulting CLI on separate workloads.

Pass `--hfsort` to let LLD order individual opcode handlers and runtime
functions using the trained call graph. The usual handler island stays in
the instrumentation build. The final executable uses the profile-guided
order. For a broader self-contained training run, pass the four scripts in
`tools/perf/pgo_inputs/`, which also exercise audio mixing and expression
evaluation. Compare both layouts on the target core and application mix.

To rebuild a previously measured native layout, pass `--layout-profile DIR`
and `--llvm-bin` to the same PGO builder. The directory contains the LLVM
instrumentation profile (`training.profdata`), LLVM basic block clusters
(`blocks.list`), an LLD section placement script (`layout.ld`), and
`images.json`. Its `before` and `after` entries each record the virtual
`address` and `sha256` of the ELF `.text` section. The builder checks the
first HFSort link before applying the placement and checks the second link
before installing the CLI. Use the source revision, target core and compiler
from the measurement. Replay uses `llvm-readobj` from the matching LLVM tools.

The default AArch64 ELF CLI link groups functions used by the same workloads
in `.text.zjs.ordered` and its parts in `src/exec/tail_hot_layout_aarch64.ld`.
Separate executable mappings limit how many adjacent code pages a file fault
can bring into the process. `tools/perf/text_order.py` profiles a link with
one function per page (`-Dzjs_text_layout`). When refreshing the order,
`--keep-unobserved` also retains the mapping boundaries on their selectors.
Check peak RSS and cold startup before and after on the same workloads.

On Cortex-A725 and Cortex-X925 Linux hosts, a default ReleaseFast build uses
the host's instruction-set extensions with a common AArch64 scheduling model.
This reduces the code pages touched by short scripts. Pass `-Dcpu=native` to
select the host CPU model explicitly.

```sh
python3 tools/perf/text_order.py profile-script profile.ld
mise exec -- zig build zjs -Doptimize=ReleaseFast -Dzjs_text_layout=$PWD/profile.ld
python3 tools/perf/text_order.py profile zig-out/bin/zjs cli.json \
    --script empty.js --script tools/perf/pgo_inputs/records.js
python3 tools/perf/text_order.py write cli.json
```

Use Python 3.12+, `strace`, and the LLVM tools and AArch64 profiling runtime
matching the mise Zig compiler (`zig clang --version`). On a heterogeneous
CPU, pin the build to the core type that will run the resulting executable.

```sh
taskset -c 7 mise exec -- python3 tools/perf/pgo_build.py \
    --llvm-bin /usr/lib/llvm-22/bin \
    --profile-runtime /usr/lib/llvm-22/lib/clang/22/lib/linux/libclang_rt.profile-aarch64.a \
    --output zig-out/bin/zjs-pgo
```
