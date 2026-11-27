# Embedding Cookbook

This cookbook shows the public Zig-native embedding shape. It is not a
`libquickjs` C API compatibility guide, and it does not use repository-internal
modules.

The runtime API examples below are covered by `tests/embedding_examples.zig`.

## Link a host executable

Given a Zig package dependency named `zjs`, add the engine to the host's
executable in `build.zig`.

```zig
const dep = b.dependency("zjs", .{ .target = target, .optimize = optimize });
@import("zjs").linkExecutable(exe, dep);
```

On AArch64 Linux ELF, ReleaseFast builds with LLD place engine functions
commonly reached during startup and first evaluation together in one text
section. The host keeps its normal ELF mappings, unwind tables and
frame-pointer settings. Set a custom linker script before calling the helper
to use your own layout. Other targets and optimization modes get the
ordinary module import. Hosts that already use
`exe.root_module.addImport("zjs", dep.module("zjs"))` can replace that line
with the helper.

For a ReleaseFast host that runs CPU-intensive scripts on AArch64, the engine
module can use the same frame-pointer setting as the release CLI. Set it in
the host's `build.zig` before linking the executable.

```zig
if (optimize == .fast and target.result.cpu.arch == .aarch64) {
    dep.module("zjs").omit_frame_pointer = true;
}
```

This removes native frame setup from the interpreter's tail-called opcode
handlers. Native profilers that walk frame-pointer chains can lose engine
frames with this setting. Leave the module setting inherited when those
frames are needed. The setting applies to all consumers of that module in
the build graph.

When the host expects to load a script package, it can call
`zjs.prefetchStartupCode();` once before creating the Runtime or just before
the first evaluation. On Linux AArch64 with the embedding layout, this asks
the kernel to read ahead up to 1 MiB of startup code in 128 KiB windows.
Windows with fully resident pages are skipped. Short scripts can touch much
less code, so hosts targeting a low memory peak can omit the hint.

Linux reports which pages are resident only to a process that owns the
executable file or may write to it. Any other process sees every page as
resident, so for it the call requests the whole range whether or not the
pages are already in memory. A binary installed as root and run by another
user is the common case.

## Basic Script Eval

```zig
const std = @import("std");
const zjs = @import("zjs");

const rt = try zjs.Runtime.create(allocator, .{});
defer rt.destroy();

const ctx = try zjs.Context.create(rt, .{});
defer ctx.destroy();

const result = try ctx.eval("let x = 1 + 2; x;", .{});
```

A returned `Value` is a plain value; there is no release call. It stays
alive while it is reachable from a rooted place, and a local on the host's
own stack is one (the collector scans the native stack conservatively). See
Rooting Rules below for everything that is not a stack local.

## Eval With Output

```zig
const Output = struct {
    fn write(call: *zjs.Call) !zjs.Value {
        const allocator = call.runtime().nativeAllocator();
        const bytes = try call.ctx.toOwnedUtf8(call.arg(0), allocator);
        defer allocator.free(bytes);
        if (call.output()) |writer| try writer.print("{s}\n", .{bytes});
        return zjs.Value.undefinedValue();
    }
};
_ = try ctx.defineFunction("write", Output.write, .{ .length = 1 });
var buffer: [128]u8 = undefined;
var output = std.Io.Writer.fixed(&buffer);

const result = try ctx.eval("write('ok');", .{
    .output = &output,
});
```

The engine does not install bundled output functions. The CLI and test262
runner explicitly install `print` and console through their internal host
module. Embedders supply their own functions, as above. `zjs.EventLoop` and
`zjs.runtime` were removed: own the event source and call `Context.runJobs`
to drive engine jobs.

## Host-Held Values

Use a handle scope for values that must stay alive during a bounded host call.
Use a persistent handle for values kept across callbacks, ticks, or host object
state.

```zig
const object = try ctx.eval("({ answer: 42 })", .{});

var scope = rt.enterHandleScope();
defer scope.deinit();

const local = try scope.local(object);

var persistent = try rt.createPersistentValue(local.get());
defer persistent.deinit();

scope.deinit();

const answer = try ctx.getProperty(persistent.get(), "answer");
```

Do not store raw `Value` fields in long-lived host state unless they are
protected by a persistent handle or another documented public root.

## Native Functions

A native function is a plain Zig function. `Context.defineFunction` wraps it
at comptime into the thunk the VM dispatches like a builtin. `state` is an
opaque pointer the function reads back with `call.state(T)`; `finalize` is
the ownership hand-off for that state and runs once when the runtime is
destroyed.

