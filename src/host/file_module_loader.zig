//! Filesystem policy for the bundled programs. Module records, evaluation,
//! continuations and Promise settlement belong to the engine.
const std = @import("std");
const builtin = @import("builtin");
const zjs = @import("zjs");
const Loader = zjs.core.context.ModuleSourceLoader;

pub const loader: Loader = .{
    .resolve = resolve,
    .read = read,
    .metadataUrl = metadataUrl,
    .syntheticKind = syntheticKind,
};

pub fn install(ctx: *zjs.core.JSContext) void {
    ctx.module_source_loader = &loader;
}

fn resolve(_: ?*anyopaque, allocator: std.mem.Allocator, referrer: ?[]const u8, specifier: []const u8, mode: Loader.Resolution) ![]u8 {
    if (std.mem.startsWith(u8, specifier, "file://")) {
        const path = try pathFromFileUrl(allocator, specifier);
        defer allocator.free(path);
        return canonicalPath(allocator, try std.fs.path.resolve(allocator, &.{path}));
    }
    if (mode == .entry) return canonicalPath(allocator, try std.fs.path.resolve(allocator, &.{specifier}));
    if (std.mem.startsWith(u8, specifier, "node:")) return allocator.dupe(u8, specifier);
    if (std.fs.path.isAbsolute(specifier)) return canonicalPath(allocator, try std.fs.path.resolve(allocator, &.{specifier}));
    // QuickJS policy (js_default_module_normalize_name): a specifier without
    // a leading `./` or `../` is used verbatim, as a path relative to the
    // working directory, for static and dynamic imports alike.
    if (!(std.mem.startsWith(u8, specifier, "./") or std.mem.startsWith(u8, specifier, "../"))) {
        return allocator.dupe(u8, specifier);
    }
    const base = std.fs.path.dirname(referrer orelse ".") orelse ".";
    return canonicalPath(allocator, try std.fs.path.resolve(allocator, &.{ base, specifier }));
}

/// The module registry is keyed by this path, so every relative or absolute
/// spelling of one file (`./x.mjs`, its absolute path, a symlink) maps to the
/// same key. Specifiers without `./`, `../` or `/` are kept verbatim (QuickJS
/// policy, LIMITATIONS.md), so they do not share it. Use
/// the real path when the file exists, relative to the real working
/// directory when it lies below it (keeping names in messages short). A
/// missing file keeps its spelling and fails later in `read`. Takes
/// ownership of `path`.
fn canonicalPath(allocator: std.mem.Allocator, path: []u8) ![]u8 {
    const io = std.Io.Threaded.global_single_threaded.io();
    var resolved: [std.fs.max_path_bytes]u8 = undefined;
    const resolved_len = existingFilePath(io, path, &resolved) catch return path;
    defer allocator.free(path);
    var canonical = resolved[0..resolved_len];
    var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_path = if (builtin.os.tag == .linux)
        std.Io.Dir.cwd().realPath(io, &cwd_buffer)
    else
        std.Io.Dir.cwd().realPathFile(io, ".", &cwd_buffer);
    if (cwd_path) |cwd_len| {
        const cwd = cwd_buffer[0..cwd_len];
        if (canonical.len > cwd.len + 1 and std.mem.startsWith(u8, canonical, cwd) and std.fs.path.isSep(canonical[cwd.len])) {
            canonical = canonical[cwd.len + 1 ..];
        }
    } else |_| {}
    return allocator.dupe(u8, canonical);
}

/// On Linux the kernel can resolve all components, including symlinks, in a
/// single path walk. Keep libc's resolver available when procfs is absent.
fn existingFilePath(io: std.Io, path: []const u8, buffer: []u8) !usize {
    const cwd = std.Io.Dir.cwd();
    if (builtin.os.tag == .linux) {
        const file = cwd.openFile(io, path, .{ .path_only = true }) catch return cwd.realPathFile(io, path, buffer);
        defer file.close(io);
        const len = file.realPath(io, buffer) catch return cwd.realPathFile(io, path, buffer);
        if (std.fs.path.isAbsolute(buffer[0..len]) and !std.mem.endsWith(u8, buffer[0..len], " (deleted)")) return len;
    }
    return cwd.realPathFile(io, path, buffer);
}

