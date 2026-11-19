//! Core integration tests: gc_stress.
const std = @import("std");
const zjs = @import("zjs");
const core = zjs.core;
const helpers = @import("../harness.zig");
const common = @import("common.zig");
const appendFinalizationRegistryCell = common.appendFinalizationRegistryCell;
const dropGcPtr = common.dropGcPtr;

const appendWeakCollectionEntry = helpers.appendWeakCollectionEntry;

// --- gc stress ---

const bytecode = zjs.bytecode;

const Rng = std.Random.DefaultPrng;

fn bindObjectRoots(slots: []?*core.Object, roots: []*?*core.Object) void {
    for (roots, slots) |*root, *slot| root.* = slot;
}

test "gc stress deterministic tiny heap preserves live roots" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{ .gc_threshold = 1 });
    defer rt.destroy();

    const count = 32;
    var objects: [count]?*core.Object = @splat(null);
    var object_roots: [count]*?*core.Object = undefined;
    bindObjectRoots(&objects, &object_roots);
    var frame = core.runtime.ValueRootFrame{ .objects = &object_roots };
    frame.activate(rt);
    defer frame.deactivate(rt);

    var edge_key = try rt.internAtom("tiny-heap-edge");
    // Creating the first object can collect before any shape owns this key.
    // Atom ids cannot be recovered by conservative stack scanning.
    var atom_roots = core.runtime.rootAtoms(.{&edge_key});
    atom_roots.activate(rt);
    defer atom_roots.deactivate(rt);

    for (&objects, 0..) |*slot, index| {
        slot.* = try core.Object.create(rt, core.class.ids.object, null);
        if (index != 0) {
            try objects[index - 1].?.defineOwnProperty(
                rt,
                edge_key,
                core.Descriptor.data(slot.*.?.value(), .all),
            );
        }
    }
    try objects[count - 1].?.defineOwnProperty(
        rt,
        edge_key,
        core.Descriptor.data(objects[0].?.value(), .all),
    );
    // Baseline after a sweep: shapes the objects transitioned away from are
    // tracer-owned garbage until collected, and must not count as "live".
    _ = try rt.forceGC(null);
    const live_with_cycle = rt.gc.liveCount();
    try std.testing.expect(live_with_cycle >= count);

    // Keep objects[0] as the named external root and drop the other
    // construction retains. The cycle through objects[0] keeps the rest.
    for (objects[1..]) |*slot| {
        slot.* = null;
    }
    _ = try rt.forceGC(null);
    try std.testing.expectEqual(live_with_cycle, rt.gc.liveCount());

    objects[0] = null;
    _ = try rt.forceGC(null);
    try std.testing.expectEqual(@as(usize, 0), rt.gc.liveCount());
    try std.testing.expect(rt.gc.stats.cycle_gc_count > 1);
    try std.testing.expectEqual(@as(usize, 0), rt.atoms.atom_audit_stale_edge);
}

test "gc stress deterministic object cycles are reclaimed" {
    var prng = Rng.init(0x7a6a_6763_0001);
    const random = prng.random();

    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const count = 128;
    var objects: [count]?*core.Object = @splat(null);
    var object_roots: [count]*?*core.Object = undefined;
    bindObjectRoots(&objects, &object_roots);
    var frame = core.runtime.ValueRootFrame{ .objects = &object_roots };
    frame.activate(rt);
    defer frame.deactivate(rt);
    var external_alive: [count]bool = @splat(true);

    for (&objects) |*slot| {
        slot.* = try core.Object.create(rt, core.class.ids.object, null);
    }

    const edge_key = try rt.internAtom("stress-edge");

    for (objects) |obj| {
        const target_index = random.uintLessThan(usize, objects.len);
        const target = objects[target_index].?;
        try obj.?.defineOwnProperty(rt, edge_key, core.Descriptor.data(target.value(), .all));
    }

    for (&objects, 0..) |*slot, index| {
        if ((index % 3) == 0) {
            slot.* = null;
            external_alive[index] = false;
        }
    }

    for (&objects, 0..) |*slot, index| {
        if (external_alive[index]) {
            slot.* = null;
        }
    }

    _ = try rt.forceGC(null);
    try std.testing.expectEqual(@as(usize, 0), rt.gc.liveCount());
}

