//! Runtime-owned native allocation and allocation diagnostics.
//! Native allocations never enter GC cell storage or its heap budget.
//! The optional probe preserves test/force-GC observation at opted-in callers.
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const JSRuntime = @import("runtime.zig").JSRuntime;

pub const diagnostic_accounting_enabled = builtin.is_test or builtin.mode == .debug;

/// OOM-injection coverage (v1), gated by `-Dzjs_oom_coverage` (default
/// false; the recording branches below are `comptime`-eliminated so the
/// default build's allocation hot path is unchanged).
///
/// When enabled, every runtime allocation entry point in this file records its
/// caller via `@returnAddress()` into a process-global deduplicated set.
/// `zig build test-oom -Dzjs_oom_coverage=true` reports the number of
/// distinct allocation call sites the OOM corpus reached, giving a
/// comparable coverage figure across corpus changes.
///
/// v1 scope: a raw count of distinct return addresses (no symbolization).
/// Possible evolution: symbolize sites via std.debug.SelfInfo for a
/// human-readable report, track per-site hit counts, capture the direct
/// nativeAllocator container call sites at the backing-allocator
/// vtable instead, and schedule fail-injection toward not-yet-failed sites.
pub const oom_coverage_enabled: bool = build_options.zjs_oom_coverage;

pub const force_gc_on_allocation_enabled: bool = build_options.zjs_force_gc;

/// Whether an ordinary allocation consults the GC threshold at all.
///
/// QuickJS reaches its allocation-threshold GC from exactly one site:
/// `js_trigger_gc(ctx->rt, sizeof(JSObject))` at the top of
/// `JS_NewObjectFromShape`. The allocators underneath it —
/// `js_malloc_rt` / `js_realloc_rt` / `js_mallocz_rt`
/// and the `__js_malloc` family they call — only ever check
/// `malloc_limit`; none of them reads `malloc_gc_threshold`, which is touched
/// exclusively by `js_trigger_gc` itself. Property
/// arrays, bytecode buffers, atom tables and parser scratch
/// therefore carry no per-allocation GC bookkeeping in QuickJS at all.
///
/// zjs mirrors that shape: `JSRuntime.collectBeforeObjectAllocation` is the
/// single production threshold boundary. The condition is level-triggered on
/// the heap budget's `bytes`, and it is recomputed from scratch at that
/// boundary and again at every `pollGC` (`over_threshold` feeds
/// `Registry.shouldRunMajorAt`), so a crossing produced by a non-object
/// allocation is still serviced at the next boundary — exactly as a prop-array
/// `js_malloc` crossing in qjs waits for the next `js_trigger_gc`. Recording a
/// request per allocation adds no scheduling information those boundaries
/// cannot recompute.
///
/// TGC S2-f (3) adds the one deliberate divergence: string bodies are
/// collector carriers under the tracer, not malloc+refcount as in qjs, so
/// `String.createUninitialized` / `allocRopeNode` cross the SAME
/// `collectBeforeObjectAllocation` boundary. That is still one boundary
/// function, not a per-allocation trigger.
///
/// Test builds inject probes through `Budget.probe` to observe allocation
/// events, and force-GC builds must still collect before every allocation, so
/// those comptime modes retain the full per-allocation notify. The heap-limit
/// retry is `Budget.admit`, not this notify. `NoTrigger` allocations skip
/// notify and retry, but GC allocations still enforce `Budget.checkOnly`.
pub const allocation_gc_trigger_enabled: bool = builtin.is_test or force_gc_on_allocation_enabled;

pub const oom_coverage = struct {
    // Plain atomic spinlock: diagnostic instrumentation must not depend on
    // an Io handle (std.Io.Mutex) and contention is negligible (worker
    // threads only).
    var lock_state: std.atomic.Value(bool) = .init(false);
    var sites: std.AutoHashMapUnmanaged(usize, void) = .empty;

    fn lock() void {
        while (lock_state.swap(true, .acquire)) std.atomic.spinLoopHint();
    }

    fn unlock() void {
        lock_state.store(false, .release);
    }

    pub fn record(site: usize) void {
        lock();
        defer unlock();
        // Diagnostic-only bookkeeping: the set grows via page_allocator so
        // it never perturbs engine allocation counts; a failed insert just
        // drops one sample.
        sites.put(std.heap.page_allocator, site, {}) catch {};
    }
};

