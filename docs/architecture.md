# Current source tour

Source map for the Zig JavaScript / TypeScript engine. ECMA-262 governs
JavaScript semantics; QuickJS is a comparison reference. Validation commands
live in [GUIDE.md](../GUIDE.md) Part B.6.
Shipped ReleaseFast binary size by layer and function:
[binary-size.md](binary-size.md).

Start from the layer and symbols relevant to the change; the tables below
identify entry points without requiring a full read of large modules.

## Layers

```
embedder / CLI / tests  →  src/root.zig  →  src/js_context.zig  →  src/core/
compile   →  src/parser.zig  →  src/compiler/  →  src/bytecode/
execute   →  src/exec/  (VM, builtins, modules, promises)
host      →  src/host/  →  engine (separate internal build module)
```

`src/core/` must not depend on CLI policy, test262 glue, plugin loaders, or
the event loop. Fixed execution services cross `src/engine_services.zig`:
global/namespace materialization, standard-global installation, one microtask,
and static builtin metadata. Context and jobs retain their transaction and
checkpoint policies. This is an explicit source-level core/exec dependency;
core is not an independently compiled backend. Runtime creation does not
install hooks, and build modules do not import an engine-hooks provider.

`src/` companions sit beside those layers:

- `js_context.zig`: host `Context` facade (eval, calls, properties).
- Runtime's optional diagnostic clock hook supplies measurement timestamps.
  `host/clock.zig` owns timer time and the CLI's diagnostic provider; GC owns
  its operational budget/decommit clock. Realm construction owns default
  random seeding. There is no engine-exported platform clock utility.
- `simple_token.zig`: parser token kinds for QuickJS `simple_next_token`
  lookahead; used by `parser.zig` and the CLI.

## Public entry — `src/root.zig`

Embedders import `zjs`. The host surface is `Runtime`, `Context`,
`Value`, `Call`, `Context.defineFunction` (host functions),
`Context.defineScriptArgs` (CLI `scriptArgs`), nested eval options on
`Context`. The bundled host is not exported by the engine. Handle types come from `Runtime` methods; byte
stores from `Value.Bytes`. Contract: [public-api-contract.md](public-api-contract.md).
Examples: [embedding-cookbook.md](embedding-cookbook.md).

The same file is the CLI, test262, and in-tree test compile root. Embedders
stay on `Runtime` / `Context` / `Value` / `Call`; in-tree hosts
also use the layer re-exports (`core`, `exec`, `parser`).

`src/js_context.zig` is the host `Context` facade (eval, calls, properties,
native-function install), including comptime thunks over `NativeEntry`.
It must not import CLI.

## Core — `src/core/`

Values, atoms, strings, objects, shapes, properties, arrays, and GC.
`src/runtime.zig` is the stable-address resource owner and lifecycle
coordinator: it embeds each subsystem's state, aggregates the built-in strong
roots, and orders teardown. Algorithms live with their state's owner, and
Runtime methods of the same name are aliases where the signature allows.