fn read(_: ?*anyopaque, io: std.Io, allocator: std.mem.Allocator, path: []const u8, limit: usize) ![]u8 {
    return readFile(io, path, allocator, limit);
}

/// The whole file at `path`, at most `limit` bytes (a file of exactly `limit`
/// bytes is allowed; a longer one is `error.StreamTooLong`).
///
/// A file that reports its length is read into one allocation of that
/// length: a buffer that grows its way there holds the old and the new copy
/// at every step (a 7 MB script had 11 MB of buffers live while it was read)
/// and leaves the allocator's heap that much larger. The length is a hint
/// and not trusted: reading goes on until end of file, so a `/proc` file
/// (which reports 0) and a file that changed length meanwhile are still read
/// whole.
pub fn readFile(io: std.Io, path: []const u8, allocator: std.mem.Allocator, limit: usize) ![]u8 {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{ .allow_directory = builtin.os.tag != .windows });
    defer file.close(io);
    const reported: usize = if (file.length(io)) |length| std.math.cast(usize, length) orelse return error.StreamTooLong else |_| 0;
    if (reported > limit) return error.StreamTooLong;
    var reader = file.readerStreaming(io, &.{});
    var contents = std.ArrayList(u8).fromOwnedSlice(try allocator.alloc(u8, reported));
    defer contents.deinit(allocator);
    const filled = reader.interface.readSliceShort(contents.items) catch return reader.err.?;
    if (filled < reported) {
        contents.items.len = filled;
        return contents.toOwnedSlice(allocator);
    }
    var probe: [1]u8 = undefined;
    if ((reader.interface.readSliceShort(&probe) catch return reader.err.?) == 0) return contents.toOwnedSliceAssert();
    if (reported == limit) return error.StreamTooLong;
    try contents.append(allocator, probe[0]);
    // appendRemaining rejects reaching its limit. The probe already used
    // one byte of the remaining allowance.
    reader.interface.appendRemaining(allocator, &contents, .limited(limit - reported)) catch |err| switch (err) {
        error.ReadFailed => return reader.err.?,
        error.OutOfMemory, error.StreamTooLong => |e| return e,
    };
    return contents.toOwnedSlice(allocator);
}

fn syntheticKind(_: ?*anyopaque, path: []const u8, attribute: ?[]const u8) ?zjs.core.module.SyntheticKind {
    if (attribute) |kind| {
        if (zjs.core.module.SyntheticKind.fromName(kind)) |parsed| return parsed;
    }
    return if (std.mem.endsWith(u8, path, ".json")) .json else null;
}

fn metadataUrl(_: ?*anyopaque, allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    // `resolve` keeps a scheme only on `node:` specifiers; any other name is
    // a path, even one with a `:` in it.
    if (std.mem.startsWith(u8, name, "node:")) return allocator.dupe(u8, name);
    const path = zjs.exec.module.syntheticModuleFilePath(name);
    if (builtin.os.tag == .windows) return fileUrlFromPath(allocator, path);
    const io = std.Io.Threaded.global_single_threaded.io();
    var resolved: [std.fs.max_path_bytes]u8 = undefined;
    const resolved_len = existingFilePath(io, path, &resolved) catch {
        // Pseudo filenames and missing files preserve the previous host URL
        // policy: absolute paths get a scheme; other names remain verbatim.
        if (std.mem.startsWith(u8, path, "/")) return fileUrlFromPath(allocator, path);
        return allocator.dupe(u8, name);
    };
    return fileUrlFromPath(allocator, resolved[0..resolved_len]);
}

