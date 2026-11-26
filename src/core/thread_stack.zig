//! The current thread's native stack bounds, for the conservative scanner
//! (`high`) and the native stack budget (`low`). Stacks grow down.

const std = @import("std");
const builtin = @import("builtin");

pub const Bounds = struct {
    /// Lowest usable address (the stack's end, before any guard page).
    low: usize,
    /// Highest address (the stack's base).
    high: usize,
};

const linux_pthread = builtin.os.tag == .linux;
const darwin_pthread = builtin.os.tag.isDarwin();
const windows_stack = builtin.os.tag == .windows;

const linux_stack = if (linux_pthread) struct {
    extern "c" fn pthread_getattr_np(thread: std.c.pthread_t, attr: *std.c.pthread_attr_t) c_int;
    extern "c" fn pthread_attr_getstack(
        attr: *const std.c.pthread_attr_t,
        stackaddr: *?*anyopaque,
        stacksize: *usize,
    ) c_int;

    fn query() ?Bounds {
        var attr: std.c.pthread_attr_t = undefined;
        if (pthread_getattr_np(std.c.pthread_self(), &attr) != 0) return null;
        defer _ = std.c.pthread_attr_destroy(&attr);
        var stackaddr: ?*anyopaque = null;
        var stacksize: usize = 0;
        if (pthread_attr_getstack(&attr, &stackaddr, &stacksize) != 0) return null;
        const low = @intFromPtr(stackaddr orelse return null);
        return .{ .low = low, .high = low + stacksize };
    }
} else struct {};

const darwin_stack = if (darwin_pthread) struct {
    extern "c" fn pthread_get_stackaddr_np(thread: std.c.pthread_t) ?*anyopaque;
    extern "c" fn pthread_get_stacksize_np(thread: std.c.pthread_t) usize;

    fn query() ?Bounds {
        // Darwin returns the highest address of a downward-growing stack.
        const high = @intFromPtr(pthread_get_stackaddr_np(std.c.pthread_self()) orelse return null);
        const size = pthread_get_stacksize_np(std.c.pthread_self());
        if (size == 0 or size > high) return null;
        return .{ .low = high - size, .high = high };
    }
} else struct {};

const windows_limits = if (windows_stack) struct {
    extern "kernel32" fn GetCurrentThreadStackLimits(
        low: *usize,
        high: *usize,
    ) callconv(.winapi) void;

    fn query() ?Bounds {
        var low: usize = 0;
        var high: usize = 0;
        GetCurrentThreadStackLimits(&low, &high);
        return if (high == 0) null else .{ .low = low, .high = high };
    }
} else struct {};

/// Cached per thread, because the answer cannot change for a live thread and
/// the question is expensive to ask.
///
/// glibc's `pthread_getattr_np` resolves the INITIAL thread's bounds by
/// opening and parsing `/proc/self/maps`; for other threads it is cheap, but
/// the collector runs on whichever thread owns the runtime and that is
/// usually the initial one. Every conservative scan asked, and there are two
/// per major plus one per minor: earley-boyer's 7,772 majors and 2,803
/// minors make ~18,300 calls, each of them a file open, read and parse.
/// A thread's stack is fixed once it is running, so one call per thread is
/// enough. (Found in adversarial review, codex, 2026-08-27.)
threadlocal var cached: Bounds = .{ .low = 0, .high = 0 };
threadlocal var cached_valid: bool = false;

// The low end of the initial thread's stack is constrained by RLIMIT_STACK
// and the preceding mapping. Linux 6.11 added a direct lookup on /proc/self/maps.
// Only use it when we can prove the resource limit is the binding constraint.
const direct_stack_low = linux_pthread and builtin.abi.isGnu() and @sizeOf(usize) == 8 and
    (builtin.cpu.arch == .aarch64 or builtin.cpu.arch == .x86_64);