| Enter here | Owns |
| --- | --- |
| `context.zig` | `RealmContext` (compatibility alias `JSContext`) and per-Realm state |
| `value.zig` | `JSValue` representation, tagging and coercion entry |
| `object.zig` / `shape.zig` / `property.zig` | objects, shapes, properties |
| `object_keys.zig` | own-key ordering, merging dense/mapped indices with sorted shape indices, and exact-sized key result allocation |
| `descriptor.zig` | descriptor representation, defaults, compatibility, and update merging; the object owns mutation and exotic-method dispatch |
| `builtin_materialize.zig` | lazy builtin value construction in the stored Realm; `Object` owns placeholder revalidation, shape preparation, and publication |
| `gc.zig` | registry, policy, external-memory accounting |
| `gc_alloc.zig` | Registry-owned GC cell allocation/release, layouts, storage routing and carrier audit |
| `../runtime_alloc.zig` | Runtime-owned native allocation and shared allocation diagnostics |
| `gc_address_registry.zig` | Page-radix address → allocation map for conservative lookup (always on under the tracer) |
| `gc_space.zig` | Measured size-class table and publication histogram; the block heap is production, so the sizes it classifies are block-cell sizes |
| `gc_block_heap.zig` | Production block heap: 2 MiB superblocks, 64 KiB blocks, classed cells, extents, and the four per-block bitmaps (alloc / mark / doomed / `finalizerBits`) |
| `gc_generation.zig` | Generational state: young lists and extents, remembered set, promotion, `young_trigger_count` |
| `gc_conservative.zig` | Conservative native stack/register scan (the production root net) |
| `gc_mark_epoch.zig` | Mark epoch and per-kind morgue buckets (the incremental major is retired) |
| `gc_nursery.zig` | Opt-in copying nursery (`ZJS_GC_NURSERY=1`; off by default) |
| `gc_trace_stw.zig` | The collector: stop-the-world minor and major, condemnation and sweep |
| `gc_driver.zig` | Collection orchestration: full/teardown/forced collection, poll routing, allocation triggers, the static heap-limit retry |
| `roots.zig` | Handles, root providers, stack `ValueRootFrame`s and their scope helpers |
| `jobs.zig` | Job FIFO, microtask checkpoint (drain guard, WeakRef [[KeptAlive]]), and the thread-local active-job root chain |
| `execution.zig` | `JSRuntime.execution`: typed invocation / native-call records with enter/leave, backtrace chain, small-inline budget |
| `property_state.zig` | `JSRuntime.property_tables`: AutoInit pool, borrowed holders, weak-cleanup batch |
| `gc_weak.zig` | Weak identities (`Identity` encoding, retain/release, liveness) and the weak-holder chain |
| `interrupt.zig` | `JSRuntime.interrupt` (handler, termination, poll countdowns) and `JSRuntime.host_wait` |
| `vm_stack.zig` | `StackBudget` (call depth, frame bytes, native stack guard) and `VmStackArena` |
| `context_registry.zig` | Live/constructing realm lists, their iterator and `forGlobal` lookup |
| `host_function.zig` | native-function ABI (`NativeCProto`, records) |
| `root.zig` | re-export of the core namespace; ownership stays in the defining modules |
| `atom.zig` / `atom_predefined.zig` / `atom_list.zig` / `atom_compile_scope.zig` | atom table, predefined ids, atom-id lists, compile-time `CompileAtomScope` |
| `value_encoding.zig` / `value_heap_layout.zig` / `value_semantics.zig` / `value_string.zig` / `value_format.zig` / `heap_ref.zig` | NaN-box words, heap-reference layout, value predicates, the ToString fallback, number/BigInt formatting, heap identity |
| `string.zig` / `string_cache.zig` / `string_view.zig` / `symbol.zig` / `bigint.zig` | flat strings and ropes, the string cache, borrowed string views, symbols, heap BigInt |
| `array.zig` / `typed_array.zig` / `typed_array_names.zig` | array-index classification, TypedArray/ArrayBuffer metadata, element names and sizes |
| `class.zig` / `object_payloads.zig` / `object_gc.zig` / `object_test.zig` | class definitions, out-of-line payloads, FinalizationRegistry cleanup enqueue, object-model tests |
| `function.zig` / `var_ref.zig` / `native_object.zig` / `native_entry.zig` / `native_bindings.zig` | native-builtin ids, var-ref cells, NativeObject, NativeEntry, per-runtime native binding records |
| `module.zig` / `module_source.zig` / `module_auto_init.zig` | module-record graph, host source policy, the AUTOINIT leaf contract |
| `promise.zig` / `regexp.zig` / `collection.zig` | promise construction, regexp host callbacks, Map/Set hash backend |
| `gc_visit.zig` / `gc_registry_lists.zig` / `gc_registry_pins.zig` / `gc_registry_heap.zig` / `gc_registry_scheduler.zig` / `gc_registry_diagnostics.zig` | visitor protocol, `Lists` / `IntrusiveHeaderList`, pin ledger, heap ledgers, major scheduling, verification stats |
| `gc_carrier.zig` / `gc_storage.zig` / `gc_slab.zig` / `gc_scope.zig` / `gc_roots.zig` / `gc_representation_constants.zig` | carrier identity, GC slab routes, size-class arenas, borrowed-view scopes, the root-tracing protocol, shared byte constants |
| `local.zig` / `exception.zig` / `errors.zig` / `error_names.zig` | `Local` epoch checks, the pending exception, the error set, error-constructor names |
| `generator_state.zig` / `global_slots.zig` / `json.zig` / `number.zig` / `uri.zig` | parked generator state, global-style slots, JSON escaping, number parsing, URI decode |
| `profile.zig` / `bulk_memory.zig` / `bytes_view.zig` / `thread_stack.zig` / `heap_budget.zig` / `sort_erased.zig` / `array_list_erased.zig` | opcode-profile counters, bulk fills, borrowed byte views, native stack bounds, the heap budget, type-erased sort and list helpers |

