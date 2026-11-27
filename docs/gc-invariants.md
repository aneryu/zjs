# GC invariants

Rules the current collector holds and a change must either preserve or
consciously replace. Every entry cites where it lives so it can be re-read
against the code rather than trusted from here. The previous cycle-collector
and RC-migration accounts live in git history; this file is the current
contract.

## Ownership is all-tracing

The collector is a generational (sticky mark bit) stop-the-world tracer
(`src/core/gc_trace_stw.zig`), non-moving except for the opt-in copying
nursery (`ZJS_GC_NURSERY=1`, below). It owns every
`gc.Header` kind. `gc.RefKind` is a `u4` with fourteen values: 0 `object`,
1 `function_bytecode`, 2 `var_ref`, 3 `realm_context`, 4 `module`, 5 `shape`,
6 `string`, 7 `big_int`, 8 `property_storage`, 9 `array_storage`,
10 `payload`, 11 `rope`, 12 `string_buffer`, 13 `symbol` -- the string family joined in S2
(2026-09-03), the dynamic atom table in S3 (2026-09-04), and 8/9/10/11/12 are
the S4-a..S4-c and S2-i additions.

Symbol bodies are separate prefix-carrier leaves, allocated as block cells or
extents. Each owns its inline WTF-8 description and an explicit absence flag;
no String pointer aliases a Symbol body. Atom-id edges shade the Symbol, and
its sweep handshake retires the id or leaves a weak shell. Once materialized,
the atom entry owns no duplicate description bytes. A pending atom may still
own bytes before materialization (including parser-only tables without GC).
Host-pinned Symbol ids and registered Symbols are explicit atom-table roots;
unreferenced unique Symbols are not. Registry identity follows
[ECMA-262 Symbol.for](https://tc39.es/ecma262/multipage/fundamental-objects.html#sec-symbol.for).

No kind carries a reference count any more: `RefCountHeader`/`StringHeader`
and the 4-byte string rc prefix, `headerRefCount`, `gc.retain`/`gc.release`,
the `refCountRemoved` predicate, `AtomTable.dup`/`free`,
`DynamicAtom.ref_count` (80B -> 72B, S3) and the object-side `weakref_count`
(S4-e) are all deleted, and so are `JSValue.dup`/`free` with their 903 / 2966
call sites. Adding either back is a bug, not a safety net. One counter that
is *not* gone and is not a heap count: an `AtomTable` entry keeps
`weakref_count`, the shell counter that lets a WeakRef observe an atom's
death (`atom.zig`).

Shape (S1-a, 2026-09-03) keeps no count at all. `ShapeOwnership.shared` is a
sticky copy-on-write bit set on the second adoption (`Shape.markShared`); an
unshared shape has exactly one holder, so that holder's drop frees it at once
(`shape.Registry.dropUnshared` -- the qjs `js_free_shape` rc→0 leg without the
counter), while a shared shape is left to the sweep. `relocateShape` frees and
re-creates the struct on inline FAM growth, so shapes are shaded
synchronously, never queued.

Additional Realms can share the property records and buckets of completed
intrinsic shapes with predefined keys. Each Shape keeps its own traced
prototype and layout identity. Its physical tail holds a pointer to a native
immutable layout. The layout contains no GC pointers, and the last Shape
releases it. Mutation clones the records into an ordinary inline Shape.

Realm (S1-b, 2026-09-03) keeps no count either. `RealmRef` is a plain traced
pointer; `JSContext.destroy` only drops the host create-ref root provider and
the realm dies in the next major that finds it unreachable (or in
`gc.deinit`). **Realm holders must be traced**: heap holders through their
owner's child edges (FunctionBytecode, native function payload, auto-init
slot, FinalizationRegistry, RealmRecord), native holders through a root
provider (`Job`, module-graph continuation/waiter lists, Atomics.waitAsync
waiters) or a pin. `EventLoop.realm` is borrowed from the
host's live `JSContext`. A new native holder without one of these is a
use-after-free after the next major.

