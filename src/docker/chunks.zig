// SPDX-License-Identifier: MIT

//! Chunked transfer encoding, decoded from bytes that arrive in pieces.
//!
//! Every long-lived Docker endpoint uses it: `/events`, `/stats` and
//! container logs. std's chunk reader wants to fill its buffer, which
//! would block a frame, so this one only ever returns what it already
//! holds and keeps the rest until more arrives.
//!
//! Kept apart from the socket so it can be tested against recorded bytes
//! fed in any split, which is the only way to be sure a chunk broken
//! across two reads is handled. That split is the normal case on a
//! socket, not an unlucky one.

const std = @import("std");

pub const Chunks = struct {
    /// Bytes read but not yet consumed.
    buf: std.ArrayList(u8) = .empty,
    /// The chunk just decoded, copied out so that consuming the raw
    /// bytes cannot invalidate it.
    payload: std.ArrayList(u8) = .empty,
    /// Bytes still owed for the chunk being read, or null between chunks.
    remaining: ?usize = null,
    /// The body said it was finished (a zero-length chunk).
    done: bool = false,

    pub const max_chunk = 1 << 20;
    /// The longest a chunk's length line may be before it is refused.
    /// max_chunk needs five hex digits, and Docker sends no chunk
    /// extensions, so this is already generous. Without it, bytes with
    /// no CRLF in them grow the buffer without limit: the decoder would
    /// keep waiting for the end of a header line that never comes.
    pub const max_header = 64;

    pub fn deinit(c: *Chunks, gpa: std.mem.Allocator) void {
        c.buf.deinit(gpa);
        c.payload.deinit(gpa);
        c.* = .{};
    }

    pub fn push(c: *Chunks, gpa: std.mem.Allocator, bytes: []const u8) !void {
        try c.buf.appendSlice(gpa, bytes);
    }

    /// The next complete chunk's payload, or null when more bytes are
    /// needed. Valid until the next call to `next`.
    pub fn next(c: *Chunks, gpa: std.mem.Allocator) !?[]const u8 {
        while (true) {
            if (c.done) return null;

            if (c.remaining == null) {
                // A chunk starts with its length in hex, then CRLF.
                const crlf = std.mem.indexOf(u8, c.buf.items, "\r\n") orelse {
                    if (c.buf.items.len > max_header) return error.BadChunkHeader;
                    return null;
                };
                const header = c.buf.items[0..crlf];
                // A chunk extension follows a semicolon; Docker sends none.
                const semi = std.mem.indexOfScalar(u8, header, ';') orelse header.len;
                const len = std.fmt.parseInt(usize, std.mem.trim(u8, header[0..semi], " "), 16) catch
                    return error.BadChunkHeader;
                if (len > max_chunk) return error.ChunkTooLarge;
                c.remaining = len;
                try c.consume(gpa, crlf + 2);
                if (len == 0) {
                    c.done = true;
                    return null;
                }
                continue;
            }

            const want = c.remaining.?;
            // The payload, then its trailing CRLF.
            if (c.buf.items.len < want + 2) return null;
            if (!std.mem.eql(u8, c.buf.items[want .. want + 2], "\r\n")) return error.BadChunkHeader;

            // Copied out before the raw bytes are dropped: returning a
            // slice into `buf` and consuming it later is a contract
            // nobody remembers, and an event is a few hundred bytes.
            c.payload.clearRetainingCapacity();
            try c.payload.appendSlice(gpa, c.buf.items[0..want]);
            c.remaining = null;
            try c.consume(gpa, want + 2);
            return c.payload.items;
        }
    }

    fn consume(c: *Chunks, gpa: std.mem.Allocator, n: usize) !void {
        _ = gpa;
        std.mem.copyForwards(u8, c.buf.items, c.buf.items[n..]);
        c.buf.shrinkRetainingCapacity(c.buf.items.len - n);
    }
};