Lifetime model: a generational (sticky mark bit) stop-the-world tracing
collector owns every heap kind. There is no reference counting left anywhere
on the heap and no concurrent collector; it is non-moving except for the
opt-in copying nursery. Ordinary object death is a bitmap operation; only the
`needs_finalizer` population runs a destructor. VM operand stacks and locals are carved from
a `VmStackArena` and released with the frame; they are not individually linked
as per-frame roots. The exec-owned `ActiveInvocation` records published on `JSRuntime.execution`
expose those semantic live windows through `engine_services`, so core does
not learn the VM layout; in production only
container/window value-root frames are linked
(`value_root_link_containers_only`) and the scalar arms are compiled out. The same root walk snapshots `Atomics.waitAsync` waiter
Promises through `engine_services`, once the Runtime's `wait_async_used`
flag shows it has linked a waiter. Host values that outlive a call
must use public handles, not a raw `JSValue`.

`JSValue` has a single representation: an 8-byte NaN-boxed word. Its layout
and lifetime follow zjs contracts; there is no QuickJS ABI compatibility.

`object.zig` remains the object layout and mutation authority. Descriptor
compatibility is shared by ordinary objects and Proxy invariant checks through
`descriptor.zig`; the execution layer still owns trap invocation and exception
policy. Descriptor definition entry points reject inconsistent kind/presence
fields and unrepresentable accessor payloads before mutation or callbacks.
This structural check accepts partial updates; JS accessor callability remains
the execution layer's responsibility. Missing value/getter/setter payloads
must remain `undefined`, so creation and update paths agree on their meaning.
`object_keys.zig` sorts only shape indices, merges the already ordered
dense/mapped runs, and counts unique visible keys before allocating the result.
`builtin_materialize.zig` builds lazy values in their construction Realm;
placeholder identity checks, shape preparation, and the final store remain in
the object's materialization transaction. This keeps callback reentrancy and
GC publication under one owner.

Lazy native preparation callbacks return `RuntimeError`, matching the property
read boundary; host-specific errors must be translated by the adapter. The
compiler enforces this constraint before a callback can be installed.

Proxy key collection and invariant validation in `exec/object_ops.zig` share
one temporary membership set. Collection records duplicate keys but completes
the array-like reads before rejecting them. Validation consumes membership
while reading target descriptors, deferring a missing-key error until all
descriptor callbacks finish; the rooted output list preserves key order and
atom lifetime independently of set membership.
The invariant helper stays private to this collection path: its input must
already be distinct and rooted. It is not a general validator for caller-built
key lists or part of the embedding API.