const ProcMapQuery = extern struct {
    size: u64 = @sizeOf(ProcMapQuery),
    query_flags: u64 = 0,
    query_addr: u64,
    vma_start: u64 = 0,
    vma_end: u64 = 0,
    vma_flags: u64 = 0,
    vma_page_size: u64 = 0,
    vma_offset: u64 = 0,
    inode: u64 = 0,
    dev_major: u32 = 0,
    dev_minor: u32 = 0,
    vma_name_size: u32 = 0,
    build_id_size: u32 = 0,
    vma_name_addr: u64 = 0,
    build_id_addr: u64 = 0,

    fn read(self: *ProcMapQuery, fd: i32) bool {
        const linux = std.os.linux;
        return linux.ioctl(fd, linux.IOCTL.IOWR('f', 17, ProcMapQuery), @intFromPtr(self)) == 0;
    }
};

fn initialStackLow() ?usize {
    const linux = std.os.linux;
    if (linux.gettid() != linux.getpid()) return null;
    const raw = linux.openat(linux.AT.FDCWD, "/proc/self/maps", .{ .CLOEXEC = true }, 0);
    if (linux.errno(raw) != .SUCCESS) return null;
    const fd: i32 = @intCast(raw);
    defer _ = linux.close(fd);
    const sp = @frameAddress();
    var name: ["[stack]".len + 1]u8 = undefined;
    var stack: ProcMapQuery = .{ .query_addr = sp, .vma_name_addr = @intFromPtr(&name), .vma_name_size = name.len };
    if (!stack.read(fd) or stack.vma_name_size != name.len or
        !std.mem.eql(u8, &name, "[stack]\x00")) return null;

    var limit: linux.rlimit = undefined;
    if (linux.getrlimit(.STACK, &limit) != 0 or limit.cur >= stack.vma_end) return null;
    const low = stack.vma_end - std.mem.alignBackward(usize, limit.cur, std.heap.pageSize());
    if (low >= sp) return null;
    // COVERING_OR_NEXT_VMA must return the same stack when starting at low.
    // If another mapping limits stack growth, let pthread determine the bounds.
    var next: ProcMapQuery = .{ .query_addr = low, .query_flags = 0x10 };
    if (!next.read(fd) or next.vma_start != stack.vma_start or next.vma_end != stack.vma_end) return null;
    return low;
}

/// Lowest usable address for the native recursion guard. The GC queries the
/// full pthread bounds independently the first time it needs the scan ceiling.
pub fn lowAddress() ?usize {
    if (comptime direct_stack_low) {
        if (!cached_valid) {
            if (cached.low != 0) return cached.low;
            if (initialStackLow()) |low| {
                cached.low = low;
                return low;
            }
        }
    }
    return if (bounds()) |b| b.low else null;
}

/// The current thread's stack bounds, or null where the platform cannot say.
pub fn bounds() ?Bounds {
    if (!cached_valid) {
        cached_valid = true;
        const queried = if (comptime linux_pthread)
            linux_stack.query()
        else if (comptime darwin_pthread)
            darwin_stack.query()
        else if (comptime windows_stack)
            windows_limits.query()
        else
            null;
        cached = queried orelse .{ .low = 0, .high = 0 };
    }
    return if (cached.high == 0) null else cached;
}

test "the current thread's stack contains this frame" {
    const b = bounds() orelse return;
    const sp = @frameAddress();
    try std.testing.expect(b.low < sp and sp < b.high);
}

test "native guard low address agrees with pthread bounds" {
    if (comptime !linux_pthread) return error.SkipZigTest;
    const actual = linux_stack.query() orelse return error.SkipZigTest;
    try std.testing.expectEqual(actual.low, lowAddress());
    if (comptime direct_stack_low) {
        if (initialStackLow()) |low| try std.testing.expectEqual(actual.low, low);
    }
    try std.testing.expectEqual(actual.high, bounds().?.high);
    try std.testing.expectEqual(actual.low, lowAddress());
}

test "native guard uses the pthread bounds of a worker stack" {
    if (comptime !linux_pthread or builtin.single_threaded) return error.SkipZigTest;
    const Worker = struct {
        fn run(matches: *bool) void {
            const actual = linux_stack.query() orelse return;
            if (comptime direct_stack_low) {
                if (initialStackLow() != null) return;
            }
            matches.* = lowAddress() == actual.low and bounds().?.high == actual.high;
        }
    };
    var matches = false;
    const worker = try std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, Worker.run, .{&matches});
    worker.join();
    try std.testing.expect(matches);
}
