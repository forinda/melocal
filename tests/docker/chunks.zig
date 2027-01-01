// SPDX-License-Identifier: MIT

//! Tests for `src/docker/chunks.zig`.

const std = @import("std");
const melocal = @import("melocal");
const subject = melocal.docker.chunks;

const Chunks = melocal.docker.chunks.Chunks;

const testing = std.testing;

test "bytes with no chunk header in them do not grow the buffer forever" {
    const gpa = testing.allocator;
    var chunks: Chunks = .{};
    defer chunks.deinit(gpa);

    // An engine that is not speaking chunked, or a body read out of step
    // with its framing. Waiting for a CRLF that never comes would hold
    // every byte sent, for as long as it kept coming.
    var junk: [Chunks.max_header + 1]u8 = undefined;
    @memset(&junk, 'x');
    try chunks.push(gpa, &junk);
    try testing.expectError(error.BadChunkHeader, chunks.next(gpa));

    // A header still arriving in pieces is not refused: only one longer
    // than any real header is.
    var slow: Chunks = .{};
    defer slow.deinit(gpa);
    // "hello world" is 11 bytes, 'b' in hex, and the header arrives
    // split from the CRLF that ends it.
    try slow.push(gpa, "b");
    try testing.expectEqual(@as(?[]const u8, null), try slow.next(gpa));
    try slow.push(gpa, "\r\nhello world\r\n");
    try testing.expectEqualStrings("hello world", (try slow.next(gpa)).?);
}

test "a malformed chunk header is an error, not a wrong read" {
    const gpa = testing.allocator;

    for ([_][]const u8{
        "zzzz\r\nhello\r\n",
        "1000000\r\n", // past max_chunk
    }) |bad| {
        var chunks: Chunks = .{};
        defer chunks.deinit(gpa);
        try chunks.push(gpa, bad);
        try testing.expect(std.meta.isError(chunks.next(gpa)));
    }

    // A payload whose trailing CRLF is wrong is refused too.
    var chunks: Chunks = .{};
    defer chunks.deinit(gpa);
    try chunks.push(gpa, "5\r\nhelloXX");
    try testing.expectError(error.BadChunkHeader, chunks.next(gpa));
}

test "the zero-length chunk ends the body" {
    const gpa = testing.allocator;
    var chunks: Chunks = .{};
    defer chunks.deinit(gpa);

    try chunks.push(gpa, "5\r\nhello\r\n0\r\n\r\n");
    const first = (try chunks.next(gpa)).?;
    try testing.expectEqualStrings("hello", first);
    try testing.expectEqual(@as(?[]const u8, null), try chunks.next(gpa));
    try testing.expect(chunks.done);
}