For property behavior start at `shape.zig`, `property.zig`, and
`descriptor.zig`, then the call site in `src/exec/`. Static documentation
dependency graphs include namespace re-exports and conditional imports; high
fan-out and import cycles identify inspection targets, not a reason by
themselves to introduce dispatch interfaces or split hot VM paths.

## Parser — `src/parser.zig` and `src/parser/`

`src/parser.zig` owns the token table, the lexer instantiation, the compile
wrapper (`parser.compile`), and the `Parser` re-export namespace. The
QuickJS-aligned recursive descent and emitter live in `src/parser/`, one
module per grammar area, every function taking the shared `*State`:

| Module | Role |
| --- | --- |
| `parse_state.zig` | `State` (token, scope, emission methods) and the shared types |
| `declarations.zig` | `defineVar` and the `define_var` / `add_scope_var` rules, lexical and function-scope lookups, the declaration-conflict index |
| `closure.zig` | read-only binding-visibility queries the emitter consults (`hasVisibleCurrentBinding`, `findClosureVarIndex`); closure capture itself lives in `resolve_variables` |
| `identifiers.zig` | identifier / keyword / atom predicates |
| `lookahead.zig` | snapshots, balanced scans, arrow-head probes |
| `emitter.zig` | `Emitter` facade, control frames, break/continue/return/finally, using cleanup |
| `expressions.zig` | `parseExpr` family (qjs `js_parse_expr`), lvalues, calls, member chains, literals |
| `statements.zig` | `parseStatementOrDecl` (qjs `js_parse_statement_or_decl`), variables, loops, switch, try |
| `functions.zig` | functions, arrows, parameters, destructuring, child FunctionDef lifecycle |
| `classes.zig` | class tail, elements, private names, field initializers |
| `modules.zig` | import/export and the module record |
| `typescript.zig` | emission-free type grammar, tsc ambiguity probes, enum/namespace lowering |

The grammar is TypeScript’s and JavaScript is parsed as its
subset: there is no source-kind switch. Type syntax is consumed by the
emission-free `tsParse*` family, so JavaScript input produces byte-identical
bytecode; `enum`, `namespace`, parameter properties and `import x = A.B` are
lowered by the ordinary emitter. It is not a typechecker. Design and the
three tsc-resolved ambiguities: [parser-ts-first-class-design.md](parser-ts-first-class-design.md).
`simple_token.zig` holds the token subset used by the lookahead path.

## Compiler — `src/compiler/`

This is the only compiler. Temporary bytecode uses `LabelId` / `LabelSlot` /
`RelocEntry` until final layout. `resolve_variables` and `resolve_labels` are
separate stages. Production layout is `-Dzjs_compiler_layout=short`; `plain`
is an A/B diagnostic.

| File | Role |
| --- | --- |
| `labels.zig` | jump identity |
| `builder.zig` | temporary stream and binds |
| `resolve_variables.zig` | liveness / variable resolve |
| `resolve_labels.zig` | final layout and jump threading |
| `temp_stream.zig` | bind index rows, phase-1 instruction view, source point (shared by both resolve passes) |

Normative contract: [compiler-contract.md](compiler-contract.md).

## Bytecode carrier — `src/bytecode.zig` + `src/bytecode/`

`src/bytecode.zig` is the import surface (`bytecode.opcode`,
`bytecode.pipeline.finalize`, …) plus the compile policy/context types;
the namespaces are files:

| file | owns |
| --- | --- |
| `bytecode/opcode.zig` | physical ISA table, decode layer, temp/short views |
| `bytecode/function_def.zig` | compile-time `FunctionDef` (scopes, vars, closure rows, cpool) |
| `bytecode/carrier.zig` | `Bytecode`: the finalize staging record |
| `bytecode/growable.zig` | geometric-growth native slices shared by the two records above |
| `bytecode/function_bytecode.zig` | GC-managed `FunctionBytecode` the VM runs |
| `bytecode/module.zig` | compile-time module record |
| `bytecode/pc2line.zig` | pc → line/column encoding |
| `bytecode/dump.zig` | disassembler |
| `compiler/binding_rules.zig` | scope/binding lowering rules used by `resolve_variables` |
| `compiler/stack_size.zig` | stack-depth BFS + final artifact validation |
| `compiler/finalize.zig` | `createFunctionBytecode`: lowering, packing, publication |

