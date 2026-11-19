//! Value-level heap identity. No collector, metadata or object layout dependency.
//! A reference identifies an address only; rooting and heap membership are
//! separate contracts owned by Runtime and the collector.
const std = @import("std");
const builtin = @import("builtin");

pub const HeapCell = opaque {};
pub const HeapRef = *align(8) HeapCell;
pub const payload_bits: u16 = 48;
pub const payload_mask: u64 = (@as(u64, 1) << payload_bits) - 1;
pub const AddressError = error{ NullHeapAddress, UnalignedHeapAddress, HeapAddressOutOfRange };

/// Validate numeric encoding constraints without reading memory. This does
/// not authenticate an address received from an untrusted host.
pub fn fromAddress(address: usize) AddressError!HeapRef {
    if (address == 0) return error.NullHeapAddress;
    if (address > payload_mask) return error.HeapAddressOutOfRange;
    if (address & 7 != 0) return error.UnalignedHeapAddress;
    return @ptrFromInt(address);
}

pub inline fn encode(reference: HeapRef) u64 {
    const address = @intFromPtr(reference);
    _ = fromAddress(address) catch |err| invalid("invalid JSValue heap address: {s}", err);
    return address;
}

pub inline fn decode(payload: u64) ?HeapRef {
    if (payload == 0) return null;
    return fromAddress(@intCast(payload)) catch |err| invalid("invalid JSValue heap payload: {s}", err);
}

/// A malformed reference stops the process in every build. Release-fast
/// builds trap in place instead of calling the panic handler: the checks
/// sit in the hottest interpreter handlers, and a call there -- even one
/// that never returns -- makes each handler save and restore its link
/// register on every execution. Safety builds keep the message.
inline fn invalid(comptime format: []const u8, err: AddressError) noreturn {
    if (comptime builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall) @trap();
    std.debug.panic(format, .{@errorName(err)});
}
