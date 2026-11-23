//! Major pacing from what the last cycle cost and what it returned.
//!
//! The growth rule (`Registry.resetGrowthThreshold`) lets the account reach a
//! fixed multiple of the live set before the next major. That multiple is the
//! steady-state ratio of peak to live memory, and it is the same for a
//! workload whose majors are nearly free as for one that spends a third of
//! its time in them. It also ratchets: a major that happens to run at a
//! transient high sets the next threshold from that high (typescript-octane
//! peaked at 254, 356 or 427 MB from run to run).
//!
//! The pacer keeps the rule as the upper bound and lowers the threshold when
//! the last cycle shows the heap can afford it:
//!
//! - It measures the cycle: how long the mutator took to grow the account by
//!   how much, and how long the major took. The headroom that would make the
//!   next major cost a target share of the time follows directly.
//! - The target share depends on what the major returned. A major that freed
//!   little found a heap that is growing, and collecting such a heap sooner
//!   costs time and returns nothing; one that freed a third found churn,
//!   where headroom is garbage waiting. The share runs from
//!   `growth_overhead_permille` to `churn_overhead_permille` between the two.
//! - Headroom below the largest account a major has started from is memory
//!   the process has already used, so the threshold never drops under that
//!   (still bounded by the rule).
//!
//! Measured on the 26 memory-heavy JetStream cases: peak RSS -7%, time +0.7%
//! (typescript-octane 254-427 -> 150-230 MB, web-ssr -24%, mobx-startup -17%,
//! pdfjs -14%). The same share for growing and churning heaps cost twice the
//! time (first-inspector-code-load +7%, babylonjs-startup +9%) for two more
//! points of memory; gating on yield instead of scaling by it gave the memory
//! back.
//!
//! Timing makes the collection schedule depend on the machine, so the pacer
//! is off in test builds, where thresholds stay a function of the heap alone.

const std = @import("std");
const builtin = @import("builtin");

pub const Pacer = struct {
    enabled: bool = !builtin.is_test,
    /// Clock and account when the major in progress started; zero outside one.
    major_start_ns: u64 = 0,
    bytes_at_major_start: usize = 0,
    /// Clock and account when the previous major completed; zero before any.
    last_major_end_ns: u64 = 0,
    live_after_last_major: usize = 0,
    /// Largest account a major has started from.
    peak_bytes: usize = 0,

    /// Share of time a major may cost when it freed `churn_yield_permille`
    /// of the account or more, and when it freed `growth_yield_permille` or
    /// less.
    pub const churn_overhead_permille: u64 = 100;
    pub const growth_overhead_permille: u64 = 30;
    pub const churn_yield_permille: u64 = 300;
    pub const growth_yield_permille: u64 = 100;
    /// One cycle may change the headroom by at most this factor relative to
    /// the growth it measured: a single short or long cycle is not a trend.
    pub const max_step: usize = 4;

    pub fn beginMajor(self: *Pacer, now_ns: u64, bytes: usize) void {
        self.major_start_ns = now_ns;
        self.bytes_at_major_start = bytes;
        self.peak_bytes = @max(self.peak_bytes, bytes);
    }

    /// The threshold for the cycle that starts now. `rule_threshold` is what
    /// the growth rule allows and `floor_threshold` the least it may be
    /// (`live` plus the small-heap headroom); the result lies between them.
    pub fn endMajor(self: *Pacer, now_ns: u64, live: usize, rule_threshold: usize, floor_threshold: usize) usize {
        std.debug.assert(floor_threshold >= live and rule_threshold >= floor_threshold);
        const started_ns = self.major_start_ns;
        const ended_before_ns = self.last_major_end_ns;
        const grew_from = self.live_after_last_major;
        self.major_start_ns = 0;
        self.last_major_end_ns = now_ns;
        self.live_after_last_major = live;

        // The first major, a major whose start was not seen, or a clock that
        // did not advance: nothing measured, the rule stands.
        if (started_ns == 0 or ended_before_ns == 0 or started_ns <= ended_before_ns or now_ns <= started_ns) return rule_threshold;
        const before = self.bytes_at_major_start;
        const growth = before -| grew_from;
        if (growth == 0) return rule_threshold;

        const major_ns = now_ns - started_ns;
        const mutator_ns = started_ns - ended_before_ns;
        const yield_permille: u64 = @intCast(@as(u128, before -| live) * 1000 / before);
        const overhead_permille = if (yield_permille <= growth_yield_permille)
            growth_overhead_permille
        else if (yield_permille >= churn_yield_permille)
            churn_overhead_permille
        else
            growth_overhead_permille + (churn_overhead_permille - growth_overhead_permille) *
                (yield_permille - growth_yield_permille) / (churn_yield_permille - growth_yield_permille);

        // Mutator time the next cycle needs for the major to cost its share,
        // and the growth that takes at the rate just measured.
        const target_mutator_ns = @as(u128, major_ns) * (1000 - overhead_permille) / overhead_permille;
        var headroom: u128 = @as(u128, growth) * target_mutator_ns / mutator_ns;
        headroom = @min(headroom, @as(u128, growth) * max_step);
        headroom = @max(headroom, growth / max_step);

        const reused = @min(self.peak_bytes, rule_threshold);
        const paced: usize = @intCast(@min(@as(u128, live) + headroom, rule_threshold));
        return @max(@max(paced, floor_threshold), reused);
    }
};

