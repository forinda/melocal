// SPDX-License-Identifier: MIT

//! Recent numbers for one container: an hour in detail, a day summarised
//! (#12), in bounded memory and never written to disk.
//!
//! Two rings, not one. A second of detail for a whole day would be 86,400
//! samples a container, and on a machine with 46 of them that is memory
//! spent on numbers nobody will look at: what happened at 14:23:07
//! yesterday is not a question anyone asks, but "was it busy yesterday
//! afternoon" is. So the recent hour is kept sample by sample, and older
//! samples are folded into one bucket a minute with their high, low and
//! mean, which answers the second question at a fraction of the cost.
//!
//! These are not saved. Metrics are the one thing in the store that is
//! cheaper to re-measure than to persist: a restart gets real numbers
//! within a second, and writing them would mean a disk write per
//! container per second forever.

const std = @import("std");

/// One reading, as a panel would draw it.
pub const Sample = struct {
    at_ms: i64,
    cpu_percent: f32 = 0,
    memory_bytes: u64 = 0,
    rx_bytes: u64 = 0,
    tx_bytes: u64 = 0,
};

/// A minute of samples, folded.
pub const Bucket = struct {
    /// The minute this covers, as a count of minutes since the epoch.
    minute: i64,
    samples: u32 = 0,
    cpu_high: f32 = 0,
    cpu_low: f32 = 0,
    cpu_total: f64 = 0,
    memory_high: u64 = 0,
    memory_low: u64 = 0,
    memory_total: u128 = 0,

    pub fn cpuMean(b: Bucket) f32 {
        if (b.samples == 0) return 0;
        return @floatCast(b.cpu_total / @as(f64, @floatFromInt(b.samples)));
    }

    pub fn memoryMean(b: Bucket) u64 {
        if (b.samples == 0) return 0;
        return @intCast(b.memory_total / b.samples);
    }
};

/// How much is kept, and how.
pub const detail_seconds = 60 * 60;
pub const summary_minutes = 60 * 24;