Heap BigInt (S1-c, 2026-09-03) is a leaf on the published non-object list
(`Lists.objects`, an `IntrusiveHeaderList`; qjs `rt->gc_obj_list`): constructors
publish through `addInitializedWithSizeNoFail` (`BigInt.register`),
`cycleMarkHeader`/`isTracerOwned` accept it as an ordinary heap reference
(`Tag.big_int` = −4), and the doomed pass has a `.big_int` arm. Parser constant-pool literals are allocated
**reserved** (`createFromOwnedReserved`: on no list, neither marked nor
swept) and registered when their FunctionBytecode is published; a builder
that dies first destroys them by hand (`destroyIfReservedValue`). The qjs
rc==1 in-place BigInt add is gone with the count.

Since 2026-11-15 an inline BigInt whose wrapper and limbs fit a block cell
(at most 1135 limbs with the current 9136-byte top class) is a block cell of
kind 7 instead (`BigInt.createInlineUninitialized` via `createStringCellAccounted`):
no list link, no condemnation, reclaimed by the block bitmap like any leaf
cell, with no finalizer bit because it owns nothing outside the cell. BigInt
is therefore a dual carrier like Object (`kindIsBlockCellKind`, catalog
`.block_slab_or_standalone`, but not a prefix carrier and not extent-capable):
external, parser-reserved and oversized BigInts keep the list carrier and the
`header` link word above. An unpublished block cell is free to any sweep, so
the inline creators publish (`register`) before anything can collect, and the
parser's reserved literals must stay on `createCell`. The cell is charged its
whole class (`accountedAllocationSize`), which is what the bitmap reclaim
discharges; teardown returns survivors through
`string.destroyAllStringCarriersForDeinit`.

Property storage, array storage, a-class payloads and the extensible string
tail buffer (kinds 8 / 9 / 10 / 12) are GC cells of their own since
S4-b/S4-c/S2-i. Each has exactly one mint funnel
(`Registry.createStorageCellPublished`, `Object.createPropertyStorageCell`,
`Object.mintPayloadCell`), is a leaf, has no destructor, and is kept alive
only by its owner's edge: `storageCell(prop_values)` at the top of
`tracePropertyEdgesFallible`, `storageCell(payload)` before the payload
switch in `Object.traceChildEdgesFallible` (plus `storageCell(aux)` on the
bytecode arm), and a rope's edge to its tail buffer
(S4-b / S4-c). Three rules come with them:

- **Mint and install must be adjacent.** A bare cell in hand is unrooted
  under a precise scan and any allocation in between can collect it. Where
  two cells are minted for one object, both `requestGCForAllocation` calls
  move ahead of the first mint (S4-c).
- **Growth does not free the old cell**; the old one is left to the sweep,
  and the install is hoisted ahead of the allocating reserve
  (`ensurePropertyCapacity`).
- **Bulk writes remember the owner** (`rememberOwnerForBulkWrite`):
  `Shape.compactProperties`, `Object.ensurePropertyCapacity`,
  `Object.adoptDenseArrayElementsAssumingEmpty`.

The one deliberate exception is
`initRegExpMatchArrayDenseElementsFromValue`, which keeps a native scratch
buffer because its fill loop allocates on every step and a bare cell has no
precise root there.

The `slots2_payloads` side table is gone (S4-c): an object with inline
property slots (two or four, `Object.inlineCapacity`) that gains a payload
spills them to a `.property_storage` cell instead, and
`verifyObjectPropertyStorageLayouts` audits the invariant "inline slots and
payload implies non-inline properties".

## Edge enumeration authority

The authority trace lives beside the data it describes:
`Object.traceChildEdgesFallible` (`object.zig`) for objects, and the
per-kind `traceChildEdges*` for shape, realm and module, dispatched from
`traceHeaderEdges` (`gc_trace_stw.zig`). There are no separate hot-arm
copies any more (the rc-era `object_gc.zig` hot arms were test-only and are
removed by S0). **Adding an edge means updating the authority and the
representation snapshot; a value kind that becomes tracer-owned must appear
in the authority's visitor in the same commit that makes the tracer
responsible for it.**