/// Optional observations, never a production allocator or a heap budget.
pub const AllocationDiagnostics = struct {
    allocated_bytes: usize = 0,
    allocation_count: usize = 0,
    peak_allocated_bytes: usize = 0,
    peak_allocation_count: usize = 0,
    alloc_calls: usize = 0,
    free_calls: usize = 0,
    create_calls: usize = 0,
    destroy_calls: usize = 0,
    /// Failure injection only; production never reads this field.
    limit: ?usize = null,
};

/// Free lists of small native blocks, by size class, in front of the C
/// allocator. A collection releases the payloads of everything it condemned
/// in one burst and the mutator then asks for the same sizes back one at a
/// time; glibc's per-thread cache holds seven blocks per size, so both halves
/// of that cycle ran its consolidating slow paths (a fifth of the cost of
/// `new Map()`, a quarter of creating a generator).
///
/// Only blocks the C allocator itself would have served from `malloc` are
/// kept (alignment up to 16, at most `max_block_bytes`), and only while the
/// Runtime's allocator is the C allocator: a block may then be handed back
/// through any path (`free(3)` does not need the size), and a block that
/// reached us through another path is admitted by its usable size rather
/// than by the length its owner states. Accounting and the diagnostic limit
/// sit above the cache and see requested bytes, exactly as before.
pub const BlockCache = struct {
    pub const class_bytes = 16;
    pub const max_block_bytes = 512;
    pub const class_count = max_block_bytes / class_bytes;
    /// Bytes the cache may hold back from the C allocator.
    pub const max_cached_bytes = 4 << 20;
    pub const supported = builtin.link_libc and builtin.os.tag == .linux;

    heads: [class_count]?*Node = @splat(null),
    cached_bytes: usize = 0,
    enabled: bool = false,

    const Node = struct { next: ?*Node };
    const block_alignment: std.mem.Alignment = .@"16";

    pub fn init(allocator: std.mem.Allocator) BlockCache {
        return .{ .enabled = supported and allocator.vtable == std.heap.c_allocator.vtable };
    }

    inline fn eligible(self: *const BlockCache, byte_count: usize, alignment: std.mem.Alignment) bool {
        return self.enabled and byte_count -% 1 < max_block_bytes and alignment.compare(.lte, block_alignment);
    }

    inline fn classOf(byte_count: usize) usize {
        return (byte_count - 1) / class_bytes;
    }

    inline fn classBytes(class: usize) usize {
        return (class + 1) * class_bytes;
    }

    /// A cached block of `byte_count`'s class, or a fresh one of the class
    /// size. Null when the request is not one the cache serves.
    inline fn take(self: *BlockCache, backing: std.mem.Allocator, byte_count: usize, alignment: std.mem.Alignment, return_address: usize) ?error{OutOfMemory}![*]u8 {
        if (!self.eligible(byte_count, alignment)) return null;
        const class = classOf(byte_count);
        if (self.heads[class]) |node| {
            self.heads[class] = node.next;
            self.cached_bytes -= classBytes(class);
            return @as([*]u8, @ptrCast(node));
        }
        return backing.rawAlloc(classBytes(class), block_alignment, return_address) orelse error.OutOfMemory;
    }

    /// Keep `bytes` for the next request of its class. False when the block
    /// is not one the cache holds (the caller frees it).
    inline fn give(self: *BlockCache, bytes: []u8, alignment: std.mem.Alignment) bool {
        // Comptime: the usable-size query below exists only where the cache does.
        if (!supported) return false;
        if (!self.eligible(bytes.len, alignment)) return false;
        const class = classOf(bytes.len);
        const size = classBytes(class);
        if (self.cached_bytes + size > max_cached_bytes) return false;
        // The stated length is the owner's request; the class promises the
        // rounded size, which a block allocated or resized elsewhere may lack.
        if (std.c.malloc_usable_size(bytes.ptr) < size) return false;
        const node: *Node = @ptrCast(@alignCast(bytes.ptr));
        node.next = self.heads[class];
        self.heads[class] = node;
        self.cached_bytes += size;
        return true;
    }

    /// Return every held block to the C allocator.
    pub fn flush(self: *BlockCache, backing: std.mem.Allocator) void {
        for (&self.heads, 0..) |*head, class| {
            var cursor = head.*;
            head.* = null;
            while (cursor) |node| {
                cursor = node.next;
                backing.rawFree(@as([*]u8, @ptrCast(node))[0..classBytes(class)], block_alignment, @returnAddress());
            }
        }
        self.cached_bytes = 0;
    }
};