/// An hour of samples and a day of minutes, for one container.
///
/// Both rings are allocated once, at their full size, so a container
/// that has been up for a week costs exactly what one up for a minute
/// does. There is no growth to go wrong.
pub const Series = struct {
    detail: []Sample,
    detail_len: usize = 0,
    detail_next: usize = 0,

    summary: []Bucket,
    summary_len: usize = 0,
    summary_next: usize = 0,

    /// The minute currently being folded, not yet in `summary`.
    open_bucket: ?Bucket = null,

    pub fn init(gpa: std.mem.Allocator) !Series {
        const detail = try gpa.alloc(Sample, detail_seconds);
        errdefer gpa.free(detail);
        const summary = try gpa.alloc(Bucket, summary_minutes);
        return .{ .detail = detail, .summary = summary };
    }

    pub fn deinit(s: *Series, gpa: std.mem.Allocator) void {
        gpa.free(s.detail);
        gpa.free(s.summary);
        s.* = undefined;
    }

    /// What one series costs, whatever has happened to it.
    pub fn bytes() usize {
        return detail_seconds * @sizeOf(Sample) + summary_minutes * @sizeOf(Bucket);
    }

    pub fn push(s: *Series, sample: Sample) void {
        // The detail ring: the oldest sample is overwritten once an hour
        // of them is held.
        s.detail[s.detail_next] = sample;
        s.detail_next = (s.detail_next + 1) % s.detail.len;
        if (s.detail_len < s.detail.len) s.detail_len += 1;

        s.fold(sample);
    }

    /// Adds a sample to the minute it belongs to, closing the previous
    /// minute when one rolls over.
    fn fold(s: *Series, sample: Sample) void {
        const minute = @divFloor(sample.at_ms, std.time.ms_per_min);

        if (s.open_bucket) |*open| {
            if (open.minute == minute) {
                add(open, sample);
                return;
            }
            // A sample from before the open minute is out of order, which
            // a clock stepping back can produce. It is counted in the
            // open minute rather than closing it early and leaving a
            // bucket that covers nothing.
            if (minute < open.minute) {
                add(open, sample);
                return;
            }
            s.close(open.*);
        }

        var fresh: Bucket = .{
            .minute = minute,
            .cpu_low = sample.cpu_percent,
            .memory_low = sample.memory_bytes,
        };
        add(&fresh, sample);
        s.open_bucket = fresh;
    }

    fn add(b: *Bucket, sample: Sample) void {
        if (b.samples == 0) {
            b.cpu_low = sample.cpu_percent;
            b.memory_low = sample.memory_bytes;
        }
        b.samples += 1;
        b.cpu_high = @max(b.cpu_high, sample.cpu_percent);
        b.cpu_low = @min(b.cpu_low, sample.cpu_percent);
        b.cpu_total += sample.cpu_percent;
        b.memory_high = @max(b.memory_high, sample.memory_bytes);
        b.memory_low = @min(b.memory_low, sample.memory_bytes);
        b.memory_total += sample.memory_bytes;
    }

    fn close(s: *Series, bucket: Bucket) void {
        s.summary[s.summary_next] = bucket;
        s.summary_next = (s.summary_next + 1) % s.summary.len;
        if (s.summary_len < s.summary.len) s.summary_len += 1;
    }

    /// The samples held, oldest first, written into `out`.
    ///
    /// A ring read in place would come back wrapped, which no caller
    /// wants; `out` must be at least `detail_len` long.
    pub fn samples(s: *const Series, out: []Sample) []const Sample {
        const n = @min(s.detail_len, out.len);
        const start = (s.detail_next + s.detail.len - s.detail_len) % s.detail.len;
        for (0..n) |i| out[i] = s.detail[(start + i) % s.detail.len];
        return out[0..n];
    }

    /// The closed minutes, oldest first. The minute in progress is not
    /// among them: it is not finished, so its high and low would move.
    pub fn buckets(s: *const Series, out: []Bucket) []const Bucket {
        const n = @min(s.summary_len, out.len);
        const start = (s.summary_next + s.summary.len - s.summary_len) % s.summary.len;
        for (0..n) |i| out[i] = s.summary[(start + i) % s.summary.len];
        return out[0..n];
    }

    /// The newest sample, or null if none has arrived.
    pub fn latest(s: *const Series) ?Sample {
        if (s.detail_len == 0) return null;
        return s.detail[(s.detail_next + s.detail.len - 1) % s.detail.len];
    }
};

const testing = std.testing;

test "an hour is kept in detail, and the oldest falls off" {
    const gpa = testing.allocator;
    var series = try Series.init(gpa);
    defer series.deinit(gpa);

    // Two hours, a sample a second. The first hour should be gone.
    for (0..detail_seconds * 2) |i| {
        series.push(.{
            .at_ms = @as(i64, @intCast(i)) * std.time.ms_per_s,
            .cpu_percent = @floatFromInt(i % 100),
            .memory_bytes = i,
        });
    }

    try testing.expectEqual(detail_seconds, series.detail_len);

    const out = try gpa.alloc(Sample, detail_seconds);
    defer gpa.free(out);
    const got = series.samples(out);

    try testing.expectEqual(detail_seconds, got.len);
    // Oldest first, and the oldest is the start of the second hour.
    try testing.expectEqual(@as(u64, detail_seconds), got[0].memory_bytes);
    try testing.expectEqual(@as(u64, detail_seconds * 2 - 1), got[got.len - 1].memory_bytes);
    try testing.expectEqual(got[got.len - 1].memory_bytes, series.latest().?.memory_bytes);
}