`JSValue.isHeapReference` / `heapReference` use the pure word kernel in
`value_encoding.zig` to classify and extract opaque addresses;
`cycleMarkHeader` remains a compatibility projection. The physical Header
conversion and carrier-kind-checked relocation live in `value_heap_layout.zig`.
Heap addresses must fit 48 bits and be nonzero and 8-byte aligned before
boxing; neither boxing nor relocation may truncate them. Widening the tag set (S1 for BigInt, S2 for strings)
is the moment a kind joins the tracer; nothing else may pre-empt it.

Atoms are edges too. Since S3 the dynamic atom table holds no count, so every
holder of a bare atom id must report it through `visitAtom` from the
authority that owns the holder (shape property atoms, FunctionBytecode names
and var-ref names, module records, and the compile-time `CompileAtomScope`).
Interning an entry and tracing an atom edge both stamp the entry with
the current major epoch. An entry survives the sweep if its stamp matches,
its body is marked, or a host pin is live. A value-symbol edge shades its
body even when interning or an earlier visit already stamped the entry.

## Write barriers

Every store of a heap reference into a published owner goes through
`Registry.generationalBarrierValue(owner, value)` or, for bulk writes,
`rememberOwnerForBulkWrite(owner)` before the stores (`gc.zig`). The barrier
is a generational remember-owner barrier: an old owner that gains a young
target is remembered so the next minor re-traces it.

An unpublished owner (`alloc_info.heap_accounted == false`) must not be
queued or remembered: publication traces its initial edges
(`markPublishedYoungClassified`). Publication order is therefore
"initialise fields, then publish"; a write barrier that fires on an
unpublished owner is a bug in the caller, not in the barrier.

The owner is the object whose trace visits the written slot. A write through
an open closure cell lands in frame storage: while the frame runs that slot is
a root, but once a generator or async frame is parked the slot belongs to the
object named by `cell.value`, so the barrier remembers that object
(`VarRef.slotOwner`), never the cell. Stores made while a realm is still
bootstrapping, or long after it went old (lexical environment, OOM error,
`eval`, class prototypes, unhandled rejections), are ordinary stores into a
traced owner that is not a root once its create-ref is consumed.

A started sync generator, and an async generator body of the realm that
resumes it, keeps its resume shells (`zjs_vm.ResidentGeneratorRun`:
Machine, L0 state, Frame and Stack structs, backtrace and invocation links) in
`GeneratorExecutionState.resident_run`. An async function runs on the same
shells, but only a bounded few keep theirs while suspended
(`max_retained_async_runs`); the others hand them back to the Runtime's spare
slot after every run, with their views cleared. They are traced only while a run is
published through `ActiveInvocation`; while the generator is parked nothing
traces them. Every traced field (Frame, Stack, `vm.return_value`, and the L0
generator root, which a copying minor may have moved) is therefore rewritten
before a run can reach a GC point, and the Machine is drained at every exit.
The execution record releases the shells; a completion that destroys the record
during a run is deferred until the run unwinds
(`finalizeGeneratorExecutionCompletion`).

The barrier fast path is one 8-byte load of the owner's metadata ANDed with
`barrier_gate` (`barrierOwnerSkips`). The two skip bits (`young`,
`remembered`) are the only facts allowed to buy an exit; `comptime` asserts in
`gc.zig` pin their positions.

## Roots

`string.asFlat` projects only a flat-tagged value and cannot allocate or
collect. `string.ensureFlat` accepts registered input/output references,
validates the output before allocation, and commits only on success; input
and output may alias. The rooted rope keeps its graph alive. Ropes, flat
strings and tail buffers currently have stable addresses (nursery allocation
is Object-only); expanding movable kinds must revise that borrow contract.
Flattening acquires the rope's current backing after allocation, because a
reentrant materialization may have replaced and released its tail buffer.
The legacy `asStringBody` / `flattenInfallible` entry still materializes and
may collect; it is not a no-GC projection. It has no engine caller any more
(`tools/check_string_boundaries.py`, part of `zig build test`); it survives
only behind the documented public `Value.asString()` compatibility entry.

