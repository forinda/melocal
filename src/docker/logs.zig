// SPDX-License-Identifier: MIT

//! Container logs (#16): `/containers/{id}/logs`.
//!
//! The engine sends one of two things down this endpoint, and which one
//! depends on how the container was started:
//!
//!   * **Without a TTY**, output is framed: an 8-byte header saying which
//!     stream the bytes came from and how many there are, then the bytes.
//!     That is how stdout and stderr stay apart down one connection.
//!   * **With a TTY**, there is no framing at all, because a terminal has
//!     only one stream. Everything is stdout.
//!
//! Reading framed output as raw puts the header bytes in the text, which
//! is where the `\x01\x00\x00\x00` at the start of a log line comes from.
//! Reading raw output as framed is worse: the first line's own bytes are
//! read as a length, and the reader waits for megabytes that never come.
//! So `tty` is not a detail to guess at — ask the engine and pass it.

const std = @import("std");

/// Which of the container's streams a frame came from.
pub const Stream = enum(u8) {
    stdin = 0,
    stdout = 1,
    stderr = 2,

    pub fn fromByte(b: u8) ?Stream {
        return switch (b) {
            0 => .stdin,
            1 => .stdout,
            2 => .stderr,
            else => null,
        };
    }
};

pub const Frame = struct {
    stream: Stream,
    bytes: []const u8,
};

/// The 8-byte header on every frame of a non-TTY container's output.
pub const header_len = 8;
/// Refuses a frame larger than this rather than trying to hold it: a
/// length read out of step with the stream can say four gigabytes.
pub const max_frame = 16 << 20;

pub const Error = error{
    BadStreamByte,
    FrameTooLarge,
};

/// Splits framed output into frames, from bytes that arrive in pieces.
///
/// Holds a partial frame until the rest arrives, which is the normal case
/// on a socket: a frame is split across reads far more often than not.
pub const Frames = struct {
    buf: std.ArrayList(u8) = .empty,
    /// Where the next unread frame starts. Frames are handed out by
    /// pointing into the buffer and moving this along, never by shifting
    /// bytes down: a shift would run over the payload about to be
    /// returned. The buffer is compacted when the read part outgrows the
    /// unread one.
    pos: usize = 0,
    tty: bool,

    pub fn init(tty: bool) Frames {
        return .{ .tty = tty };
    }

    pub fn deinit(f: *Frames, gpa: std.mem.Allocator) void {
        f.buf.deinit(gpa);
        f.* = undefined;
    }

    pub fn push(f: *Frames, gpa: std.mem.Allocator, bytes: []const u8) !void {
        try f.buf.appendSlice(gpa, bytes);
    }

    /// The next whole frame, or null when more bytes are needed.
    ///
    /// The returned bytes point into this decoder's buffer and stay valid
    /// only until the next call: copy anything kept.
    pub fn next(f: *Frames) Error!?Frame {
        // Reclaim what has been read, before anything is handed out: the
        // frame returned below must stay valid until the next call.
        if (f.pos > 0 and f.pos * 2 >= f.buf.items.len) f.compact();

        const avail = f.buf.items[f.pos..];
        if (avail.len == 0) return null;

        // A TTY has no framing: whatever has arrived is stdout, as it is.
        if (f.tty) {
            f.pos = f.buf.items.len;
            return .{ .stream = .stdout, .bytes = avail };
        }

        if (avail.len < header_len) return null;

        const stream = Stream.fromByte(avail[0]) orelse return error.BadStreamByte;
        const len = std.mem.readInt(u32, avail[4..8], .big);
        if (len > max_frame) return error.FrameTooLarge;

        const total = header_len + len;
        if (avail.len < total) return null;

        f.pos += total;
        return .{ .stream = stream, .bytes = avail[header_len..total] };
    }

    fn compact(f: *Frames) void {
        const rest = f.buf.items[f.pos..];
        std.mem.copyForwards(u8, f.buf.items[0..rest.len], rest);
        f.buf.shrinkRetainingCapacity(rest.len);
        f.pos = 0;
    }

    /// Drops what the decoder is holding, for a container that is gone.
    pub fn reset(f: *Frames) void {
        f.buf.clearRetainingCapacity();
        f.pos = 0;
    }
};