/// Production allocations go straight to the host allocator. Debug/test builds
/// interpose only to record diagnostics and inject failures, never to enforce
/// a production-wide native-memory quota or to collect during container growth.
pub fn nativeAllocator(self: *JSRuntime) std.mem.Allocator {
    return nativeAllocatorWithBacking(self, self.allocator);
}

/// Build the facade without reading Runtime storage. The context must be
/// initialized before the first allocation, resize, or free through it.
pub fn nativeAllocatorWithBacking(self: *JSRuntime, backing: std.mem.Allocator) std.mem.Allocator {
    if (comptime !diagnostic_accounting_enabled) return backing;
    return .{ .ptr = self, .vtable = &diagnostic_allocator_vtable };
}

/// Container allocations with the same accounting and probe behavior as
/// alloc/free. Constructing this facade does not read the Runtime context.
pub fn probedAllocator(self: *JSRuntime) std.mem.Allocator {
    return .{ .ptr = self, .vtable = &probed_allocator_vtable };
}

const probed_allocator_vtable: std.mem.Allocator.VTable = .{
    .alloc = probedAlloc,
    .resize = diagnosticResize,
    .remap = diagnosticRemap,
    .free = diagnosticFree,
};

fn probedAlloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
    const self: *JSRuntime = @ptrCast(@alignCast(context));
    const bytes = allocAlignedBytesInternal(self, len, alignment, true) catch return null;
    return bytes.ptr;
}

const diagnostic_allocator_vtable: std.mem.Allocator.VTable = .{
    .alloc = diagnosticAlloc,
    .resize = diagnosticResize,
    .remap = diagnosticRemap,
    .free = diagnosticFree,
};

fn diagnosticAlloc(
    context: *anyopaque,
    len: usize,
    alignment: std.mem.Alignment,
    return_address: usize,
) ?[*]u8 {
    _ = return_address;
    const self: *JSRuntime = @ptrCast(@alignCast(context));
    // Raw library/container allocation is accounted but is not a new GC
    // safepoint. Object creation owns the QuickJS-aligned threshold trigger.
    const allocation = allocAlignedBytesNoTrigger(self, len, alignment) catch return null;
    return allocation.ptr;
}

fn diagnosticResize(
    context: *anyopaque,
    bytes: []u8,
    alignment: std.mem.Alignment,
    new_len: usize,
    return_address: usize,
) bool {
    const self: *JSRuntime = @ptrCast(@alignCast(context));
    if (new_len == bytes.len) return true;
    if (new_len > bytes.len) {
        const growth = new_len - bytes.len;
        checkAllocation(self, growth) catch return false;
    }
    if (!self.allocator.rawResize(bytes, alignment, new_len, return_address)) return false;
    recordResize(self, bytes.len, new_len);
    return true;
}

fn diagnosticRemap(
    context: *anyopaque,
    bytes: []u8,
    alignment: std.mem.Alignment,
    new_len: usize,
    return_address: usize,
) ?[*]u8 {
    const self: *JSRuntime = @ptrCast(@alignCast(context));
    if (new_len == bytes.len) return bytes.ptr;
    if (new_len > bytes.len) {
        const growth = new_len - bytes.len;
        checkAllocation(self, growth) catch return null;
    }
    const remapped = self.allocator.rawRemap(bytes, alignment, new_len, return_address) orelse return null;
    recordResize(self, bytes.len, new_len);
    return remapped;
}

fn diagnosticFree(
    context: *anyopaque,
    bytes: []u8,
    alignment: std.mem.Alignment,
    return_address: usize,
) void {
    _ = return_address;
    const self: *JSRuntime = @ptrCast(@alignCast(context));
    freeAlignedBytes(self, bytes, alignment);
}

fn recordResize(self: *JSRuntime, old_len: usize, new_len: usize) void {
    if (comptime !diagnostic_accounting_enabled) return;
    if (new_len > old_len) {
        self.allocation_diagnostics.allocated_bytes += new_len - old_len;
    } else {
        self.allocation_diagnostics.allocated_bytes -= old_len - new_len;
    }
    updatePeak(self);
}