`string.appendValueUtf8` streams flat, rope and tail-buffer chunks into native
storage without materializing a GC string. A pending high surrogate crosses
chunk boundaries; lone surrogates keep the existing WTF-8 encoding. The native
buffer may grow or fail with OOM, but this path invokes neither GC nor allocation
probes. String inputs to `toNumberValue` and `toBigIntValue` use this path;
flat Latin1 numbers retain their direct parsing fast path. BigInt parse OOM
must propagate as OOM, independently of invalid-literal SyntaxError.

`runtime.NoGcScope` checks borrowed-view windows in Debug and test builds.
Activate at its final address and deactivate in strict LIFO order, including
error exits. It does not register roots, pin memory, prevent explicit buffer
mutation, or extend lifetimes. Native allocation is allowed. Runtime collection
and polling and direct major/minor entry reject collection requests before
changing collector state; they do not defer or skip the request to conceal a
violation. Runtime teardown also rejects an active
scope. The scope and Runtime link have no storage in non-test Release builds.
`appendValueUtf8` uses this scope while traversing borrowed string leaves.

`ExactValueRoots(N)` owns stack slots registered through a mutable-slice
`ValueRootFrame` in every build. Activate at the final address and deactivate
in strict root-frame LIFO order; an active scope must not move. Its borrowed
`RootedValueRef` / `MutableRootedValueRef` check Runtime, live scope membership
and a non-reused activation generation before accessing a slot. References
expire on deactivation and never extend Runtime lifetime. Registration and
updates do not allocate or collect. These checked registration and setter
operations reject mutation while `gc.hot.collecting` or a root/payload trace window is active; the current collector completes
marking while the mutator is stopped and scans these slots at each collection. Collector slot repair uses
the visitor directly, not the mutator setter. A handle `takeInto` installs the
destination before removing the source, leaving the source intact on failure.

`ValueRootFrame.headers` also registers in every build without allocation.
These roots name stable-address carriers, such as Shapes and FunctionBytecode;
they do not provide relocation or pin movable Objects. Object construction
keeps its provisional Shape in this frame across pre-allocation collection.
Ordinary scalar value/object helpers retain their existing production policy.

Root enumeration, payload mark callbacks and host scheduler trace callbacks
use nested `RootSet` trace windows. Window exit restores the depth even when
a visitor reports failure. Root-provider registration/removal, handle and pin
lifecycle operations, and root-frame linking cannot mutate these populations
inside a trace window. Runtime teardown and collection entry reject reentry;
execution admission rejects JavaScript calls. Collector slot repair remains
legal through the visitor. Callback code must not retain visitor or slot
addresses after returning; these borrowed pointers do not convey ownership.

The generic `gc_visit` protocol requires all edge methods by default. Restricted
diagnostic visitors must explicitly select `.partial`; the production
`Collector` also asserts completeness independently of that policy. This
checks method coverage, not the correctness of each manually enumerated edge.

Linked `Atomics.waitAsync` nodes expose their actual Promise slots. The root
adapter snapshots node pointers under the global waiter mutex, then invokes
visitors after unlocking. Only the owning Runtime may consume or free its
nodes, and those operations reject trace reentry. Foreign notification only
changes completion state under the mutex. Detached nodes are protected by a
mutable-window root and a stable Realm header root throughout queue growth;
the job reads the updated Promise slot after allocation. Failed enqueue
relinks the same node with any repaired slot intact. After successful handoff,
the typed job's Promise field is the authoritative root.

waitAsync completion writes the Promise result and reaction argument through
the ordinary barrier-bearing Object setters. An old Promise storing a newly
allocated result must be remembered before the next minor. Creation and
completion keep values in always-linked exact roots and rederive borrowed
objects after allocation. Result-wrapper property definition temporarily pins
its receiver and heap-valued descriptor input because the current property
API still borrows both across allocation; all failure paths release those pins.

