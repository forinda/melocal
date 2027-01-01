// SPDX-License-Identifier: MIT

//! Tests for `src/docker/logs.zig`.

const std = @import("std");
const melocal = @import("melocal");
const subject = melocal.docker.logs;

const Frames = subject.Frames;
const Lines = subject.Lines;
const Query = subject.Query;

const Stream = subject.Stream;

const Frame = subject.Frame;

const testing = std.testing;

/// Real output from a container on this machine, paths and names scrubbed,
/// framing byte-for-byte as the engine sent it: 40 stdout frames.
const recorded = @embedFile("testdata/logs-1.51.bin");
/// A container that wrote to both streams. The engine sent both stdout
/// frames before both stderr ones, rather than in the order they were
/// written: the two streams are each in order, but not merged in time.
const recorded_mixed = @embedFile("testdata/logs-mixed-1.51.bin");

test "recorded frames decode, and the header stays out of the text" {
    const gpa = testing.allocator;
    var frames: Frames = .init(false);
    defer frames.deinit(gpa);

    try frames.push(gpa, recorded);

    var count: usize = 0;
    while (try frames.next()) |frame| : (count += 1) {
        try testing.expectEqual(Stream.stdout, frame.stream);
        // The giveaway for reading framed output as raw: the header's own
        // bytes land at the start of the text.
        try testing.expect(frame.bytes.len == 0 or frame.bytes[0] != 1);
        try testing.expect(std.mem.indexOfScalar(u8, frame.bytes, 0) == null);
    }
    try testing.expectEqual(@as(usize, 40), count);
}

test "stdout and stderr stay apart" {
    const gpa = testing.allocator;
    var frames: Frames = .init(false);
    defer frames.deinit(gpa);

    try frames.push(gpa, recorded_mixed);

    var out: usize = 0;
    var err: usize = 0;
    var saw_warning = false;
    while (try frames.next()) |frame| {
        switch (frame.stream) {
            .stdout => out += 1,
            .stderr => {
                err += 1;
                if (std.mem.indexOf(u8, frame.bytes, "warning") != null) saw_warning = true;
            },
            .stdin => unreachable,
        }
    }
    try testing.expectEqual(@as(usize, 2), out);
    try testing.expectEqual(@as(usize, 2), err);
    // The warning went to stderr and must not be filed as ordinary output:
    // this is the whole point of the framing.
    try testing.expect(saw_warning);
}

test "a frame split across reads is put back together" {
    const gpa = testing.allocator;

    // The engine's frames do not line up with a socket's reads, so every
    // split has to give the same frames. A header broken across two reads
    // is the case that reading eagerly gets wrong.
    for ([_]usize{ 1, 3, 7, 8, 9, 64, 500 }) |step| {
        var frames: Frames = .init(false);
        defer frames.deinit(gpa);

        var joined: std.ArrayList(u8) = .empty;
        defer joined.deinit(gpa);

        var sent: usize = 0;
        var count: usize = 0;
        while (sent < recorded.len) {
            const end = @min(sent + step, recorded.len);
            try frames.push(gpa, recorded[sent..end]);
            sent = end;
            while (try frames.next()) |frame| : (count += 1) {
                try joined.appendSlice(gpa, frame.bytes);
            }
        }

        try testing.expectEqual(@as(usize, 40), count);
        // And the text is the same whatever the split.
        var whole: Frames = .init(false);
        defer whole.deinit(gpa);
        try whole.push(gpa, recorded);
        var expected: std.ArrayList(u8) = .empty;
        defer expected.deinit(gpa);
        while (try whole.next()) |frame| try expected.appendSlice(gpa, frame.bytes);
        try testing.expectEqualStrings(expected.items, joined.items);
    }
}

test "a TTY container's output is not read as frames" {
    const gpa = testing.allocator;

    // With a TTY there is no header. Read as framed, "hello" would be a
    // stream byte of 'h' and a length taken from "lo\nwo", which is how a
    // reader ends up waiting for a gigabyte that is never sent.
    const raw = "hello\nworld\n";

    var tty: Frames = .init(true);
    defer tty.deinit(gpa);
    try tty.push(gpa, raw);
    const frame = (try tty.next()).?;
    try testing.expectEqual(Stream.stdout, frame.stream);
    try testing.expectEqualStrings(raw, frame.bytes);
    try testing.expectEqual(@as(?Frame, null), try tty.next());

    // The same bytes read as framed are refused, not guessed at: 'h' is
    // not a stream any container has.
    var framed: Frames = .init(false);
    defer framed.deinit(gpa);
    try framed.push(gpa, raw);
    try testing.expectError(error.BadStreamByte, framed.next());
}