Logical opcodes are declared in `src/opcode_logical.zig` (form-keyed rows
plus `ext0` carrier sub-codes); QuickJS ordering is the historical starting
point, not the current contract.

## Execution — `src/exec/`

Start at `zjs_vm.zig` (dispatcher), then `frame.zig` / `stack.zig` /
`inline_calls.zig`. Opcode handlers are `vm_opcodes.zig` and
`vm_property.zig`. Standard globals are hand-installed in
`standard_globals.zig`; native records live in the same `*_ops.zig` file
as the domain implementation and dispatch through `builtin_dispatch.zig`.
There is no `src/builtins/` layer.

File and function naming conventions in `exec/`:

- `vm_opcodes.zig` / `vm_property.zig` hold stack-VM opcode handlers (they
  take the operand stack / frame); `X_ops.zig` holds value-level runtime,
  builtin implementations, and that domain's native-record table (they take
  runtime + values). Import aliases should equal the file name minus
  `.zig`. `internal_builtins.zig` aliases each record file by its
  `NativeBuiltinDomain` name, because that file is the domain table.
  `exec/root.zig` also keeps compatibility aliases for retired satellite
  names (`array_builtin_ops`, `exceptions`, `module_graph`, …).
- A `Vm` function suffix (`binaryVm`, `execVm`, …) marks the stack-VM entry
  variant of a value-level operation of the same name.
- The historical `qjs*` function prefix was removed on 2026-08-19 (owner
  ruling: mirroring quickjs.c is a transitional state, not the project's
  identity — names describe function, not provenance). Alignment evidence
  lives in `// quickjs.c:N` comments and commit messages, never in names.
- Throw helpers: `throw<Kind>Message` is the generic kind-plus-message
  entry; `throw<Reason><Kind>` (e.g. `throwTdzReferenceError`) is a
  scenario-specific helper. Mechanism-level throws (`throwValue`,
  `throwTop`) carry no error-kind segment.
- Fast-path names: `*ForFastPath` is an ingredient or precondition check
  **used by** a fast path; `*Fast` / `fast*` is the fast **variant of** the
  operation itself.
- Cross-domain leftover records stay in `builtin_glue.zig`.

| Enter here | Owns |
| --- | --- |
| `zjs_vm.zig` | interpreter loop |
| `call_runtime.zig` / `call_site.zig` | unique `[[Call]]` / `[[Construct]]` terminals and CallSite |
| `call.zig` | engine globals, unique Bound create, Object data-plane leftovers |
| `construct.zig` | unique construct bodies (`objectConstructorValue`, `weakRefWithPrototype`, `constructTypedArrayTypedArrayInput`) |
| `eval_entry.zig` | eval, including `evalGlobalScriptSource` |
| `module.zig` | modules |
| `promise_ops.zig` | Promise abstract operations |
| `standard_globals.zig` | global bootstrap |

Runtime call flow, role layers, hubs, and load-bearing `@import`
cycles: [exec-dependency-graph.md](exec-dependency-graph.md). Zig allows
circular imports, so the compile graph is not a DAG; that page maps who
calls whom on eval / `[[Call]]` / native / construct.

Promise object state is `src/core/promise.zig`. Job-queue primitives are
`src/core/jobs.zig`. There is no `src/exec/eval.zig` and no `src/exec/promise.zig`.