`ValueRootBuffer` (`src/core/roots.zig`) owns a fixed native value array and
its root-provider registration. A successful `initCopy` keeps every element
live until `deinit`; callers do not add a `ValueRootFrame` for this buffer.
Its temporary root protects the source during backing allocation, then the
copy during provider registration, including registration-table growth. The
provider traces slots in the stable backing block, not a pointer into the
movable wrapper. Ownership
may be transferred but must not be duplicated; views expire on `deinit`.
Buffers may be released out of order. Runtime teardown rejects outstanding
buffers before destroying execution or heap state. Borrowed native windows
continue to use scoped frames and require stable source storage.

Precise roots: `Registry.pins` (`PinLedger`), value root frames, active jobs, interpreter
frames and operand stack (`inline_calls.zig` `traceMachine`),
`JSRuntime.traceActiveRoots`, root providers. **In production only container/window
value-root frames are linked** (`core/roots.zig`); scalar `rootValues`/`rootObjects` are compiled
out, and the conservative native stack/register scan (`gc_conservative.zig`)
is the net for every Zig local that holds a heap reference across an
allocation. Until lane R1 lands, deleting or narrowing the conservative scan
is a correctness change, not an optimisation.

The scan covers the mutator only: the registers and the stack from the frame
that entered the collection up (`gc_conservative.beneathMutatorSnapshot`).
Collector frames lie below it and are not read; their locals are not roots,
and some hold heap addresses.

A dead frame leaves its words behind, and the handlers of the tail-call
dispatcher leave theirs in registers. A later frame offers what it has not
overwritten to the scan. Where an out-of-memory error hands control back to
script code, that residue is zeroed first: before the error enters a `catch`
block (`Vm.clearNativeStateBeforeNextDispatch`) and after a job that reached
the heap limit (`jobs.runCheckpointStep`). Frames that stay live across the
failure keep whatever they hold.

Conservative candidates are validated through the address registry and the
block geometry; a candidate is never dereferenced before validation. A kind
that becomes tracer-owned must be resolvable by that path (block cell or
registered extent) from the same commit. Nursery pages come from their own
allocator and are not in the registry: a candidate inside a nursery page is
resolved by walking that bump page, and only published, unforwarded residents
are offered (`forEachNurseryCandidateAt`). Every page so named is retained
before anything is evacuated.

The interpreter's pending call window (`stack.PendingCallRegion`) is judged
live by Stack identity and top position, and that test cannot tell a
finished call from a live one: a top can return to the same slot later. So
the window ends when the call does -- every Entry retirement
(`Machine.endPendingCallRegion`) and every caught exception
(`deliverCatchable`) clears it -- and a host callback that re-enters the same
Machine mid-push (`ctx.callFunction` from a weak-handle callback or the
interrupt handler) runs inside a `NativeBoundaryScope` that saves and
restores the outer site's window. A native algorithm that keeps one scope
open across its callbacks (`call_runtime.BoundarySession`) restores the
window after every callback (`NativeBoundaryScope.settle`), not only when the
session closes, so a collection between two callbacks reads the outer site's
window and never a finished callback's.

R1-a/c/d narrowed but did not close the precise-root gap: of the six
attributable windows only the regexp match array was a genuine missing root,
plus one real bug (a publishing-shape root frame deactivated too early); the
rest is LLVM stack-slot residue and callee-saved spill in the *caller*, which
no added root frame fixes. The R3 census therefore cannot be used as an R1
worklist.

`host_pins` on an atom entry is the ABI-side root the tracer cannot see
(`AtomTable.pinForHost`/`unpinForHost`). A native holder without a pin, a root provider or a
traced owner edge is a use-after-free after the next major.

Membership lists are not roots: `contexts.live_head`, `contexts.constructing_head`
and the root-provider table answer "which runtime owns this", not "is this
alive" (`runtime.zig`). A realm is a root only while its host create-ref is
unconsumed.

**Owner is the object whose trace visits the slot, not the object the
caller happens to hold.** A realm's lazily filled slots (initial shapes,
class prototypes, `cached_values[]`, cached function/promise protos) are
traced from the realm header; barriering the global object instead leaves
the realm old and unremembered and the next minor condemns the young value
(TGC S0 found this through `Object.setCachedRealmValue`). Barrier only
published owners: an unpublished realm remembered mid-construction gets its
uninitialised fields traced.

