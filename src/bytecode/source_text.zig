//! Function source text, shared between a function and the functions nested
//! in it.
//!
//! `Function.prototype.toString` needs every function's source. Giving each
//! function its own copy (QuickJS `JSFunctionBytecode.debug.source`) stores
//! the text of an inner function once per enclosing function: a bundle
//! wrapped in one closure keeps the whole file again at every nesting level.
//! Measured on first-inspector-code-load, the copies were 68.6 MB for 99k
//! functions, half of everything its bytecode held.
//!
//! So the outermost function of each nest owns one `SourceText` holding its
//! own range of the compile unit, and every function inside it holds a
//! `View` (a reference plus an offset and a length). The text lives until the
//! last function viewing it is destroyed.

const std = @import("std");

pub const SourceText = extern struct {
    /// Functions (and unfinished FunctionDefs) holding a view. Owner-thread
    /// only: bytecode is created and destroyed on the runtime's thread.
    refs: u32,
    len: u32,

    pub const alignment: std.mem.Alignment = .of(SourceText);

    /// One reference to a new text holding a copy of `text`. Null when the
    /// text is too long for the 32-bit length; the function then has no
    /// source, as when none was captured.
    pub fn create(allocator: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!?*SourceText {
        const len = std.math.cast(u32, text.len) orelse return null;
        const storage = try allocator.alignedAlloc(u8, alignment, @sizeOf(SourceText) + text.len);
        const self: *SourceText = @ptrCast(storage.ptr);
        self.* = .{ .refs = 1, .len = len };
        @memcpy(storage[@sizeOf(SourceText)..], text);
        return self;
    }

    pub fn retain(self: *SourceText) *SourceText {
        self.refs += 1;
        return self;
    }

    /// Drop one reference. Returns the allocation when it was the last one;
    /// the caller frees it through the account it was allocated on.
    pub fn release(self: *SourceText) ?[]align(alignment.toByteUnits()) u8 {
        std.debug.assert(self.refs != 0);
        self.refs -= 1;
        if (self.refs != 0) return null;
        return self.allocation();
    }

    pub fn bytes(self: *const SourceText) []const u8 {
        const base: [*]const u8 = @ptrCast(self);
        return base[@sizeOf(SourceText)..][0..self.len];
    }

    pub fn allocationBytes(self: *const SourceText) usize {
        return @sizeOf(SourceText) + @as(usize, self.len);
    }

    fn allocation(self: *SourceText) []align(alignment.toByteUnits()) u8 {
        const base: [*]align(alignment.toByteUnits()) u8 = @ptrCast(self);
        return base[0..self.allocationBytes()];
    }

    /// One function's range of a shared text. Holds one reference.
    pub const View = struct {
        text: *SourceText,
        off: u32,
        len: u32,

        pub fn bytes(self: View) []const u8 {
            return self.text.bytes()[self.off..][0..self.len];
        }

        /// Whether this view is the whole text, i.e. belongs to the function
        /// the text was created for. That function accounts for the bytes.
        pub fn isWhole(self: View) bool {
            return self.off == 0 and self.len == self.text.len;
        }
    };
};

test "source text is freed with its last view" {
    const allocator = std.testing.allocator;
    const text = (try SourceText.create(allocator, "function outer() { function inner() {} }")).?;
    const outer: SourceText.View = .{ .text = text, .off = 0, .len = text.len };
    const inner: SourceText.View = .{ .text = text.retain(), .off = 19, .len = 19 };
    try std.testing.expectEqualStrings("function inner() {}", inner.bytes());
    try std.testing.expect(outer.isWhole());
    try std.testing.expect(!inner.isWhole());
    try std.testing.expect(outer.text.release() == null);
    // The inner function outlives the outer one and still reads its text.
    try std.testing.expectEqualStrings("function inner() {}", inner.bytes());
    allocator.free(inner.text.release().?);
}