test "gc stress weak map preserved key keeps value alive" {
    var prng = Rng.init(0x7a6a_6763_0002);
    const random = prng.random();

    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const weakmap = try core.Object.create(rt, core.class.ids.weakmap, null);
    const count = 16;
    const preserved_index = random.uintLessThan(usize, count);
    var keys: [count]?*core.Object = @splat(null);
    var values: [count]?*core.Object = @splat(null);
    var key_roots: [count]*?*core.Object = undefined;
    var value_roots: [count]*?*core.Object = undefined;
    bindObjectRoots(&keys, &key_roots);
    bindObjectRoots(&values, &value_roots);
    var weakmap_slot: ?*core.Object = weakmap;
    var live_roots = core.runtime.rootObjects(.{&weakmap_slot});
    live_roots.activate(rt);
    defer live_roots.deactivate(rt);
    var key_frame = core.runtime.ValueRootFrame{ .objects = &key_roots };
    key_frame.activate(rt);
    defer key_frame.deactivate(rt);
    var value_frame = core.runtime.ValueRootFrame{ .objects = &value_roots };
    value_frame.activate(rt);
    defer value_frame.deactivate(rt);

    for (&keys, &values) |*key_slot, *value_slot| {
        key_slot.* = try core.Object.create(rt, core.class.ids.object, null);
        value_slot.* = try core.Object.create(rt, core.class.ids.object, null);
    }

    for (keys, values) |key, value| {
        try appendWeakCollectionEntry(rt, weakmap, key.?, value.?.value());
    }
    for (&values) |*slot| slot.* = null;

    for (&keys, 0..) |*slot, index| {
        if (index != preserved_index) {
            slot.* = null;
        }
    }

    _ = try rt.forceGC(null);
    try std.testing.expectEqual(@as(usize, 1), weakmap.weakCollectionEntries().len);
    // Shapes are GC objects now: weakmap + preserved key + value share
    // one live empty root shape.
    try std.testing.expectEqual(@as(usize, 4), rt.gc.liveCount());

    weakmap_slot = null;
    keys[preserved_index] = null;
    _ = try rt.forceGC(null);
    try std.testing.expectEqual(@as(usize, 0), rt.gc.liveCount());
}

test "gc stress weak map dead cyclic keys clear values" {
    var prng = Rng.init(0x7a6a_6763_0003);
    const random = prng.random();

    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const weakmap = try core.Object.create(rt, core.class.ids.weakmap, null);
    const count = 24;
    var keys: [count]?*core.Object = @splat(null);
    var values: [count]?*core.Object = @splat(null);
    var key_roots: [count]*?*core.Object = undefined;
    var value_roots: [count]*?*core.Object = undefined;
    bindObjectRoots(&keys, &key_roots);
    bindObjectRoots(&values, &value_roots);
    var weakmap_slot: ?*core.Object = weakmap;
    var live_roots = core.runtime.rootObjects(.{&weakmap_slot});
    live_roots.activate(rt);
    defer live_roots.deactivate(rt);
    var key_frame = core.runtime.ValueRootFrame{ .objects = &key_roots };
    key_frame.activate(rt);
    defer key_frame.deactivate(rt);
    var value_frame = core.runtime.ValueRootFrame{ .objects = &value_roots };
    value_frame.activate(rt);
    defer value_frame.deactivate(rt);

    for (&keys, &values) |*key_slot, *value_slot| {
        key_slot.* = try core.Object.create(rt, core.class.ids.object, null);
        value_slot.* = try core.Object.create(rt, core.class.ids.object, null);
    }

    const self_key = try rt.internAtom("stress-weak-dead-self");
    const peer_key = try rt.internAtom("stress-weak-dead-peer");

    for (keys, values) |key, value| {
        try key.?.defineOwnProperty(rt, self_key, core.Descriptor.data(key.?.value(), .all));
        const peer = keys[random.uintLessThan(usize, keys.len)].?;
        try key.?.defineOwnProperty(rt, peer_key, core.Descriptor.data(peer.value(), .all));
        try appendWeakCollectionEntry(rt, weakmap, key.?, value.?.value());
    }
    for (&values) |*slot| slot.* = null;

    for (&keys) |*slot| {
        slot.* = null;
    }
    try std.testing.expectEqual(@as(usize, count), weakmap.weakCollectionEntries().len);

    _ = try rt.forceGC(null);
    try std.testing.expectEqual(@as(usize, 0), weakmap.weakCollectionEntries().len);
    // The live weakmap keeps its empty root shape alive.
    try std.testing.expectEqual(@as(usize, 2), rt.gc.liveCount());

    weakmap_slot = null;
    _ = try rt.forceGC(null);
    try std.testing.expectEqual(@as(usize, 0), rt.gc.liveCount());
}