## Weak semantics

There are no husks. S4-e deleted `lifetime.trace.flags.husk`,
`headerIsReclaimableWeakHusk`, `destroyDeadWeakHusk` and the husk case of
`Block.forgetDoomedCell`: weak liveness is decided by mark bits at the end of
every collection, minor and major (`processWeak`), and the weak-id map is then the *whole* liveness
test -- `liveObjectFromWeakIdentity` resolves an id iff the object is still
registered. Two rules follow (`runtime.zig` `registerWeakObjectIdentity` /
`gc_weak.takeObject`; S4-e):

- the id is handed back inside the same destruction that frees the struct,
  before `unregisterObjectWithBytes`, so the map never names a corpse for
  even one poll;
- an object handed a weak identity keeps `needs_finalizer` set. Retracting
  the bit would strand a `weak.object_ids` / `weak.id_objects` pair naming
  freed memory, which is a resurrection, not a leak.

`visitWeakCollectionEntry` stays a no-op in the mark visitor: marking a weak
edge would promote it to a strong one. Clearing is a separate phase
(`processWeak`) that runs at the end of every collection.

## Major pacing

When the initial threshold is below the small-heap headroom, a first minor
can answer a crossing. At a later crossing, if another minor finishes before
any major has completed, a major measures the live set and sets the normal
growth threshold. This bounds repeated young collections on compact realms.

After a major, `resetGrowthThreshold` (`gc_registry_diagnostics.zig`) sets
the next threshold to `max(factor * live, live + small_heap_major_headroom_bytes)`.
The factor is 2.0, and cycle peak/live is held at 2.0 (the §1.3 cap, owner
2026-08-29). From 2026-11-16 to 2026-11-23 a live heap of 32 MiB or more grew
by 2.5 instead (splay -6.5% and json-parse-inspector -8.6% in time, +22% peak
RSS on both); the owner's goal since is memory at QuickJS's level, and the
tier is gone: over 56 JetStream cases time +0.4% and peak RSS -0.5% in the
mean, all of it in three cases -- splay 326 -> 252 MB for +17% time (0.92x
QuickJS), threejs 492 -> 367 MB for +4.5%, json-parse-inspector 130 -> 116
MB for +3%.

The rule is the upper bound. From 2026-11-23 `completeMajor` hands its
threshold to the pacer (`gc_pacer.zig`), which lowers it from what the cycle
just closed cost and returned: the headroom at which the next major would
take a target share of the time (3% after a major that freed under a tenth of
the account, 10% after one that freed a third or more, linear between),
changed by at most a factor of four per cycle, never under the small-heap
floor, and never under the largest account a major has started from (memory
already used). Measured on the 26 memory-heavy JetStream cases: peak RSS -7%,
time +0.7%; typescript-octane no longer ratchets (254-427 MB from run to run
became 150-230). The pacer reads `gc.schedulingNanos()` twice a major, so the
collection schedule depends on the machine; it is off in test builds
(`Pacer.enabled`), where thresholds stay a function of the heap alone.

External allocations (`reportExternalAlloc`: ArrayBuffer and typed-array
backing) also add `external_weight * bytes` of allocation debt, and a major is
requested once the debt reaches `Registry.majorDebtThreshold`: the policy
floor (`major_debt_threshold`: 16 MB from 2026-11-23, i.e. 2 MiB allocated;
64 MB before, which let gaussian-blur hold 11.6 MB of dead image buffers over
a 0.7 MB heap) or, from 2026-11-16, `external_weight *
live / 2` if larger (owner GC pacing decision). The fixed floor alone had a
large heap pay a whole-heap trace per 8 MB of external churn: babylonjs-scene
ran 36 of its 38 majors on debt at 60-150 MB live, and is 21% faster scaled,
with peak RSS within +4.4% on every measured case.
`Policy.major_debt_scales_with_live_heap = false` restores the absolute rule.