test "older samples become one bucket a minute, with a high, low and mean" {
    const gpa = testing.allocator;
    var series = try Series.init(gpa);
    defer series.deinit(gpa);

    // Three minutes of samples, a second apart, CPU climbing 0..59 each
    // minute so the high, low and mean are all known.
    for (0..180) |i| {
        series.push(.{
            .at_ms = @as(i64, @intCast(i)) * std.time.ms_per_s,
            .cpu_percent = @floatFromInt(i % 60),
            .memory_bytes = 1000 + (i % 60),
        });
    }

    var out: [summary_minutes]Bucket = undefined;
    const got = series.buckets(&out);

    // Two minutes closed; the third is still open, so it is not offered:
    // its high and low would still move.
    try testing.expectEqual(@as(usize, 2), got.len);

    for (got) |b| {
        try testing.expectEqual(@as(u32, 60), b.samples);
        try testing.expectEqual(@as(f32, 59), b.cpu_high);
        try testing.expectEqual(@as(f32, 0), b.cpu_low);
        // 0..59 averages 29.5.
        try testing.expect(@abs(b.cpuMean() - 29.5) < 0.01);
        try testing.expectEqual(@as(u64, 1059), b.memory_high);
        try testing.expectEqual(@as(u64, 1000), b.memory_low);
        try testing.expectEqual(@as(u64, 1029), b.memoryMean());
    }

    // And they are in order.
    try testing.expectEqual(got[0].minute + 1, got[1].minute);
}

test "a day of minutes is kept, and memory does not grow with time" {
    const gpa = testing.allocator;
    var series = try Series.init(gpa);
    defer series.deinit(gpa);

    // Two days, a sample a minute: cheap to drive, and every sample
    // closes a bucket.
    for (0..summary_minutes * 2) |i| {
        series.push(.{
            .at_ms = @as(i64, @intCast(i)) * std.time.ms_per_min,
            .cpu_percent = 1,
            .memory_bytes = i,
        });
    }

    try testing.expectEqual(summary_minutes, series.summary_len);

    var out: [summary_minutes]Bucket = undefined;
    const got = series.buckets(&out);
    try testing.expectEqual(summary_minutes, got.len);
    // Oldest first, and a day old at most.
    try testing.expectEqual(got[0].minute + summary_minutes - 1, got[got.len - 1].minute);

    // Both rings were allocated once and never resized, so a container
    // up for a week costs what one up for a minute does.
    try testing.expectEqual(detail_seconds, series.detail.len);
    try testing.expectEqual(summary_minutes, series.summary.len);
}

test "one series has a known, bounded cost" {
    // Worth knowing before melocal keeps one of these per container: a
    // machine with 46 containers multiplies whatever this is.
    const per = Series.bytes();
    try testing.expect(per < 1 << 20);
    // And the figure itself, so a field added to Sample is noticed here
    // rather than in somebody's memory use.
    try testing.expectEqual(detail_seconds * @sizeOf(Sample) + summary_minutes * @sizeOf(Bucket), per);
}

test "a clock that steps backwards does not open a bucket covering nothing" {
    const gpa = testing.allocator;
    var series = try Series.init(gpa);
    defer series.deinit(gpa);

    // Suspend and resume, or an NTP correction, can hand out a timestamp
    // older than the last one.
    series.push(.{ .at_ms = 5 * std.time.ms_per_min, .cpu_percent = 10 });
    series.push(.{ .at_ms = 5 * std.time.ms_per_min + 1000, .cpu_percent = 20 });
    series.push(.{ .at_ms = 2 * std.time.ms_per_min, .cpu_percent = 30 });

    // The late arrival joined the open minute rather than closing it and
    // starting one for minute 2, which would have left a bucket out of
    // order and one covering a single sample.
    try testing.expectEqual(@as(usize, 0), series.summary_len);
    const open = series.open_bucket.?;
    try testing.expectEqual(@as(u32, 3), open.samples);
    try testing.expectEqual(@as(f32, 30), open.cpu_high);
    try testing.expectEqual(@as(f32, 10), open.cpu_low);

    // Every sample is still in the detail ring, in arrival order.
    try testing.expectEqual(@as(usize, 3), series.detail_len);
}