Strict-mode plain-call tails (`return f(...)`) fold to `tail_call` and reuse
the caller frame — ES2015 proper tail calls, a documented divergence from the
pinned QuickJS (see [LIMITATIONS.md](../LIMITATIONS.md)). All other calls emit
ordinary `call + return`; `test262.conf` still skips `tail-call-optimization`
because method-position tails are out of scope. Per-opcode profiling is a
working profiler on the
`zjs-profile` artifact: profiling builds call `noteDispatch` from `cont` /
`next` (`src/exec/tailcall_dispatch.zig`), `build.zig` ships the `zjs-profile`
artifact, and
`tests/smoke_test.zig` asserts `--profile-opcodes` output. The default
`zjs` binary still fail-closes `--profile-opcodes`.

## Bundled host — `src/host/`

`zjs_host` is an internal module for the CLI, test262 runner, and their tests.
It imports the consumer's engine module instance; the engine neither imports
nor re-exports it. `event_loop.zig` owns timers, fd/signal handling and event
driving; `file_module_loader.zig` owns filesystem source and URL policy;
`globals.zig`, `output.zig`, and `web.zig` install host globals (print/console,
base64, queueMicrotask, gc, and the Web-compatibility `navigator`,
`performance`, and `DOMException`) and format print/console
output. Installation is explicit for each Realm. `HostScheduler` and
`ModuleSourceLoader` are engine-side contracts, not concrete OS implementations.

Atomics waiter cleanup, module graph semantics, and ArrayBuffer detach remain
in `src/exec/`. The migration is recorded in
[host boundary design](host-boundary-design.md). The dynamic plugin loader and its `zjs.ffi` ABI were deleted
2026-09-06. Host functions register through `Context.defineFunction` /
`createFunction`: each registration is one
immutable `NativeEntry` (`src/core/native_entry.zig`) that the VM dispatches
exactly like a builtin (`src/exec/vm_opcodes.zig`); native -> JS goes through
`Context.callFunction`.

## Libraries, CLI, tests

- `src/libs/`: regexp, unicode, bigint, number formatting
- `src/cli/`: `zjs` and `run-test262`; `run_test262_options.zig` owns the
  latter's arguments, `run_test262_config.zig` owns configuration files and
  feature overrides, `run_test262_names.zig` owns allocated name sets and
  natural ordering, `run_test262_metadata.zig` owns frontmatter parsing,
  `run_test262_known_errors.zig` owns the expected-failure ledger, and
  `run_test262_source.zig` owns harness caching, local source overrides, and
  source assembly. `run_test262_reporter.zig` owns synchronized
  stderr, failure buckets, directory summaries, and report files
- `src/cli/run_test262_host.zig`: Test262 globals (`$262`) and the
  `$262.agent` coordinator. It is a `run-test262` module
  (`@import("test262_host")`), not an engine export. Test compiles of
  the engine add the same module so `TestEngine` can install harness
  globals without putting the host file in the engine module.
- Zig tests use two compile roots so engine files never path-import
  `src/cli/` (that would clash with the CLI executable, whose root is
  `src/cli/zjs.zig`): `test_root.zig` is the engine suite (re-exports
  `src/root.zig` so one module sees `src/` and `tests/`);
  `src/cli/tests.zig` pulls the colocated CLI tests and imports the
  engine as `zjs`. Test compiles add `@import("test262_host")` so
  `TestEngine` can install `$262` without exporting the host from the
  engine.
- Zig unit tests sit next to the code they exercise: package `tests.zig`
  (`src/parser/tests.zig`, `src/bytecode/tests.zig`,
  `src/compiler/tests.zig`) plus colocated `test` blocks
- Integration-test harness: `tests/harness.zig` plus `tests/harness/`
  (`gc`, `expect`, `fixture`, `test_engine`, `shared`, `memory_modules`,
  `interrupts`, `bare_runtime`). Suites under `tests/core/` and
  `tests/exec/` import it; `tests/core.zig` and `tests/exec.zig` are the
  index files that pull those suites in. Unit tests next to `src/` do
  not import it.
- `tests/`: engine integration (public API, runtime/GC, VM/eval),
  public-root embedding, CLI smoke, OOM-injection, plus
  `tests/fixtures/` (test262 harness and override fixtures)

