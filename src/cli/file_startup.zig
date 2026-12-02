const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const supported = builtin.os.tag == .linux and builtin.cpu.arch == .aarch64 and builtin.target.isGnuLibC();
const window = 128 * 1024;
const base_budget = 1280 * 1024;
const max_budget = 1664 * 1024;
const executable linksection(".rodata.zjs.earlyhint") = "/proc/self/exe".*;
var startup: ?FileStartup = null;

pub fn register() void {
    if (comptime supported and builtin.mode == .fast and !builtin.is_test) {
        const Callback = struct {
            const pointer: *const @TypeOf(beforeMain) linksection(".preinit_array") = &beforeMain;
        };
        @export(&Callback.pointer, .{ .name = "__zjs_cli_preinit", .visibility = .hidden });
    }
}

pub fn active() ?*FileStartup {
    return if (startup) |*state| state else null;
}

// glibc supplies argc, argv and envp to the main executable's preinit array.
// This runs after relocation. Use Linux syscalls until read-ahead is queued.
fn beforeMain(argc: c_int, argv: [*]const [*:0]const u8, envp: [*:null]const ?[*:0]const u8) linksection(".text.zjs.earlyhint") callconv(.c) void {
    if (argc < 2 or argv[1][0] == '-') return;
    const marker = @extern([*]const u8, .{ .name = "__zjs_cli_layout", .linkage = .weak }) orelse return;
    var env = envp;
    while (env[0] != null) env += 1;
    var aux: [*]const extern struct { tag: usize, value: usize } = @ptrCast(env + 1);
    var header_address: usize = 0;
    var header_count: usize = 0;
    var page: usize = 0;
    while (aux[0].tag != 0) : (aux += 1) switch (aux[0].tag) {
        std.elf.AT.PHDR => header_address = aux[0].value,
        std.elf.AT.PHNUM => header_count = aux[0].value,
        std.elf.AT.PAGESZ => page = aux[0].value,
        else => {},
    };
    if (header_address == 0 or page < 4096 or page > 65536) return;
    const headers = @as([*]const std.elf.Elf64.Phdr, @ptrFromInt(header_address))[0..header_count];
    const slide = for (headers) |h| {
        if (h.type == .PHDR) break header_address - h.vaddr;
    } else return;
    if (!coldCode(marker, page)) return;
    const size = primeSource(argv[1], window) orelse return;
    var state = FileStartup{ .headers = headers, .slide = slide, .page = page };
    state.forSource(size);
    state.source_bytes = size;
    startup = state;
}

inline fn coldCode(marker: [*]const u8, page: usize) bool {
    const raw = @intFromPtr(marker);
    const addr = std.mem.alignBackward(usize, raw, page);
    var bits: [window / 4096]u8 = undefined;
    if (linux.mincore(@ptrFromInt(addr), window, &bits) != 0) return false;
    for (bits[0 .. window / page]) |b| if (b & 1 == 0) return true;
    var stat: linux.Statx = undefined;
    return linux.statx(linux.AT.FDCWD, &executable, 0, .{ .UID = true }, &stat) != 0 or
        (linux.geteuid() != stat.uid and linux.geteuid() != 0);
}

/// Inspect the inode first. Opening an O_PATH handle does not consume input
/// or wait on a named pipe. Reopen only that same regular file for read-ahead.
inline fn primeSource(path: [*:0]const u8, limit: usize) ?usize {
    const raw = linux.openat(linux.AT.FDCWD, path, .{ .PATH = true, .CLOEXEC = true }, 0);
    if (linux.errno(raw) != .SUCCESS) return null;
    const fd: linux.fd_t = @intCast(raw);
    defer _ = linux.close(fd);
    var stat: linux.Statx = undefined;
    if (linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .SIZE = true }, &stat) != 0 or !linux.S.ISREG(stat.mode)) return null;
    var name: [32:0]u8 = undefined;
    const prefix = "/proc/self/fd/";
    var end = name.len;
    var number: u32 = @intCast(fd);
    while (true) {
        end -= 1;
        name[end] = '0' + @as(u8, @intCast(number % 10));
        number /= 10;
        if (number == 0) break;
    }
    const start = end - prefix.len;
    @memcpy(name[start..end], prefix);
    const source = linux.openat(linux.AT.FDCWD, name[start.. :0].ptr, .{ .CLOEXEC = true }, 0);
    if (linux.errno(source) == .SUCCESS) {
        _ = linux.fadvise(@intCast(source), 0, @intCast(limit), linux.POSIX_FADV.WILLNEED);
        _ = linux.close(@intCast(source));
    }
    return stat.size;
}