/// Replace an exact-fit native array with a larger allocation and copy.
/// old_count == 0 means there is no old buffer to free.
pub noinline fn reallocElements(
    self: *JSRuntime,
    old_ptr: [*]u8,
    old_count: usize,
    new_count: usize,
    elem_size: usize,
    alignment: std.mem.Alignment,
) ![]u8 {
    std.debug.assert(new_count > old_count);
    const new_buf = try allocElements(self, new_count, elem_size, alignment);
    const used_bytes = std.math.mul(usize, old_count, elem_size) catch return error.OutOfMemory;
    if (used_bytes != 0) @memcpy(new_buf[0..used_bytes], old_ptr[0..used_bytes]);
    if (old_count != 0) freeAlignedBytes(self, old_ptr[0..used_bytes], alignment);
    return new_buf;
}

const NativeAccounting = enum { alloc, create };

pub inline fn noteAllocDiagnostics(
    self: *JSRuntime,
    comptime kind: NativeAccounting,
) void {
    if (comptime diagnostic_accounting_enabled) {
        self.allocation_diagnostics.allocation_count += 1;
        if (comptime kind == .create) {
            self.allocation_diagnostics.create_calls += 1;
        } else {
            self.allocation_diagnostics.alloc_calls += 1;
        }
        updatePeak(self);
        if (self.opcode_profile) |prof| prof.recordAlloc();
    }
}

pub inline fn noteFreeDiagnostics(self: *JSRuntime, comptime kind: NativeAccounting) void {
    if (comptime diagnostic_accounting_enabled) {
        self.allocation_diagnostics.allocation_count -= 1;
        if (comptime kind == .create) {
            self.allocation_diagnostics.destroy_calls += 1;
        } else {
            self.allocation_diagnostics.free_calls += 1;
        }
    }
}

/// Attempts to resize an existing native allocation through the backing
/// allocator. Returns null when that allocator cannot grow it without a
/// caller-managed copy. Ordinary native memory is not slab-backed.
pub fn remap(self: *JSRuntime, comptime T: type, slice: []T, new_count: usize) !?[]T {
    comptime requireNative(T);
    if (slice.len == 0) return null;
    if (new_count == 0) {
        free(self, T, slice);
        return &.{};
    }
    const old_bytes = std.math.mul(usize, @sizeOf(T), slice.len) catch return error.OutOfMemory;
    const new_bytes = std.math.mul(usize, @sizeOf(T), new_count) catch return error.OutOfMemory;
    if (new_bytes == old_bytes) return slice.ptr[0..new_count];
    if (new_bytes > old_bytes) try checkAllocation(self, new_bytes - old_bytes);
    const alignment = std.mem.Alignment.of(T);
    const old_raw: []u8 = @as([*]u8, @ptrCast(slice.ptr))[0..old_bytes];
    const remapped_ptr = self.allocator.rawRemap(old_raw, alignment, new_bytes, @returnAddress()) orelse return null;
    recordResize(self, old_bytes, new_bytes);
    const new_ptr: [*]T = @ptrCast(@alignCast(remapped_ptr));
    return new_ptr[0..new_count];
}

/// Native byte allocation that notifies the allocation probe;
/// `allocAlignedBytesNoTrigger` is the probe-free form.
pub fn allocAlignedBytes(self: *JSRuntime, byte_count: usize, alignment: std.mem.Alignment) ![]u8 {
    return allocAlignedBytesInternal(self, byte_count, alignment, true);
}

pub fn allocAlignedBytesNoTrigger(self: *JSRuntime, byte_count: usize, alignment: std.mem.Alignment) ![]u8 {
    return allocAlignedBytesInternal(self, byte_count, alignment, false);
}

/// Zero-initialized byte storage owned by the runtime. Release with free(u8).
pub fn allocZeroedBytes(self: *JSRuntime, byte_count: usize) ![]u8 {
    if (comptime oom_coverage_enabled) oom_coverage.record(@returnAddress());
    if (byte_count == 0) return &.{};
    const ptr = try allocRawSlow(self, byte_count, .of(u8), true, .zeroed_bytes);
    return ptr[0..byte_count];
}