/// The local path a `file:` URL names -- the inverse of `fileUrlFromPath`,
/// so `import(import.meta.url)` loads the module itself. Only an empty or
/// `localhost` authority is local; a query or fragment is not part of the
/// path. A malformed escape or an encoded NUL names no file.
fn pathFromFileUrl(allocator: std.mem.Allocator, url: []const u8) error{ OutOfMemory, ModuleNotFound }![]u8 {
    var rest = url["file://".len..];
    if (std.mem.startsWith(u8, rest, "localhost/")) rest = rest["localhost".len..];
    if (rest.len == 0 or rest[0] != '/') return error.ModuleNotFound;
    if (std.mem.indexOfAny(u8, rest, "?#")) |end| rest = rest[0..end];
    // Windows: `file:///C:/x` names `C:/x`.
    if (builtin.os.tag == .windows and rest.len >= 3 and rest[2] == ':') rest = rest[1..];

    const path = try allocator.alloc(u8, rest.len);
    errdefer allocator.free(path);
    var len: usize = 0;
    var i: usize = 0;
    while (i < rest.len) : (len += 1) {
        if (rest[i] == '%') {
            if (i + 3 > rest.len) return error.ModuleNotFound;
            const hi = std.fmt.charToDigit(rest[i + 1], 16) catch return error.ModuleNotFound;
            const lo = std.fmt.charToDigit(rest[i + 2], 16) catch return error.ModuleNotFound;
            path[len] = hi * 16 + lo;
            i += 3;
        } else {
            path[len] = rest[i];
            i += 1;
        }
        if (path[len] == 0) return error.ModuleNotFound;
    }
    return allocator.realloc(path, len);
}

/// `file://` + the path, percent-encoding every byte a URL path may not
/// carry verbatim (space, `#`, `?`, `%`, controls, non-ASCII UTF-8 bytes).
fn fileUrlFromPath(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    var url: std.ArrayList(u8) = .empty;
    errdefer url.deinit(allocator);
    try url.appendSlice(allocator, "file://");
    for (path) |byte| {
        const verbatim = std.ascii.isAlphanumeric(byte) or std.mem.indexOfScalar(u8, "/-._~!$&'()*+,;=:@", byte) != null;
        if (byte == '\\' and builtin.os.tag == .windows) {
            try url.append(allocator, '/');
        } else if (verbatim) {
            try url.append(allocator, byte);
        } else {
            try url.print(allocator, "%{X:0>2}", .{byte});
        }
    }
    return url.toOwnedSlice(allocator);
}