const mb: usize = 1024 * 1024;
const ms: u64 = 1_000_000;

fn cycle(pacer: *Pacer, start_ns: u64, bytes: usize, major_ns: u64, live: usize, rule: usize) usize {
    pacer.beginMajor(start_ns, bytes);
    return pacer.endMajor(start_ns + major_ns, live, rule, live + mb);
}

test "the first major keeps the rule's threshold" {
    var pacer: Pacer = .{ .enabled = true };
    try std.testing.expectEqual(40 * mb, cycle(&pacer, 100 * ms, 20 * mb, 5 * ms, 20 * mb, 40 * mb));
    // A major whose start was not recorded measures nothing either.
    try std.testing.expectEqual(40 * mb, pacer.endMajor(900 * ms, 20 * mb, 40 * mb, 21 * mb));
}

test "cheap majors over a churning heap shrink the headroom, bounded per cycle" {
    var pacer: Pacer = .{ .enabled = true };
    _ = cycle(&pacer, 100 * ms, 20 * mb, 5 * ms, 20 * mb, 40 * mb);
    // 20 MB of growth took 2 s and the major 10 ms, freeing half the account:
    // a 10% share needs 90 ms of mutator, i.e. 0.9 MB -- but one cycle moves
    // the headroom by at most a factor of four, so 5 MB.
    const start = 105 * ms + 2000 * ms;
    const paced = cycle(&pacer, start, 40 * mb, 10 * ms, 20 * mb, 40 * mb);
    // The footprint already reached (40 MB) is free to refill.
    try std.testing.expectEqual(40 * mb, paced);
    // With a rule that allows more than the footprint the pacer does not go
    // past the footprint on its own.
    var fresh: Pacer = .{ .enabled = true };
    _ = cycle(&fresh, 100 * ms, 20 * mb, 5 * ms, 20 * mb, 40 * mb);
    fresh.peak_bytes = 0;
    fresh.beginMajor(start, 40 * mb);
    fresh.peak_bytes = 22 * mb;
    try std.testing.expectEqual(25 * mb, fresh.endMajor(start + 10 * ms, 20 * mb, 40 * mb, 21 * mb));
}

test "expensive majors keep the rule's threshold" {
    var pacer: Pacer = .{ .enabled = true };
    _ = cycle(&pacer, 100 * ms, 100 * mb, 50 * ms, 100 * mb, 250 * mb);
    // 150 MB of growth in 100 ms against a 60 ms major: a 10% share would
    // need 540 ms of mutator, more headroom than the rule allows.
    const paced = cycle(&pacer, 150 * ms + 100 * ms, 250 * mb, 60 * ms, 100 * mb, 250 * mb);
    try std.testing.expectEqual(250 * mb, paced);
}

test "a growing heap is paced for the low share, a churning one for the high share" {
    // Same cycle timing; the only difference is how much the major freed.
    var growing: Pacer = .{ .enabled = true };
    _ = cycle(&growing, 100 * ms, 10 * mb, 5 * ms, 10 * mb, 20 * mb);
    growing.peak_bytes = 0;
    growing.beginMajor(105 * ms + 400 * ms, 20 * mb);
    growing.peak_bytes = 0;
    // Nothing freed: 3% share of a 10 ms major is 323.3 ms of mutator, at
    // 10 MB per 400 ms that is 8.08 MB.
    const grown = growing.endMajor(505 * ms + 10 * ms, 20 * mb, 50 * mb, 21 * mb);
    const low_share_ns: u64 = 10 * ms * 970 / 30;
    try std.testing.expectEqual(20 * mb + @as(usize, @intCast(@as(u128, 10 * mb) * low_share_ns / (400 * ms))), grown);

    var churning: Pacer = .{ .enabled = true };
    _ = cycle(&churning, 100 * ms, 10 * mb, 5 * ms, 10 * mb, 20 * mb);
    churning.beginMajor(105 * ms + 400 * ms, 20 * mb);
    churning.peak_bytes = 0;
    // Half freed: 10% share is 90 ms of mutator, 2.25 MB -- raised to a
    // quarter of the measured growth, 2.5 MB.
    const churned = churning.endMajor(505 * ms + 10 * ms, 10 * mb, 25 * mb, 11 * mb);
    try std.testing.expectEqual(10 * mb + (10 * mb) / 4, churned);
}

test "the threshold never falls under the small-heap floor" {
    var pacer: Pacer = .{ .enabled = true };
    _ = cycle(&pacer, 100 * ms, 2 * mb, 1 * ms, 1 * mb, 3 * mb);
    pacer.beginMajor(101 * ms + 5000 * ms, 3 * mb);
    pacer.peak_bytes = 0;
    try std.testing.expectEqual(2 * mb, pacer.endMajor(5101 * ms + 1 * ms, 1 * mb, 3 * mb, 2 * mb));
}