test "a frame claiming to be huge is refused" {
    const gpa = testing.allocator;
    var frames: Frames = .init(false);
    defer frames.deinit(gpa);

    // A length read out of step with the stream, or a hostile one.
    try frames.push(gpa, &[_]u8{ 1, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF });
    try testing.expectError(error.FrameTooLarge, frames.next());
}

test "following a chatty container does not grow without bound" {
    const gpa = testing.allocator;
    var frames: Frames = .init(false);
    defer frames.deinit(gpa);

    // Replay the same output many times, as a follow would over hours.
    try frames.push(gpa, recorded);
    while (try frames.next()) |_| {}
    const settled = frames.buf.capacity;

    for (0..500) |_| {
        try frames.push(gpa, recorded);
        while (try frames.next()) |_| {}
    }

    // The read part is reclaimed, so the buffer settles instead of
    // keeping every frame ever decoded.
    try testing.expectEqual(settled, frames.buf.capacity);
}

test "old lines drop, and the count says how many" {
    const gpa = testing.allocator;
    var lines: Lines = .init(3);
    defer lines.deinit(gpa);

    try lines.append(gpa, .{ .stream = .stdout, .bytes = "one\ntwo\nthree\nfour\nfive\n" });

    // Only the newest three are kept: a container that logs forever is
    // otherwise a memory leak with a scrollbar.
    try testing.expectEqual(@as(usize, 3), lines.items.items.len);
    try testing.expectEqualStrings("three", lines.get(0));
    try testing.expectEqualStrings("four", lines.get(1));
    try testing.expectEqualStrings("five", lines.get(2));
    // And the UI can say so, rather than presenting a partial history as
    // if it were the whole of it.
    try testing.expectEqual(@as(usize, 2), lines.dropped);
}

test "lines keep their stream, blank lines, and drop the carriage return" {
    const gpa = testing.allocator;
    var lines: Lines = .init(100);
    defer lines.deinit(gpa);

    try lines.append(gpa, .{ .stream = .stdout, .bytes = "out\n" });
    try lines.append(gpa, .{ .stream = .stderr, .bytes = "boom\r\n" });
    // A blank line inside output is a line; the empty piece after a
    // trailing newline is not.
    try lines.append(gpa, .{ .stream = .stdout, .bytes = "a\n\nb\n" });

    try testing.expectEqual(@as(usize, 5), lines.items.items.len);
    try testing.expectEqual(Stream.stdout, lines.items.items[0].stream);
    try testing.expectEqual(Stream.stderr, lines.items.items[1].stream);
    // Docker does not strip the carriage return a Windows-built image
    // writes, and a log view showing it as a glyph looks broken.
    try testing.expectEqualStrings("boom", lines.get(1));
    try testing.expectEqualStrings("", lines.get(3));
    try testing.expectEqualStrings("b", lines.get(4));
    try testing.expectEqual(@as(usize, 0), lines.dropped);
}

test "a long follow reclaims the text of dropped lines" {
    const gpa = testing.allocator;
    var lines: Lines = .init(50);
    defer lines.deinit(gpa);

    for (0..200) |i| {
        var buf: [64]u8 = undefined;
        const text = try std.fmt.bufPrint(&buf, "line {d} of a container that never stops\n", .{i});
        try lines.append(gpa, .{ .stream = .stdout, .bytes = text });
    }
    const settled = lines.text.capacity;

    for (200..5000) |i| {
        var buf: [64]u8 = undefined;
        const text = try std.fmt.bufPrint(&buf, "line {d} of a container that never stops\n", .{i});
        try lines.append(gpa, .{ .stream = .stdout, .bytes = text });
    }

    try testing.expectEqual(@as(usize, 50), lines.items.items.len);
    try testing.expectEqual(@as(usize, 4950), lines.dropped);
    // The text of dropped lines is reclaimed, not merely forgotten.
    try testing.expectEqual(settled, lines.text.capacity);
    // And the lines still read correctly after compaction moved them.
    try testing.expectEqualStrings("line 4999 of a container that never stops", lines.get(49));
}

test "the query says what it asks for" {
    var buf: [256]u8 = undefined;

    var w: std.Io.Writer = .fixed(&buf);
    try (Query{}).format(&w);
    try testing.expectEqualStrings(
        "?stdout=true&stderr=true&follow=false&timestamps=false&tail=100",
        w.buffered(),
    );

    // A follow with no tail limit, from a point in time.
    w = .fixed(&buf);
    try (Query{ .follow = true, .tail = null, .since = 1700000000, .timestamps = true }).format(&w);
    try testing.expectEqualStrings(
        "?stdout=true&stderr=true&follow=true&timestamps=true&tail=all&since=1700000000",
        w.buffered(),
    );
}