## Minor collections

A minor clears marks on young objects only, re-seeds all roots (precise and
conservative), traces from the remembered set, and sweeps `alloc & ~mark`
within young blocks and young extents (`collectMinor`,
`gc_trace_stw.zig`). Old objects keep their marks between majors, which is
what makes the remembered set sufficient. Survivors are promoted after one
minor; there is no aging.

Nursery residents are on no list; the nursery is their membership. Both
collection kinds therefore clear their header-epoch marks by walking the
nursery pages (`clearNurseryMarks`); a resident kept in place on a retained
page would otherwise read as already traced and lose its young storage and
children. A resident a collection finds dead is finalized if needed and then
tombstoned (`heap_accounted` cleared): its page may be retained for a
neighbour, and neither a stale native word nor the next corpse walk may treat
it as live again.

Minors run `processWeak` after their ephemeron fixed point, like majors: a
WeakRef / FinalizationRegistry / WeakMap referent that died young is cleared
by the minor that reclaims it. A minor may not run while a major's retirement
is not `clean` (`minorsAllowed`). Every collection destroys what it condemned
before it returns, so the morgue is empty outside a collection.

**Trace-coupled retirement: one mark claim owes one retirement** (S4-i).
`beginMinorRetirement()` opens the window *before any shade*, symmetrically
with the two majors, because three entries claim a mark without going
through the frontier -- `Collector.storageCell`'s leaf claim (S4-g),
`shadeExact`'s synchronous shape/realm arm, and `seedRoots`'s
construction-root arm -- and all three fire during root seeding or the
remembered walk, i.e. before a frontier-coupled window would exist. The one
exception is `traceRememberedOwner`, which calls `traceHeaderEdges` rather
than `traceHeader`: it is the only entry that does **not** claim a mark, so
it is the only one that must not retire. `drain` cannot repair a missed
retirement, because both shade entries return early on `headerMarked`.

The failure this contract prevents is not a leak: a claim that retires
nothing leaves a young, listless, uncensused *live* cell; `closeYoungGeneration`
pulls the young structures out from under it, the next minor's whole-block
`clearYoungBlockMarksStw` (which does not filter by the young bit) clears its
mark, and `alloc & ~mark` condemns it while it is alive -- observed as
`TypeError: not a function` and SIGSEGV in ReleaseFast raytrace
(S4-i).

`young_trigger_count` (S4-f) is the minor *trigger* population and excludes
owned storage cells (`kindIsOwnedStorageCell` = kinds 8/9/10/12);
`young_count` keeps its population meaning, the invariant checks count both,
and the stress arm still triggers on `young_count`.

Young symbol bodies are a **minor-only** root: `AtomTable.young_symbol_atoms`
holds ids (so a retired or unbound entry simply stops reporting),
`traceYoungSymbolBodies` reports them under `Collector.minor_mode`, and the
two promotion points clear the list. An old shape holds a young body through
a bare atom id, which no remembered record covers; hanging the list on the
major root set instead delays a holder-less symbol's death by a full cycle
(67 tests red).

A minor ends by publishing hot blocks back to the allocator in bounded
rounds: `Heap.publishCompletedHotBlocksSlice` after `clearYoungBlocks`, with
`minor_hot_publish_superblock_budget = 8` and `Block.Flags.hot_rejected`
caching `openBlock`'s "no run of >= 64 free cells" verdict. Before S4-f,
publication happened only at the end of a major's teardown, so holes punched
by minors never came back: regexp held 187.6 MB committed against ~5 MB live
(36.9x), and the fix took maxrss 188 -> 23 MB
(S4-f).

## Death side