/// The last `capacity` lines, and a count of what fell off the back.
///
/// A container that logs forever would otherwise be a memory leak with a
/// scrollbar. The count is kept so the UI can say "earlier lines were
/// dropped" instead of quietly presenting a partial history as whole,
/// which is the difference between a log view and a misleading one.
pub const Lines = struct {
    items: std.ArrayList(Line) = .empty,
    text: std.ArrayList(u8) = .empty,
    capacity: usize,
    dropped: usize = 0,
    /// Bytes of line text dropped but not yet reclaimed, so the text
    /// buffer is compacted on a schedule rather than on every line.
    stale: usize = 0,

    pub const Line = struct {
        stream: Stream,
        start: usize,
        len: usize,
    };

    pub fn init(capacity: usize) Lines {
        return .{ .capacity = @max(capacity, 1) };
    }

    pub fn deinit(l: *Lines, gpa: std.mem.Allocator) void {
        l.items.deinit(gpa);
        l.text.deinit(gpa);
        l.* = undefined;
    }

    pub fn get(l: *const Lines, i: usize) []const u8 {
        const line = l.items.items[i];
        return l.text.items[line.start..][0..line.len];
    }

    /// Splits a frame's bytes into lines and keeps the newest ones.
    pub fn append(l: *Lines, gpa: std.mem.Allocator, frame: Frame) !void {
        var it = std.mem.splitScalar(u8, frame.bytes, '\n');
        while (it.next()) |raw| {
            // A trailing newline gives an empty last piece, which is not
            // a line. An empty line in the middle of output is.
            if (raw.len == 0 and it.rest().len == 0) break;
            const line = std.mem.trimEnd(u8, raw, "\r");
            try l.items.append(gpa, .{
                .stream = frame.stream,
                .start = l.text.items.len,
                .len = line.len,
            });
            try l.text.appendSlice(gpa, line);
            if (l.items.items.len > l.capacity) l.drop();
        }
        if (l.stale > l.text.items.len / 2) l.compact();
    }

    fn drop(l: *Lines) void {
        const gone = l.items.orderedRemove(0);
        l.dropped += 1;
        l.stale += gone.len;
    }

    /// Reclaims the text of dropped lines. Amortised: only called once
    /// the dead bytes outweigh the live ones.
    fn compact(l: *Lines) void {
        const first = if (l.items.items.len == 0) l.text.items.len else l.items.items[0].start;
        if (first == 0) return;
        const rest = l.text.items[first..];
        std.mem.copyForwards(u8, l.text.items[0..rest.len], rest);
        l.text.shrinkRetainingCapacity(rest.len);
        for (l.items.items) |*line| line.start -= first;
        l.stale = 0;
    }
};

/// What to ask the engine for.
pub const Query = struct {
    stdout: bool = true,
    stderr: bool = true,
    /// Keep the connection open and send new output as it happens.
    follow: bool = false,
    /// Only the last this-many lines, or all of them.
    tail: ?u32 = 100,
    /// Unix seconds; only output at or after this.
    since: ?i64 = null,
    /// Unix seconds; only output before this.
    until: ?i64 = null,
    timestamps: bool = false,

    /// Writes this as a query string, starting with '?'.
    pub fn format(q: Query, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("?stdout={s}&stderr={s}&follow={s}&timestamps={s}", .{
            boolean(q.stdout),
            boolean(q.stderr),
            boolean(q.follow),
            boolean(q.timestamps),
        });
        if (q.tail) |n| try w.print("&tail={d}", .{n}) else try w.writeAll("&tail=all");
        if (q.since) |t| try w.print("&since={d}", .{t});
        if (q.until) |t| try w.print("&until={d}", .{t});
    }

    fn boolean(b: bool) []const u8 {
        return if (b) "true" else "false";
    }
};