test "gc stress finalization registry dead target queues pending job" {
    var prng = Rng.init(0x7a6a_6763_0004);
    const random = prng.random();

    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    var ctx = try core.JSContext.create(rt, .{});
    var ctx_alive = true;
    defer if (ctx_alive) ctx.destroy();

    const cleanup = try core.Object.create(rt, core.class.ids.object, null);
    const registry = try core.Object.createFinalizationRegistry(rt, ctx, null);
    var cleanup_slot: ?*core.Object = cleanup;
    var registry_slot: ?*core.Object = registry;
    var live_roots = core.runtime.rootObjects(.{ &registry_slot, &cleanup_slot });
    live_roots.activate(rt);
    defer live_roots.deactivate(rt);
    registry.finalizationRegistryCleanupCallbackSlot().* = cleanup.value();

    var target = try core.Object.create(rt, core.class.ids.object, null);
    var target_value = target.value();
    const self_key = try rt.internAtom("stress-finalization-target-self");
    try target.defineOwnProperty(rt, self_key, core.Descriptor.data(target_value, .all));

    var held = try core.Object.create(rt, core.class.ids.object, null);
    const held_key = try rt.internAtom("stress-finalization-held");
    try held.defineOwnProperty(rt, held_key, core.Descriptor.data(core.JSValue.int32(@intCast(random.intRangeLessThan(i16, 1, 2048))), .all));

    try registry.appendFinalizationRegistryCell(
        rt,
        target_value,
        held.value(),
        core.JSValue.undefinedValue(),
    );
    dropGcPtr(&held);
    target_value = core.JSValue.undefinedValue();
    dropGcPtr(&target);

    const collected = try rt.forceGC(null);
    try std.testing.expectEqual(@as(usize, 3), collected.freed_objects);
    // `processWeak` enqueues the cleanup in the same collection that unreaches
    // the target.
    try std.testing.expectEqual(@as(usize, 1), rt.job_queue.countKind(.finalization));
    // The cell stays in [[Cells]], target released, until its job takes it
    // (so `unregister` can still cancel the callback).
    const cells = registry.finalizationRegistryCells();
    try std.testing.expectEqual(@as(usize, 1), cells.len);
    try std.testing.expectEqual(core.object.FinalizationRegistryCellState.queued, cells[0].state);
    try std.testing.expectEqual(@as(?usize, null), cells[0].target_identity);
    // cleanup + registry + held object + construction realm, plus the shared root shape and the
    // held object's one-property transition shape.
    try std.testing.expectEqual(@as(usize, 7), rt.gc.liveCount());

    rt.job_queue.discardKind(.finalization);
    registry_slot = null;
    cleanup_slot = null;
    ctx.destroy();
    ctx_alive = false;
    dropGcPtr(&ctx);
    _ = try rt.forceGC(null);
    try std.testing.expectEqual(@as(usize, 0), rt.gc.liveCount());
}

test "gc stress function bytecode constant pool object cycles are reclaimed" {
    var prng = Rng.init(0x7a6a_6763_0006);
    const random = prng.random();

    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const count = 17;
    const step = 1 + random.uintLessThan(usize, count - 1);
    var functions: [count]?*core.Object = @splat(null);
    var captured: [count]?*core.Object = @splat(null);
    var function_roots: [count]*?*core.Object = undefined;
    var captured_roots: [count]*?*core.Object = undefined;
    bindObjectRoots(&functions, &function_roots);
    bindObjectRoots(&captured, &captured_roots);
    var function_frame = core.runtime.ValueRootFrame{ .objects = &function_roots };
    function_frame.activate(rt);
    defer function_frame.deactivate(rt);
    var captured_frame = core.runtime.ValueRootFrame{ .objects = &captured_roots };
    captured_frame.activate(rt);
    defer captured_frame.deactivate(rt);

    for (&functions, &captured) |*function_slot, *captured_slot| {
        const function = try core.Object.create(rt, core.class.ids.bytecode_function, null);
        const captured_obj = try core.Object.create(rt, core.class.ids.object, null);
        const fb = try bytecode.FunctionBytecode.createFixture(rt, .{ .cpool_count = 1 });
        fb.cpoolSlice()[0] = captured_obj.value();
        fb.publishFixtureNoFail(rt);

        try function.setFunctionBytecodeValue(rt, core.JSValue.functionBytecode(&fb.header));
        function_slot.* = function;
        captured_slot.* = captured_obj;
    }

    const function_key = try rt.internAtom("stress-bytecode-function");
    for (captured, 0..) |captured_obj, index| {
        const target_index = (index + step) % count;
        try captured_obj.?.defineOwnProperty(rt, function_key, core.Descriptor.data(functions[target_index].?.value(), .all));
    }

    for (&functions) |*slot| {
        slot.* = null;
    }
    for (&captured) |*slot| {
        slot.* = null;
    }

    _ = try rt.forceGC(null);
    try std.testing.expectEqual(@as(usize, 0), rt.gc.liveCount());
}