fn allocAlignedBytesInternal(self: *JSRuntime, byte_count: usize, alignment: std.mem.Alignment, comptime trigger_gc: bool) ![]u8 {
    if (comptime oom_coverage_enabled) oom_coverage.record(@returnAddress());
    if (byte_count == 0) return &.{};
    const ptr = try allocRawSlow(self, byte_count, alignment, trigger_gc, .alloc);
    return ptr[0..byte_count];
}

/// Native backing allocation with optional diagnostic limit and probe.
/// `@returnAddress()` stays in this noinline frame so each caller remains its own rawAlloc site.
noinline fn allocRawSlow(self: *JSRuntime, byte_count: usize, alignment: std.mem.Alignment, comptime trigger_gc: bool, comptime kind: enum { alloc, create, zeroed_bytes }) ![*]u8 {
    try checkAllocation(self, byte_count);
    if (comptime trigger_gc) self.gc.noteAllocationProbe(byte_count);
    // calloc can leave fresh pages untouched. Only use it for byte-aligned
    // allocations owned by libc and too large for the runtime's block cache.
    const ptr: [*]u8 = if (kind == .zeroed_bytes and builtin.link_libc and
        byte_count > BlockCache.max_block_bytes and self.allocator.vtable == std.heap.c_allocator.vtable)
        @ptrCast(std.c.calloc(1, byte_count) orelse return error.OutOfMemory)
    else blk: {
        const bytes = if (self.block_cache.take(self.allocator, byte_count, alignment, @returnAddress())) |block|
            try block
        else
            self.allocator.rawAlloc(byte_count, alignment, @returnAddress()) orelse return error.OutOfMemory;
        if (kind == .zeroed_bytes) @memset(bytes[0..byte_count], 0);
        break :blk bytes;
    };
    creditAlloc(self, byte_count);
    noteAllocDiagnostics(self, if (kind == .create) .create else .alloc);
    return ptr;
}

pub noinline fn freeAlignedBytes(self: *JSRuntime, bytes: []u8, alignment: std.mem.Alignment) void {
    if (bytes.len == 0) return;
    noteFreeDiagnostics(self, .alloc);
    debitAlloc(self, bytes.len);
    if (self.block_cache.give(bytes, alignment)) return;
    self.allocator.rawFree(bytes, alignment, @returnAddress());
}

pub fn hasOutstandingAllocations(self: *const JSRuntime) bool {
    if (comptime diagnostic_accounting_enabled) {
        return self.allocation_diagnostics.allocated_bytes != 0 or self.allocation_diagnostics.allocation_count != 0;
    }
    return self.allocation_diagnostics.allocated_bytes != 0;
}

/// Debug/test failure-injection cap on diagnostic allocation bytes. This is
/// not the JS heap limit; enforcement is absent when diagnostics are disabled.
pub fn setLimit(self: *JSRuntime, limit: ?usize) void {
    self.allocation_diagnostics.limit = limit;
}

/// Diagnostic failure-injection check used by native and GC allocation routes.
/// The JS heap limit is enforced separately by admitHeapCharge.
pub fn checkAllocation(self: *JSRuntime, bytes: usize) !void {
    if (comptime !diagnostic_accounting_enabled) return;
    const limit = self.allocation_diagnostics.limit orelse {
        @branchHint(.likely);
        return;
    };
    const next = std.math.add(usize, self.allocation_diagnostics.allocated_bytes, bytes) catch return error.OutOfMemory;
    if (next > limit) return error.OutOfMemory;
}

/// Sample the lifetime account high-water at a collection boundary.
///
/// Per-allocation peak tracking is Debug/test-only (`updatePeak` under
/// `diagnostic_accounting_enabled`) because a RMW per allocation is the
/// kind of tax this allocator exists to avoid. This historical field is a
/// cheap lifetime diagnostic, not §1.3's cycle peak: allocations continue
/// while an incremental major is open. GC cycle peaks are tracked separately
/// by heap_budget, using the same bytes as the production heap budget.
pub fn samplePeakAtCollection(self: *JSRuntime) void {
    if (comptime !diagnostic_accounting_enabled) return;
    updatePeak(self);
}

fn updatePeak(self: *JSRuntime) void {
    if (comptime !diagnostic_accounting_enabled) return;
    self.allocation_diagnostics.peak_allocated_bytes = @max(self.allocation_diagnostics.peak_allocated_bytes, self.allocation_diagnostics.allocated_bytes);
    self.allocation_diagnostics.peak_allocation_count = @max(self.allocation_diagnostics.peak_allocation_count, self.allocation_diagnostics.allocation_count);
}

