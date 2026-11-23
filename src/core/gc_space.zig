//! Size classes and publication histogram for the 64 KiB block heap.

const gc_representation = @import("gc_representation_constants.zig");

const block_bytes: usize = 64 * 1024;
/// Fewest cells a class may have in a block. Seven admits the classes up to
/// 9136 bytes and stops there on purpose: a class wastes its rounding (about
/// 11% on a 5/4 series) plus the block's tail, a page run wastes the last
/// page, and the two cross at about 9 KB. 9136 (7 cells, 1.5 KB of tail)
/// still beats page runs, which round 8193..9136 bytes up to three pages;
/// the next class, 11408, would leave 8 KB of tail for five cells and no
/// longer does. It was 16, which ended the series at 3760.
pub const min_cells_per_block: usize = 7;

/// §4.3 large-object dedicated mapping floor. This is a space boundary, not
/// the small-class cutoff.
pub const large_min_bytes: usize = 64 * 1024;

pub const min_class_bytes: usize = 16;

/// Largest linear class. Below this the series is one class per 16 bytes; the
/// geometric series (`nextGeometricClass`) takes over above it.
pub const linear_max_bytes: usize = 128;
const linear_class_count: usize = linear_max_bytes / min_class_bytes;

/// The largest small class: the last member of `nextGeometricClass`'s series
/// that still fits `min_cells_per_block` cells in a 64 KiB block.
///
/// Until 2026-11-23 this was 3760, the answer of the `cutoffForCoverage`
/// rule over the frozen mixed workload below, which saturated at the
/// geometric cap of the time (16 cells a block):
///
///   workload      below-large pubs   p50   p95     p99    covered by 128
///   deltablue          19,981,642     64   160     160    18,208,272 (91.1%)
///   earley-boyer      255,036,828     48    96     128   255,035,896 (100.0%)
///   raytrace           90,423,361     96    96     160    88,547,848 (97.9%)
///   regexp              8,713,114     48    64   3,840     8,519,276 (97.8%)
///   splay              25,132,439     64    96     112    25,132,333 (100.0%)
///   pdfjs (zoo)        21,806,898     96  >4096  >4096    12,989,640 (59.6%)
///   pdfjs.fixed        21,806,899     96  >4096  >4096    12,989,639 (59.6%)
///
/// Coverage of publications was the wrong thing to stop at. What a payload
/// just past the ceiling pays is a whole page run: a 512-element array body
/// (4096 bytes and its 8-byte prefix) took two pages, and regexp's 4.4 KB
/// subject strings took 8 KB each -- the medium space held 4.6 MB for 2.5 MB
/// of them. With the classes 4688, 5856, 7312 and 9136, regexp-octane's peak
/// RSS falls 12.7% (17.6 -> 15.4 MB) and it runs 2% faster; pdfjs 2% on both
/// counts; the other JetStream cases do not move.
pub const measured_max_small_payload: usize = 9136;

fn nextGeometricClass(prev: usize) usize {
    // Round *5/4 to nearest, then down to 16 so the series stays in ~1.20-1.25
    // (160->192 = 1.20, 192->240 = 1.25) instead of align-up jumping 160->208.
    const scaled = prev * 5;
    const rounded = (scaled + 2) / 4;
    var next = rounded / min_class_bytes * min_class_bytes;
    if (next <= prev) next = prev + min_class_bytes;
    return next;
}

/// The §4.2 rule, evaluated at comptime instead of transcribed: linear
/// 16..`linear_max_bytes`, then `nextGeometricClass` up to the frozen cutoff,
/// with the same `min_cells_per_block` geometry stop `cutoffForCoverage` uses.
/// Nothing here is a literal table; changing `measured_max_small_payload`
/// regenerates the classes, the index table and every `[class_count]` array.
const generated_class_count: usize = blk: {
    var count: usize = linear_class_count;
    var class: usize = linear_max_bytes;
    while (class < measured_max_small_payload) {
        const next = nextGeometricClass(class);
        if (block_bytes / (next + gc_representation.metadata_size) < min_cells_per_block) break;
        class = next;
        count += 1;
    }
    break :blk count;
};

pub const classes: [generated_class_count]usize = blk: {
    var out: [generated_class_count]usize = undefined;
    var i: usize = 0;
    while (i < linear_class_count) : (i += 1) out[i] = (i + 1) * min_class_bytes;
    var class: usize = linear_max_bytes;
    while (i < generated_class_count) : (i += 1) {
        class = nextGeometricClass(class);
        out[i] = class;
    }
    break :blk out;
};
pub const class_count = classes.len;
pub const max_small_payload = classes[classes.len - 1];