Layering rules: [api-boundary.md](api-boundary.md).

## Stack Bytecode VM Status

Last updated: 2026-08-25. Merged from the former
`docs/stack_bytecode_vm_design.md` on 2026-08-25; external references cite
this chapter's § numbers. It records the current status of the stack
bytecode VM and answers whether it should migrate to register / accumulator
bytecode. The field-level QuickJS comparison lived in the frozen 2026-07-27
subsystem difference baseline
(`docs/qjs-align/SUBSYSTEM-DIFFERENCE-BASELINE-2026-07-27.md`, removed
2026-08-25; recover from git history).

### 1. Current Answer

zjs is already a bytecode interpreter:

- `parser.zig` parses and emits QuickJS-aligned stack bytecode;
- `compiler/` performs resolve, stack-size, pc2line, and finalize;
- `zjs_vm.zig` / `tailcall_dispatch.zig` execute opcodes;
- `vm_opcodes.zig` and `vm_property.zig` own the concrete opcode families.

The engine uses stack bytecode. Historical proposals for feedback slots,
baseline JIT, and dispatch alternatives are available in Git history; this
chapter describes implementation boundaries, not an implementation schedule.

### 2. Current Carriers

Compile-time carriers:

- `FunctionDef`: variables, scopes, child functions, source/debug, and
  emitter state;
- lowered `Bytecode`: the pipeline's mutable code/metadata.

Post-publish production execution carrier:

- canonical GC-managed `FunctionBytecode`;
- 96-byte QuickJS-aligned core header;
- packed constant/var/closure/code data;
- optional 32-byte debug tail;
- zjs-only 8-byte call-facts/script-or-module tail.

Scripts, eval, nested functions, and module roots all execute canonical
`FunctionBytecode`. There is no separate `CodeBlock` and no property IC
slots.

### 3. Frame And Dispatch

Main entry points:

- `src/exec/frame.zig`: `Frame`, `FrameSlab`, and frame-owned windows;
- `src/exec/stack.zig`: operand stack;
- `src/core/vm_stack.zig`: per-runtime `VmStackArena` and `StackBudget`;
- `src/exec/inline_calls.zig`: same-loop `Machine` frame push/pop;
- `src/exec/tailcall_dispatch.zig`: threaded/tail-called opcode handlers;
- `src/exec/call_runtime.zig`: call/eval/generator/Atomics shared runtime
  glue.

The tail-call handler split is a current code-generation constraint, not a
file-organization preference: each opcode handler ends in a tail dispatch,
the hot arm completes inside the handler, and cold work that might emit an
ordinary call is outlined into `vm_opcodes.zig` / `vm_property.zig` first.
Folding handlers into a large switch risks growing the shared stack frame.
Use generated-code inspection and relevant diagnostics to assess that risk;
the verification policy defines the merge checks.

Ordinary synchronous bytecode frames are preferentially carved from the
runtime arena as `[args | locals | operand | var-ref metadata]`.
Generator/async frames must survive suspend, so they own transferable
resident storage instead of borrowing the arena.

Live values in the VM are kept alive by the collector's scan of the frame
storage -- conservative in production (refcount-on-push was deleted with the
rc build). `ValueRootFrame` is for
host/builtin boundaries, not generic root registration of every VM frame. Its `activate` / `deactivate`
interface owns the test-only LIFO link and restoration protocol; callers
provide only the root storage and keep its stack address valid for that scope.

### 4. Property Access

Property access has a per-site cache (W1, 2026-09): `FunctionBytecode`
carries a `PropSiteCache` table (`src/bytecode.zig`, `PropSiteCache`) that
`get_field`/`put_field` sites fill through `captureFieldSite` /
`capturePutSite` in `src/exec/vm_property.zig`.
There is still no `src/core/ic.zig`, no `zjs_enable_ic` option, and no call
inline cache.