```zig
const Combiner = struct {
    factor: i32,
    calls: usize = 0,
    saw_object_this: bool = false,
    finalized: *bool,

    fn call(c: *zjs.Call) anyerror!zjs.Value {
        const self = c.state(Combiner);
        self.calls += 1;
        if (c.this.is(.object)) self.saw_object_this = true;
        if (c.argc < 2) return error.TypeError;
        const a = c.arg(0).as(.int) orelse return error.TypeError;
        const b = c.arg(1).as(.int) orelse return error.TypeError;
        if (a < 0) return error.RangeError;
        return zjs.Value.int32(self.factor * (a + b));
    }

    fn finalize(ptr: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        self.finalized.* = true;
    }
};

var finalized = false;
var state = Combiner{ .factor = 2, .finalized = &finalized };
_ = try ctx.defineFunction("hostCombine", Combiner.call, .{
    .length = 2,
    .state = @ptrCast(&state),
    .finalize = Combiner.finalize,
});

const sum = try ctx.eval("hostCombine(19, 23) + 16", .{}); // 100
const method = try ctx.eval("({ combine: hostCombine }).combine(1, 2)", .{}); // 6, this = the object
const caught = try ctx.eval("try { hostCombine(-1, 0) } catch (e) { e.name }", .{}); // "RangeError"
```

What the example relies on:

- `c.arg(i)` is `undefined` past `argc` (JS semantics); `c.args()` is the
  argument window as a slice, borrowed for this call. `c.this` is the
  receiver, `c.ctx` a non-owning facade for the function's realm (do not
  destroy or store it), `c.output()` the host writer of the current
  invocation.
- Returning a Zig error becomes a catchable JS exception: `TypeError`,
  `RangeError`, `SyntaxError`, `ReferenceError`, and `URIError`
  map to that class; `error.JSException`
  means the function already threw (`c.throwTypeError("...")` /
  `c.throwError(name, message)` install the exception and return it);
  `OutOfMemory`, `Interrupted`, `Timeout`, `StackOverflow`, `ProcessExit`
  and `UnhandledPromiseRejection` are engine sentinels; any other error name,
  including `EvalError`,
  becomes `Error: <name>` (see the
  [public API contract](public-api-contract.md) for the full mapping). A function that returns plain `Value` cannot fail.
- `defineFunction` installs the function on the global as a writable,
  non-enumerable, configurable property and returns it. `createFunction`
  builds the same function object without installing it -- attach it
  yourself with `ctx.defineDataProperty(obj, "method", fn_value, .{})` when
  the function is a method of a host object; it receives that object as
  `c.this`.
- `state` must stay valid until the runtime is destroyed; `finalize` runs on
  the runtime thread during `rt.destroy()` (destroying the context or
  collecting the function object does not run it). If `state` holds JavaScript
  values, keep them in `Persistent` handles and `deinit` them in `finalize`.

## Calling JavaScript From The Host

`ctx.callFunction(callee, args, .{ .this_value, .output })` is the host → JS
call. A thrown JS exception surfaces as `error.JSException` and stays pending
on the context until `takePendingException`.

```zig
const add_one = try ctx.eval("(function (x) { return x + 1; })", .{});
const result = try ctx.callFunction(add_one, &.{zjs.Value.int32(41)}, .{});
```

`callFunction` borrows `args` and the receiver for the duration of the call;
the result is a plain `Value`. Host -> JS -> native -> JS recursion uses
the C stack and is bounded by the runtime's native stack limit.

Repeated property reads go through `ctx.getProperty(obj, "field")`.

## Rooting Rules

The collector is a tracing, non-moving collector with a conservative scan of
the host's native stack (native-boundary contract C2). The rules for a host
holding `Value`s are:

- **Native stack memory is scanned.** A `Value` in a local, in a stack
  array passed as `args`, or held in a local after `eval` / `callFunction`
  returns is alive for as long as it is there. Arguments
  a native function receives (`c.argv`, `c.this`) are the VM's operand
  window and stay alive for the whole call; values the function creates are
  covered while they sit in its locals.
- **Heap memory is not scanned.** A `Value` array the host allocates on
  the heap (an `ArrayList` of callbacks, a struct field, a slice handed to
  `callFunction` from heap storage) must be pinned before anything can run
  GC -- and any call into the engine can. Pin each element in a
  persistent handle (`rt.createPersistentValue`), or keep the values in a JS
  Array that is itself held by one persistent handle.