pub const tests = if (@import("builtin").is_test) struct {
    pub fn case0() !void {
        for ([_]Loader.Resolution{ .static_import, .dynamic_import }) |mode| {
            const bare = try resolve(null, std.testing.allocator, "/a/main.js", "bare", mode);
            defer std.testing.allocator.free(bare);
            try std.testing.expectEqualStrings("bare", bare);
        }
        const path = try resolve(null, std.testing.allocator, "/a/main.js", "./dep.js", .dynamic_import);
        defer std.testing.allocator.free(path);
        const expected = try std.fs.path.resolve(std.testing.allocator, &.{ "/a", "dep.js" });
        defer std.testing.allocator.free(expected);
        try std.testing.expectEqualStrings(expected, path);
    }

    pub fn case1() !void {
        const allocator = std.testing.allocator;
        const original = "/tmp/a b/%c3/\xc3\xa9#?.mjs";
        const url = try fileUrlFromPath(allocator, original);
        defer allocator.free(url);
        const back = try pathFromFileUrl(allocator, url);
        defer allocator.free(back);
        try std.testing.expectEqualStrings(original, back);

        const local = try pathFromFileUrl(allocator, "file://localhost/x/y.mjs?q#f");
        defer allocator.free(local);
        try std.testing.expectEqualStrings("/x/y.mjs", local);

        for ([_][]const u8{ "file://host/x.mjs", "file://", "file:///x%2", "file:///x%+1", "file:///x%00" }) |bad| {
            try std.testing.expectError(error.ModuleNotFound, pathFromFileUrl(allocator, bad));
        }
    }

    pub fn case3() !void {
        if (builtin.os.tag != .linux) return error.SkipZigTest;
        const io = std.testing.io;
        const allocator = std.testing.allocator;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDir(io, "modules", .default_dir);
        try tmp.dir.writeFile(io, .{ .sub_path = "modules/lib (deleted)", .data = "" });
        try tmp.dir.symLink(io, "modules", "via", .{ .is_directory = true });
        try tmp.dir.symLink(io, "via/lib (deleted)", "alias.mjs", .{});
        const referrer = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/main.mjs", .{tmp.sub_path});
        defer allocator.free(referrer);
        try tmp.dir.writeFile(io, .{ .sub_path = "modules/plain.mjs", .data = "" });
        try tmp.dir.symLink(io, "via/plain.mjs", "plain-alias.mjs", .{});
        const plain = try resolve(null, allocator, referrer, "./plain-alias.mjs", .static_import);
        defer allocator.free(plain);
        const plain_expected = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/modules/plain.mjs", .{tmp.sub_path});
        defer allocator.free(plain_expected);
        try std.testing.expectEqualStrings(plain_expected, plain);
        const expected = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/modules/lib (deleted)", .{tmp.sub_path});
        defer allocator.free(expected);
        const absolute = try std.Io.Dir.cwd().realPathFileAlloc(io, expected, allocator);
        defer allocator.free(absolute);
        for ([_][]const u8{ "./alias.mjs", "./via/lib (deleted)", absolute }) |spelling| {
            const key = try resolve(null, allocator, referrer, spelling, .static_import);
            defer allocator.free(key);
            try std.testing.expectEqualStrings(expected, key);
        }
        const missing = try resolve(null, allocator, referrer, "./via/missing.mjs", .dynamic_import);
        defer allocator.free(missing);
        try std.testing.expect(std.mem.endsWith(u8, missing, "/via/missing.mjs"));
    }

    /// A file that reports its length costs one allocation of that length;
    /// the limit and length-less files behave as before.
    pub fn case2() !void {
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const content_bytes: [70_000]u8 = @splat('x');
        const content: []const u8 = &content_bytes;
        try tmp.dir.writeFile(io, .{ .sub_path = "big.js", .data = content });
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/big.js", .{tmp.sub_path});

        var counting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        const bytes = try readFile(io, path, counting.allocator(), 1 << 20);
        defer counting.allocator().free(bytes);
        try std.testing.expectEqualStrings(content, bytes);
        try std.testing.expectEqual(@as(usize, 1), counting.allocations);
        try std.testing.expectEqual(content.len, counting.allocated_bytes);

        // Exactly the limit is allowed, one byte more is not.
        const at_limit = try readFile(io, path, std.testing.allocator, content.len);
        std.testing.allocator.free(at_limit);
        try std.testing.expectError(error.StreamTooLong, readFile(io, path, std.testing.allocator, content.len - 1));

        try tmp.dir.writeFile(io, .{ .sub_path = "big.js", .data = "" });
        const empty = try readFile(io, path, std.testing.failing_allocator, 0);
        defer std.testing.failing_allocator.free(empty);
        try std.testing.expectEqual(@as(usize, 0), empty.len);

        // A file that reports no length is read to its end.
        if (builtin.os.tag == .linux) {
            const status = try readFile(io, "/proc/self/status", std.testing.allocator, 1 << 16);
            defer std.testing.allocator.free(status);
            try std.testing.expect(std.mem.indexOf(u8, status, "VmRSS") != null);
            const cmdline = try readFile(io, "/proc/self/cmdline", std.testing.allocator, 1 << 20);
            defer std.testing.allocator.free(cmdline);
            try std.testing.expect(cmdline.len > 0);
            const exact = try readFile(io, "/proc/self/cmdline", std.testing.allocator, cmdline.len);
            defer std.testing.allocator.free(exact);
            try std.testing.expectEqualSlices(u8, cmdline, exact);
            try std.testing.expectError(error.StreamTooLong, readFile(io, "/proc/self/cmdline", std.testing.allocator, cmdline.len - 1));
        }
    }
} else struct {};
