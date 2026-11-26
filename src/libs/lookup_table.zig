const builtin = @import("builtin");

/// Own the generated array in static storage. The AArch64 ELF layout groups
/// these tables separately from constants used during ordinary startup.
pub fn store(comptime section: []const u8, comptime values: anytype) *const @TypeOf(values) {
    if (builtin.target.cpu.arch == .aarch64 and builtin.target.ofmt == .elf) {
        return &struct {
            const table: @TypeOf(values) linksection(section) = values;
        }.table;
    }
    return &values;
}