`src/exec/property_ops.zig` (renamed from the historical
`property_ic.zig` on 2026-08-19) holds non-cached direct
shape/property/global fast paths. Every access checks the current
object/shape/property state; the retained `dataPropertyValueForFastPath`
adapter always misses, and the always-false `cachedSet*` zombie was
deleted.

### 5. Tail Calls

The VM executes `tail_call` / `tail_call_method` and replaces an inline
frame with `Machine.tailCallReuse`.

Since 0.2.0-dev, strict-mode plain-call tails (`return f(...)`, including
conditional-expression arms and unconditional-jump joins) are folded to
`tail_call` at compile time — ES2015 proper tail calls, a documented
divergence from the pinned QuickJS, which grows a frame for every call.
Sloppy code, method tails, `try`-protected calls, and eval-tails keep
QuickJS-aligned frame growth. `test262.conf` still skips
`tail-call-optimization` because method-position tails are out of scope.
Scope and overflow behavior: [LIMITATIONS.md](../LIMITATIONS.md).

### 6. zjs-Specific Call Machinery

To shrink the Zig frame/dispatch fixed cost, `FunctionBytecode` and
`Machine` currently also contain:

- simple-inline eligibility;
- empty/exact/padded/capture leaf classification;
- forwarded `Function.prototype.call` leaf;
- narrow leaf frame constructors and return epilogues;
- simple-field constructor body bypass and runtime memo.

Review these as general mechanisms against observable behavior, exceptions,
OOM, interrupts, realms, and the relevant lifetime contracts. A QuickJS
counterpart is not required. Benchmark-specific recognition is prohibited;
microbenchmark results alone do not establish general benefit. Verification
follows [verification policy](verification-policy.md); performance evidence
supports claims without adding a separate merge gate.

### 7. Current Capabilities

Landed:

- QuickJS-aligned stack opcode execution;
- stack-depth validation;
- pc2line / source-location diagnostics;
- canonical `FunctionBytecode`;
- same-loop bytecode call frames;
- explicit generator/async resident-frame ownership;
- direct and indirect eval entry;
- catch/finally and pending JS exception propagation;
- four zjs-only explicit-resource-management opcodes.

Opcode profiling (after the D0 fix):

- A profiling build (`zig build zjs-profile` /
  `-Dzjs_enable_opcode_profile=true`) wraps the whole hot dispatch table
  at comptime: every table dispatch is counted and delta-timed through
  `tailcall_dispatch.noteDispatch` (a scope cannot span an `always_tail` chain;
  the previous opcode's interval is closed by the next dispatch, and the
  last one by `flushPendingDispatch` before dump). `cold_table` and the
  property tail tables are not wrapped — they redispatch the same pc, and
  wrapping them would double-count.
- The default build's table is entry-for-entry equal to the unwrapped
  table; `--profile-opcodes` fail-closes on a non-profiling binary (exit
  2).

Not implemented:

- register / accumulator bytecode;
- baseline JIT;
- call inline cache (property sites are cached, see §4 above);
- JIT GC stack maps;
- a moving nursery by default (the copying nursery is opt-in);
- concurrent collector;
- a public standalone `CodeBlock` / bytecode serialization API.

### 8. Near-Term Work

Keep stack bytecode. Prioritize:

- decompose call admission, frame publication, and return while preserving
  language semantics and using focused differential probes;
- audit zjs-only leaf / body-bypass machinery;
- converge the direct-eval binding mechanism;
- strengthen generator / async / module exception and OOM ownership
  tests;
- improve source-location coverage;
- keep shrinking `call_runtime.zig` by ownership domain, without
  forcibly splitting shared state to hit a line-count target.

Re-evaluate bytecode architecture with stable semantic coverage and evidence
that operand traffic or dispatch is the bottleneck, after investigating the
call/property/array/string paths. Internal convergence with QuickJS is not a
prerequisite; existing contracts and the verification policy still apply.