comptime {
    // The freeze must name a member of the generated series, otherwise
    // `max_small_payload` and `measured_max_small_payload` silently disagree
    // and `cutoffForCoverage` can never return the frozen value.
    if (max_small_payload != measured_max_small_payload)
        @compileError("measured_max_small_payload is not a generated class");
    // Every class is a whole number of 16-byte steps: the geometric index
    // table below is keyed on that step, and `blockGeometry` assumes cells of
    // a class tile the block without sub-16-byte remainders.
    for (classes) |class| {
        if (class % min_class_bytes != 0) @compileError("class is not a multiple of min_class_bytes");
    }
}

/// Geometric-segment lookup, one entry per 16-byte step above
/// `linear_max_bytes`. The linear segment keeps its two-instruction
/// arithmetic (Object's cell size lives there and its class index is a
/// comptime constant anyway); above 128 the series is irregular, so a table
/// is the only branch-free answer.
const geometric_class_index: [(max_small_payload - linear_max_bytes) / min_class_bytes]u8 = blk: {
    @setEvalBranchQuota(8 * (max_small_payload / min_class_bytes) * class_count);
    var out: [(max_small_payload - linear_max_bytes) / min_class_bytes]u8 = undefined;
    var step: usize = 0;
    while (step < out.len) : (step += 1) {
        // Steps map payloads `linear_max + 16*step + 1 ..= linear_max + 16*(step+1)`.
        const payload = linear_max_bytes + (step + 1) * min_class_bytes;
        var idx: usize = linear_class_count;
        while (classes[idx] < payload) idx += 1;
        out[step] = @intCast(idx);
    }
    break :blk out;
};

pub fn classIndexForPayload(payload: usize) ?usize {
    if (payload <= linear_max_bytes) {
        if (payload <= min_class_bytes) return 0;
        return (payload + min_class_bytes - 1) / min_class_bytes - 1;
    }
    if (payload > max_small_payload) return null;
    return geometric_class_index[(payload - 1) / min_class_bytes - linear_class_count];
}

pub const fine_bucket_step: usize = 16;
pub const fine_bucket_limit: usize = 4096;
pub const fine_bucket_count: usize = fine_bucket_limit / fine_bucket_step;

pub const Histogram = struct {
    buckets: [fine_bucket_count]usize = @splat(0),
    over_fine: usize = 0,
    large: usize = 0,
    total: usize = 0,
    bytes_total: usize = 0,
    /// Detailed-report denominator for terminal M. Updated only in test builds
    /// or when `--gc-stats` enables the already-cold publication census.
    object_publications: usize = 0,
    slots2_object_publications: usize = 0,

    pub fn record(self: *Histogram, payload: usize) void {
        self.total += 1;
        self.bytes_total +|= payload;
        if (payload >= large_min_bytes) {
            self.large += 1;
            return;
        }
        if (payload > fine_bucket_limit) {
            self.over_fine += 1;
            return;
        }
        const idx = if (payload == 0) 0 else (payload - 1) / fine_bucket_step;
        self.buckets[idx] += 1;
    }

    pub fn recordObject(self: *Histogram, payload: usize, slots2: bool) void {
        self.record(payload);
        self.object_publications +|= 1;
        if (slots2) self.slots2_object_publications +|= 1;
    }

    /// pNN of publications that are not already in the dedicated large space.
    pub fn percentilePayloadBelowLarge(self: Histogram, hundredths: usize) usize {
        const pop = self.total -| self.large;
        return percentileOf(pop, hundredths, self.buckets, self.over_fine);
    }

    pub fn coveredByMaxSmall(self: Histogram) usize {
        if (self.total == 0) return 0;
        var seen: usize = 0;
        const cutoff_idx = (max_small_payload + fine_bucket_step - 1) / fine_bucket_step;
        const last = @min(cutoff_idx, self.buckets.len);
        for (self.buckets[0..last]) |count| seen += count;
        return seen;
    }

    pub fn belowLarge(self: Histogram) usize {
        return self.total -| self.large;
    }
};

fn percentileOf(
    pop: usize,
    hundredths: usize,
    buckets: [fine_bucket_count]usize,
    over_fine: usize,
) usize {
    if (pop == 0) return 0;
    const target = (pop * hundredths + 99) / 100;
    var seen: usize = 0;
    for (buckets, 0..) |count, idx| {
        seen += count;
        if (seen >= target) return (idx + 1) * fine_bucket_step;
    }
    if (seen + over_fine >= target) return large_min_bytes - 1;
    return large_min_bytes;
}
