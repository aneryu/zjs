//! Longest-first scheduling for the test262 runner.
//!
//! A sweep's wall time is bounded by its slowest tests when they start late:
//! under the GC audit eight `dst-offset-caching` files each run for minutes
//! and, sitting near the end of the directory order, finished long after the
//! other workers had gone idle. With `-R <dir>`, each run records the
//! duration of every test that took `min_recorded_ms` or more in
//! `<dir>/test262-durations.txt`, and the next run with the same directory
//! starts the recorded tests first, longest first. Tests without a record keep
//! their selection order. Results and reports are order-independent.

const std = @import("std");

pub const file_name = "test262-durations.txt";
/// Shorter tests do not shape the tail; leaving them out keeps the file small.
pub const min_recorded_ms: u32 = 200;

/// The order in which to run `tests`, as indices into it: the tests recorded
/// in `reports_dir` first, longest first, then the rest in selection order.
/// `tests` itself is left alone (callers may rely on its order).
pub fn longestFirstOrder(
    allocator: std.mem.Allocator,
    io: std.Io,
    reports_dir: ?[]const u8,
    tests: []const []const u8,
) ![]usize {
    const order = try allocator.alloc(usize, tests.len);
    errdefer allocator.free(order);
    for (order, 0..) |*slot, index| slot.* = index;
    const dir = reports_dir orelse return order;
    const path = try std.fs.path.join(allocator, &.{ dir, file_name });
    defer allocator.free(path);
    const data = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 << 20)) catch return order;
    defer allocator.free(data);

    var recorded = std.StringHashMap(u32).init(allocator);
    defer recorded.deinit();
    var lines = std.mem.tokenizeScalar(u8, data, '\n');
    while (lines.next()) |line| {
        const space = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        const ms = std.fmt.parseInt(u32, line[0..space], 10) catch continue;
        try recorded.put(line[space + 1 ..], ms);
    }
    if (recorded.count() == 0) return order;

    const keys = try allocator.alloc(u32, tests.len);
    defer allocator.free(keys);
    for (tests, keys) |test_path, *key| key.* = recorded.get(test_path) orelse 0;
    std.sort.pdq(usize, order, keys, struct {
        fn longerFirst(ms: []const u32, a: usize, b: usize) bool {
            if (ms[a] != ms[b]) return ms[a] > ms[b];
            return a < b;
        }
    }.longerFirst);
    return order;
}

/// Record this run's durations in `reports_dir` for the next run.
pub fn writeDurations(
    allocator: std.mem.Allocator,
    io: std.Io,
    reports_dir: ?[]const u8,
    tests: []const []const u8,
    durations_ms: []const u32,
) !void {
    const dir = reports_dir orelse return;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    for (tests, durations_ms) |test_path, ms| {
        if (ms < min_recorded_ms) continue;
        try out.print(allocator, "{d} {s}\n", .{ ms, test_path });
    }
    try std.Io.Dir.cwd().createDirPath(io, dir);
    const path = try std.fs.path.join(allocator, &.{ dir, file_name });
    defer allocator.free(path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = out.items });
}

test "recorded tests start first, longest first, the rest keep their order" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buf, ".zig-cache/tmp/{s}", .{&tmp.sub_path});

    const first_run = [_][]const u8{ "a.js", "b.js", "c.js", "d.js", "e.js" };
    try writeDurations(allocator, io, dir, &first_run, &.{ 10, 900, 50, 4000, 300 });

    const tests = [_][]const u8{ "a.js", "b.js", "c.js", "d.js", "e.js", "new.js" };
    const order = try longestFirstOrder(allocator, io, dir, &tests);
    defer allocator.free(order);
    try std.testing.expectEqualSlices(usize, &.{ 3, 1, 4, 0, 2, 5 }, order);

    // No reports directory: selection order.
    const untouched = try longestFirstOrder(allocator, io, null, &tests);
    defer allocator.free(untouched);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 2, 3, 4, 5 }, untouched);
}