- **Cross-call retention uses `Persistent`.** A callback stored for a later
  tick, a cached object, host object state, or anything referenced from a
  native function's `state` goes into a `Persistent` (or a `Weak` when the
  host must not keep the object alive) and is released with `deinit` before
  the runtime is destroyed. A persistent handle pins a value for
  you until `deinit`.
- A handle scope (`rt.enterHandleScope()` / `scope.local`) is the bounded
  form for a batch of values inside one host operation.

## Strings And Bytes

`asString()` does not run JavaScript conversion, but it is not a pure tag
check: a rope is materialized, which may allocate and collect, so keep the
value rooted while you use the view. `String.fromFlatValue` is the pure
projection (null for a rope). Use `ctx.toOwnedUtf8` for ECMAScript
`ToString` semantics.

```zig
const value = try ctx.eval("({ toString() { return 'path'; } })", .{});

const text = try ctx.toOwnedUtf8(value, allocator);
defer allocator.free(text);
```

Use `zjs.Value.Bytes.Store` for ArrayBuffer backing memory that should be
transferred to the engine without copying.

```zig
const BytesState = struct {
    allocator: std.mem.Allocator,

    fn deinit(context: ?*anyopaque, bytes: []u8) void {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        self.allocator.free(bytes);
    }
};

var bytes_state = BytesState{ .allocator = allocator };
const backing = try allocator.alloc(u8, 4);
@memcpy(backing, &[_]u8{ 1, 2, 3, 4 });

var store = zjs.Value.Bytes.Store.owned(backing, .{
    .context = &bytes_state,
    .deinit = BytesState.deinit,
});
errdefer store.release();

const array_buffer = try ctx.arrayBuffer(&store);

const bytes = try array_buffer.asBytes();
const writable = try bytes.sliceMut();
writable[0] = 9;
```

Borrowed byte slices are callback-local. Across callbacks or ticks, keep the JS
value in a persistent handle and call `asBytes()` again, or copy the bytes.
The store's `deinit` runs when the ArrayBuffer is collected (or at runtime
teardown), not when the host's last reference goes away.

## Construction With Limits

```zig
const rt = try zjs.Runtime.create(allocator, .{
    .stack_size = 512 * 1024,
    .gc_threshold = 2 * 1024 * 1024,
});
defer rt.destroy();

rt.setMemoryLimit(64 * 1024 * 1024);
```

Memory limits and stack limits are reliability controls for trusted embeddings.
They are not a hostile-code sandbox.

## Interrupts

```zig
const State = struct {
    budget: usize,

    fn stop(_: *zjs.Runtime, ctx: ?*anyopaque) bool {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        if (self.budget == 0) return true;
        self.budget -= 1;
        return false;
    }
};

var state = State{ .budget = 10_000 };
rt.setInterruptHandler(State.stop, &state);
defer rt.setInterruptHandler(null, null);
```

The interrupt hook is cooperative. It is a progress guard for trusted code, not
a security boundary for untrusted JavaScript. JS loops, function entries,
and the engine's long native work (builtins over large inputs, parsing and
compiling, `Atomics.wait`) poll it; `callFunction` polls once on entry. Your
own native functions are not polled while they run.

JavaScript cannot catch an interruption, but one raised inside an async
function body or a promise job settles that promise as rejected with
`InternalError: interrupted` (as in QuickJS) instead of returning
`error.Interrupted` to the host: `eval("(async () => { for(;;){} })(); 1")`
returns `1`, and `runJobs` continues with the next job. To stop everything,
use `terminateExecution`, which discards the remaining jobs.

## Module Eval

```zig
const result = try ctx.eval(
    \\const value = await Promise.resolve(42);
    \\export { value };
    ,
    .{ .mode = .module },
);
```

`ctx.eval` runs top-level `await` to completion before returning. Without a
loader it evaluates one self-contained module, and a static `import` fails
with `error.JSException`; the pending exception names the missing module. Install a `zjs.ModuleSourceLoader` with
`ctx.setModuleSourceLoader(&loader)` (QuickJS `JS_SetModuleLoaderFunc`) and
`eval(.module)` links the whole graph: the loader resolves and reads every
static `import` and every `import()`, and `options.filename` names the root
module for relative specifiers. A filename names one module per Context: a
second `eval(.module)` under a loaded filename throws a `TypeError`, so give
new module source a new filename. The loader and its `ptr` must outlive the
Context; `tests/embedding_examples.zig` has an in-memory loader.