/// Cold executable read-ahead for the file-backed CLI. Byte budgets count
/// the compact ELF file, including the dynamic loader's tables.
pub const FileStartup = struct {
    headers: []const std.elf.Elf64.Phdr,
    slide: usize,
    page: usize,
    requested: usize = 0,
    source_bytes: usize = 0,
    import_hints: usize = 0,

    inline fn request(self: *FileStartup, budget: usize) void {
        if (comptime !supported) return;
        if (budget <= self.requested) return;
        const fd = linux.openat(linux.AT.FDCWD, &executable, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        if (linux.errno(fd) != .SUCCESS) return;
        defer _ = linux.close(@intCast(fd));
        var offset = self.requested;
        while (offset < budget) {
            const len = @min(window, budget - offset);
            if (linux.fadvise(@intCast(fd), @intCast(offset), @intCast(len), linux.POSIX_FADV.WILLNEED) != 0) return;
            offset += len;
        }
        self.requested = budget;
    }

    inline fn forSource(self: *FileStartup, bytes: usize) void {
        if (comptime !supported) return;
        const budget = sourceBudget(bytes);
        self.request(budget);
        // Linux bounds executable read-ahead at VMA boundaries. Give rare
        // paths smaller windows so one use does not pull in a whole mapping.
        const stripe = @max(self.page, 64 * 1024);
        const from = budget - window;
        for (self.headers) |h| {
            if (h.type != .LOAD or !h.flags.X or h.filesz == 0) continue;
            const low = std.mem.alignBackward(usize, h.offset, self.page);
            const high = @min(std.mem.alignForward(usize, h.offset + h.filesz, self.page), from + 1024 * 1024);
            if (high <= low or high - low <= stripe) continue;
            const va = std.mem.alignBackward(usize, self.slide + h.vaddr, self.page);
            var offset = @max(low, from);
            while (offset < high) : (offset += stripe * 2) {
                _ = linux.madvise(@ptrFromInt(va + (offset - low)), @min(stripe, high - offset), linux.MADV.RANDOM);
            }
        }
    }

    pub fn forImport(self: *FileStartup, path: []const u8) void {
        if (comptime !supported) return;
        // Sibling requests are resolved before the depth-first reader visits
        // them. Bound speculative file reads, including repeated requests.
        if (self.import_hints >= 32 or std.mem.indexOfScalar(u8, path, 0) != null or
            std.mem.startsWith(u8, path, "node:")) return;
        const name = std.posix.toPosixPath(path) catch return;
        self.import_hints += 1;
        const size = primeSource(&name, 16 * 1024) orelse return;
        self.source_bytes +|= size;
        const steps: usize = @min(self.source_bytes / 4096, 7);
        self.request(base_budget + steps * 64 * 1024);
    }
};

fn sourceBudget(bytes: usize) usize {
    const step: usize = 64 * 1024;
    // Front-load common startup code. Medium-sized entries can use the
    // optional mappings on demand; extend the prefix for larger sources.
    const steps = @min(bytes / 2048, 4) + bytes / step;
    return base_budget + @min(steps, (max_budget - base_budget) / step) * step;
}

test "file startup budget grows by source size and stays bounded" {
    try std.testing.expectEqual(base_budget, sourceBudget(0));
    try std.testing.expectEqual(base_budget + 64 * 1024, sourceBudget(2048));
    try std.testing.expectEqual(1536 * 1024, sourceBudget(8192));
    try std.testing.expectEqual(1536 * 1024, sourceBudget(65535));
    try std.testing.expectEqual(1600 * 1024, sourceBudget(65536));
    try std.testing.expectEqual(max_budget, sourceBudget(128 * 1024));
    try std.testing.expectEqual(max_budget, sourceBudget(std.math.maxInt(usize)));
}