Condemnation happens at major finish from the block bitmaps
(`snapshotAllDoomed`) and the non-block lists, and at minor finish within
young blocks and extents. **The condemned predicate is a stamp, not a flag**:
S4-h retired `cycle_visited` and made `lifetime.mark_epoch`'s reserved value
`condemned_mark_epoch = 0xffff` the third state
(`gc.stampHeaderCondemned` / `gc.headerCondemned`; 4 write sites, 20 read
sites). It is sound because condemned and marked are mutually exclusive by
construction, `advanceHeaderMarkEpoch` scrubs at `0xfffe` so the reserved
value is never a live epoch (`headerMarked` is false for any corpse of any
kind), and for block cells and extents that field was dead storage anyway.
The doomed bitmap is *not* a usable predicate: the drain clears it as it
goes and the next `snapshotDoomed` overwrites it wholesale
(S4-h).

Destruction is not per corpse any more. Ordinary object death is a bitmap
operation: the sweep walks only `doomed & needs_finalizer`
(`Block.takeDoomedFinalizerCell`), and the rest of the population is
reclaimed by `Registry.reclaimDoomedBlock` -> `Heap.reclaimDoomedCells` with
block-level accounting (`popcount(dead - finalizing) x (cell_size -
prefix)`). `destroyPlainObjectFast`, the eleven a-class `destroy*Payload`
arms and `destroyArrayElements` are deleted; the deletion probe reads 0
plain-object destructor calls over 5.49M reclaimed objects and cells
(S4-d/S4-e).

`needs_finalizer` is set at construction and is lifetime-sticky (D-S4-4). It
covers the b/c classes only: external buffers, typed-array view chains,
WeakRef / WeakMap / WeakSet / FinalizationRegistry, iterators
holding a live collection cursor, generators with open cells, dynamic and
host/plugin payloads, and anything handed a weak identity. It lives in
`BlockFlags` and in a **fourth per-block bitmap** (`Block.finalizerBits`,
alongside alloc / mark / doomed, offset-derived so `Block` stays 112B);
extents carry a `needs_finalizer` column instead.

There are no two passes. Pass A (resource strip) and Pass B (husk free:
`drainCycleDeferredFreesBudgeted`, `DeferredFreeStack`, the parked-corpse
chain and the block-clustered drain) were deleted in S4-e once both of their
reasons had gone -- no refcount decrements during destruction (S1), and no
husk keeping a corpse addressable. What is left is the one-pass release the
string family has used since S2, over the `doomed & needs_finalizer`
population.

## What the gates do and do not cover

- test262 and the unified suite have passed over real collector defects
  before (missing barrier, missing edge). Suite green is not evidence about
  the collector.
- `ZJS_GC_STRESS=1` collects at every safepoint (`=<n>` sets the cadence);
  `ZJS_GC_VERIFY` cross-checks every minor against a full trace (reporting
  `precise` disagreements only); `ZJS_GC_AUDIT` reports live objects holding
  edges into the condemned set (`=fatal` panics). The two checking arms exist
  only in safety builds. S0 wires these into the gates (`test-gc-stress`,
  `test262-stress`).
- `ZJS_GC_NURSERY=1` opts one process into the copying nursery, which stays
  off by default; with it the same suites report moving-mode results
  separately from the default configuration.
- The leak census only sees destroy-side misses.
- `--gc-stats` measures behaviour; numbers there are single-run readings, not
  verdicts.

## Representation

Object layout is the M-cut 64-byte cell with no intrusive link;
non-object kinds keep `TraceHeader.next_non_object`.
The 8-byte `Metadata` prefix and its bit positions are pinned by `comptime`
asserts in `gc.zig` next to the owning structs. The flags byte reached its end
state in S4-h:

```
BlockFlags(u8) = kind:u4 | young(0x10) | finalizing(0x20) | needs_finalizer(0x40) | reserved(0x80)
```

`mark` (S4-a), `is_pinned` (S4-e; the pin ledger was always the authority and
the bit only a cache) and `cycle_visited` (S4-h) are gone, and
`lifetime.flags` -- byte 7 -- is a whole free byte. The free-cell poison
`0x8600_0000` is unchanged; its bit 7 now lands in `reserved` and nobody
reads it, while the condemn stamp lives in the lifetime word which the free
path does not overwrite. Reordering `Object` fields or
`ObjectStorage` remains a representation change with its own measurement
burden, not part of a collector change.