test "a crossing minor that leaves less than a quarter of the small-heap headroom defers to the major" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const budget = &rt.gc.heap_budget;
    const saved_bytes = budget.bytes;
    const saved_threshold = budget.gc_threshold;
    defer {
        budget.bytes = saved_bytes;
        budget.gc_threshold = saved_threshold;
    }
    const reserve = core.gc.small_heap_major_headroom_bytes / 4;
    budget.gc_threshold = 8 * core.gc.small_heap_major_headroom_bytes;

    // Over the threshold: the major runs, as before.
    budget.bytes = budget.gc_threshold + 1;
    try std.testing.expect(core.gc_driver.crossingMinorLeftTooLittleRoom(rt));
    // Back under it by less than the reserve: still the major's turn.
    budget.bytes = budget.gc_threshold - (reserve - 1);
    try std.testing.expect(core.gc_driver.crossingMinorLeftTooLittleRoom(rt));
    budget.bytes = budget.gc_threshold;
    try std.testing.expect(core.gc_driver.crossingMinorLeftTooLittleRoom(rt));
    // The reserve itself, or more, answers the crossing with the minor.
    budget.bytes = budget.gc_threshold - reserve;
    try std.testing.expect(!core.gc_driver.crossingMinorLeftTooLittleRoom(rt));
    budget.bytes = 0;
    try std.testing.expect(!core.gc_driver.crossingMinorLeftTooLittleRoom(rt));
}

test "a small live set behind a stale threshold is not collected by a minor per sliver" {
    // Rest arrays die young while a slowly promoted remainder eats the
    // headroom the startup major left. Before the crossing rule each later
    // crossing was answered by a minor reclaiming only that sliver.
    // Stress mode collects at every safepoint; the count means nothing there.
    if (core.gc.forensics.stressing()) return error.SkipZigTest;
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();
    const rt = js.runtime;
    const minors_before = rt.gc.generation.stats.minor_collections;
    var output_buffer: [64]u8 = undefined;
    var output = std.Io.Writer.fixed(&output_buffer);
    _ = try js.evalWithOutput(
        \\function f(...a) { return a.length; }
        \\let n = 0; for (let i = 0; i < 300000; i++) n += f(1, 2, 3);
        \\print(n);
    , &output);
    try std.testing.expectEqualStrings("900000\n", output.buffered());
    const minors = rt.gc.generation.stats.minor_collections - minors_before;
    // Measured on this loop: 18 minors with the rule, 122 without it.
    try std.testing.expect(minors < 60);
}

test "forEachCell visits exactly the objectIterator(.all) population in order" {
    // The minor audit walks the heap through `forEachCell`; it must not see a
    // cell less (or more) than the generic iterator it replaced.
    var js = try helpers.TestEngine.init(std.testing.allocator);
    defer js.deinit();
    _ = try js.eval(
        \\globalThis.keep = [];
        \\for (let i = 0; i < 3000; i++) keep.push({ i, s: "s" + i, f: () => i, a: [i, i + 1] });
        \\keep.push("x".repeat(300000), 2n ** 4000n, new Map([[1, 2]]), new Proxy({}, {}), Symbol("q"), new Uint8Array(64));
        \\keep.push(new Function("a", "return a + 1"), class K { #p = 1; m() { return this.#p; } });
        \\for (let i = 0; i < 2000; i++) keep[i] = null;
    );
    const rt = js.runtime;
    const Collect = struct {
        list: *std.ArrayList(*core.gc.Header),
        failed: bool = false,
        fn visit(self: *@This(), h: *core.gc.Header) void {
            self.list.append(std.testing.allocator, h) catch {
                self.failed = true;
            };
        }
    };
    var walked: std.ArrayList(*core.gc.Header) = .empty;
    defer walked.deinit(std.testing.allocator);
    var collect = Collect{ .list = &walked };
    rt.gc.forEachCell(&collect, Collect.visit);
    try std.testing.expect(!collect.failed);
    var iterated: std.ArrayList(*core.gc.Header) = .empty;
    defer iterated.deinit(std.testing.allocator);
    var it = rt.gc.objectIterator(.all);
    while (it.next()) |h| try iterated.append(std.testing.allocator, h);
    try std.testing.expect(iterated.items.len > 5000);
    try std.testing.expectEqualSlices(*core.gc.Header, iterated.items, walked.items);
}
