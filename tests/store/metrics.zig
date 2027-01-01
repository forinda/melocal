// SPDX-License-Identifier: MIT

//! Tests for `src/store/metrics.zig`.

const std = @import("std");
const melocal = @import("melocal");
const subject = melocal.store.metrics;

const Series = subject.Series;

const detail_seconds = subject.detail_seconds;
const summary_minutes = subject.summary_minutes;

const Bucket = subject.Bucket;
const Sample = subject.Sample;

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