pub inline fn creditAlloc(self: *JSRuntime, bytes: usize) void {
    if (comptime diagnostic_accounting_enabled) self.allocation_diagnostics.allocated_bytes +%= bytes;
}

pub inline fn debitAlloc(self: *JSRuntime, bytes: usize) void {
    if (comptime diagnostic_accounting_enabled) self.allocation_diagnostics.allocated_bytes -%= bytes;
}

fn requireNative(comptime T: type) void {
    if (@typeInfo(T) == .@"struct" and @hasDecl(T, "gc_kind_tag"))
        @compileError("GC cells must be allocated and released through Registry");
}

/// Returns native memory; release through free or the same Runtime allocator.
pub inline fn alloc(self: *JSRuntime, comptime T: type, count: usize) ![]T {
    return allocTyped(self, T, count);
}

fn allocTyped(self: *JSRuntime, comptime T: type, count: usize) ![]T {
    comptime requireNative(T);
    if (comptime oom_coverage_enabled) oom_coverage.record(@returnAddress());
    if (count == 0) return &.{};
    const size = std.math.mul(usize, @sizeOf(T), count) catch return error.OutOfMemory;
    const ptr = try allocRawSlow(self, size, std.mem.Alignment.of(T), true, .alloc);
    return @as([*]T, @ptrCast(@alignCast(ptr)))[0..count];
}

/// Type-erased native array allocation, paired with freeAlignedBytes.
pub fn allocElements(self: *JSRuntime, count: usize, elem_size: usize, alignment: std.mem.Alignment) ![]u8 {
    if (comptime oom_coverage_enabled) oom_coverage.record(@returnAddress());
    if (count == 0) return &.{};
    const size = std.math.mul(usize, elem_size, count) catch return error.OutOfMemory;
    const ptr = try allocRawSlow(self, size, alignment, true, .alloc);
    return ptr[0..size];
}

pub inline fn free(self: *JSRuntime, comptime T: type, slice: []T) void {
    comptime requireNative(T);
    if (slice.len == 0) return;
    freeAlignedBytes(self, @as([*]u8, @ptrCast(slice.ptr))[0 .. @sizeOf(T) *% slice.len], std.mem.Alignment.of(T));
}

/// Returns an uninitialized native value; release through destroy.
pub inline fn create(self: *JSRuntime, comptime T: type) !*T {
    return createTyped(self, T, true);
}

pub inline fn createNoTrigger(self: *JSRuntime, comptime T: type) !*T {
    return createTyped(self, T, false);
}

fn createTyped(self: *JSRuntime, comptime T: type, comptime probe: bool) !*T {
    comptime requireNative(T);
    if (comptime oom_coverage_enabled) oom_coverage.record(@returnAddress());
    return @ptrCast(@alignCast(try allocRawSlow(self, @sizeOf(T), std.mem.Alignment.of(T), probe, .create)));
}

pub inline fn destroy(self: *JSRuntime, comptime T: type, ptr: *T) void {
    comptime requireNative(T);
    destroySlow(self, @as([*]u8, @ptrCast(ptr))[0..@sizeOf(T)], std.mem.Alignment.of(T));
}

noinline fn destroySlow(self: *JSRuntime, bytes: []u8, alignment: std.mem.Alignment) void {
    debitAlloc(self, bytes.len);
    noteFreeDiagnostics(self, .create);
    if (self.block_cache.give(bytes, alignment)) return;
    self.allocator.rawFree(bytes, alignment, @returnAddress());
}

test "zeroed native bytes clear recycled storage and preserve allocation accounting" {
    const allocators = if (builtin.link_libc)
        &[_]std.mem.Allocator{ std.testing.allocator, std.heap.c_allocator }
    else
        &[_]std.mem.Allocator{std.testing.allocator};
    for (allocators) |allocator| {
        const rt = try JSRuntime.create(allocator, .{});
        defer rt.destroy();
        const before = rt.allocation_diagnostics;
        for ([_]usize{ 0, 64, BlockCache.max_block_bytes, BlockCache.max_block_bytes + 1, 256 * 1024 }) |size| {
            const dirty = try alloc(rt, u8, size);
            @memset(dirty, 0xa5);
            free(rt, u8, dirty);

            const bytes = try allocZeroedBytes(rt, size);
            defer free(rt, u8, bytes);
            try std.testing.expectEqual(size, bytes.len);
            try std.testing.expect(std.mem.allEqual(u8, bytes, 0));
            try std.testing.expectEqual(before.allocated_bytes + size, rt.allocation_diagnostics.allocated_bytes);
        }
        try std.testing.expectEqual(before.allocation_count, rt.allocation_diagnostics.allocation_count);
        setLimit(rt, before.allocated_bytes);
        defer setLimit(rt, null);
        try std.testing.expectError(error.OutOfMemory, allocZeroedBytes(rt, BlockCache.max_block_bytes + 1));
        try std.testing.expectEqual(before.allocated_bytes, rt.allocation_diagnostics.allocated_bytes);
    }
}

test "BlockCache hands a freed small block back to the next request of its class and refuses what it cannot vouch for" {
    if (!BlockCache.supported) return error.SkipZigTest;
    const rt = try JSRuntime.create(std.heap.c_allocator, .{});
    defer rt.destroy();
    try std.testing.expect(rt.block_cache.enabled);
    rt.block_cache.flush(rt.allocator);

    // Same class (33..48 bytes): the block comes back, and the cache is empty again.
    const first = try allocAlignedBytes(rt, 40, .@"8");
    @memset(first, 0xa5);
    freeAlignedBytes(rt, first, .@"8");
    try std.testing.expectEqual(@as(usize, 48), rt.block_cache.cached_bytes);
    const second = try allocAlignedBytes(rt, 33, .@"16");
    try std.testing.expectEqual(first.ptr, second.ptr);
    try std.testing.expectEqual(@as(usize, 0), rt.block_cache.cached_bytes);
    freeAlignedBytes(rt, second, .@"16");

    // Another class does not see it; `create`/`destroy` share the lists.
    const Pair = struct { a: u64, b: u64, c: u64 };
    const pair = try create(rt, Pair);
    try std.testing.expect(@intFromPtr(pair) != @intFromPtr(first.ptr));
    destroy(rt, Pair, pair);
    try std.testing.expectEqual(@as(usize, 48 + 32), rt.block_cache.cached_bytes);

    // Too large, over-aligned, or empty: straight to the allocator.
    const large = try allocAlignedBytes(rt, BlockCache.max_block_bytes + 1, .@"8");
    freeAlignedBytes(rt, large, .@"8");
    const aligned = try allocAlignedBytes(rt, 64, .@"64");
    freeAlignedBytes(rt, aligned, .@"64");
    try std.testing.expectEqual(@as(usize, 48 + 32), rt.block_cache.cached_bytes);

    // A block whose stated length outgrew its storage is not filed under the
    // larger class: the owner states 100 bytes of a 24-byte usable block.
    const small = std.heap.c_allocator.rawAlloc(24, .@"16", @returnAddress()).?;
    const usable = std.c.malloc_usable_size(small);
    try std.testing.expect(usable < 112);
    creditAlloc(rt, 100);
    noteAllocDiagnostics(rt, .alloc);
    freeAlignedBytes(rt, small[0..100], .@"16");
    try std.testing.expectEqual(@as(usize, 48 + 32), rt.block_cache.cached_bytes);

    // The cap bounds what is held back.
    var blocks: [64][]u8 = undefined;
    for (&blocks) |*block| block.* = try allocAlignedBytes(rt, 512, .@"16");
    const before = rt.block_cache.cached_bytes;
    for (blocks) |block| freeAlignedBytes(rt, block, .@"16");
    try std.testing.expectEqual(before + 64 * 512, rt.block_cache.cached_bytes);
    try std.testing.expect(rt.block_cache.cached_bytes <= BlockCache.max_cached_bytes);

    rt.block_cache.flush(rt.allocator);
    try std.testing.expectEqual(@as(usize, 0), rt.block_cache.cached_bytes);
    for (rt.block_cache.heads) |head| try std.testing.expect(head == null);
}

test "BlockCache stays off for an allocator that is not the C allocator" {
    const rt = try JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    try std.testing.expect(!rt.block_cache.enabled);
    const bytes = try allocAlignedBytes(rt, 40, .@"8");
    freeAlignedBytes(rt, bytes, .@"8");
    try std.testing.expectEqual(@as(usize, 0), rt.block_cache.cached_bytes);
}
