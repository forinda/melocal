// SPDX-License-Identifier: MIT

//! The socket half of a long-lived Docker endpoint, shared by `/events`,
//! `/stats` and container logs.
//!
//! All three are the same shape: open the socket, send one GET, read past
//! the head, then read a chunked body for as long as it lasts. Only what
//! is inside the chunks differs, so only that is written per endpoint.
//!
//! Nothing here ever waits for bytes once the head is read. A frame calls
//! `fill` when `Sources.watchFd` says the socket is readable, and gets
//! back whatever had arrived.

const std = @import("std");
const Io = std.Io;

const Client = @import("Client.zig");
const Chunks = @import("chunks.zig").Chunks;

pub const Body = struct {
    gpa: std.mem.Allocator,
    io: Io,
    socket: Io.net.Stream,
    chunks: Chunks = .{},
    /// Set once the engine hung up, so the caller knows to relist.
    ended: bool = false,

    /// Opens the stream and reads past the response head, leaving the
    /// body ready. The head arrives at once, so this one read is the
    /// only blocking call here.
    pub fn open(
        gpa: std.mem.Allocator,
        io: Io,
        socket_path: []const u8,
        api: Client.Version,
        /// The path after the version, such as "/events" or
        /// "/containers/abc/stats?stream=true".
        path: []const u8,
    ) !Body {
        const address: Io.net.UnixAddress = try .init(socket_path);
        const socket = try address.connect(io);
        errdefer socket.close(io);

        var out: [512]u8 = undefined;
        var writer = socket.writer(io, &out);
        try writer.interface.print(
            "GET /v{f}{s} HTTP/1.1\r\nHost: localhost\r\n\r\n",
            .{ api, path },
        );
        try writer.interface.flush();

        var s: Body = .{ .gpa = gpa, .io = io, .socket = socket };
        errdefer s.chunks.deinit(gpa);

        // Read until the blank line that ends the head, keeping whatever
        // body bytes came with it.
        var head: std.ArrayList(u8) = .empty;
        defer head.deinit(gpa);
        while (std.mem.indexOf(u8, head.items, "\r\n\r\n") == null) {
            var buf: [4096]u8 = undefined;
            const n = try readSome(socket, io, &buf);
            if (n == 0) return error.EngineHungUp;
            try head.appendSlice(gpa, buf[0..n]);
            if (head.items.len > 16 << 10) return error.HeadTooLarge;
        }

        const split = std.mem.indexOf(u8, head.items, "\r\n\r\n").?;
        const status_line = head.items[0..@min(split, 15)];
        if (std.mem.indexOf(u8, status_line, " 200") == null) return error.EngineRefused;
        try s.chunks.push(gpa, head.items[split + 4 ..]);
        return s;
    }

    /// The socket, for `Sources.watchFd`.
    pub fn handle(s: *const Body) std.posix.fd_t {
        return s.socket.socket.handle;
    }

    pub fn close(s: *Body) void {
        s.socket.close(s.io);
        s.chunks.deinit(s.gpa);
    }

    /// Reads once into the chunk decoder. Returns false once the engine
    /// has hung up.
    ///
    /// Only call it when the frame says the socket is readable: the
    /// socket is blocking, so reading an idle one would stall the frame.
    ///
    /// Exactly one read, never a loop until the socket runs dry. The
    /// socket is blocking and `watchFd` is level-triggered, so anything
    /// left over brings the next frame straight back here. Looping would
    /// mean that a container logging faster than it is read keeps the
    /// buffer full, so the read after it blocks with no data left to
    /// return, and the window stops until the container goes quiet.
    pub fn fill(s: *Body) !bool {
        var buf: [16 << 10]u8 = undefined;
        const n = try readSome(s.socket, s.io, &buf);
        if (n == 0) {
            s.ended = true;
            return false;
        }
        try s.chunks.push(s.gpa, buf[0..n]);
        return true;
    }

    /// The next complete chunk payload, or null when more bytes are
    /// needed. Valid until the following call.
    pub fn next(s: *Body, gpa: std.mem.Allocator) !?[]const u8 {
        return s.chunks.next(gpa);
    }
};

/// Reads whatever has already arrived into `buf` and returns how much.
/// Zero means the engine hung up.
///
/// Two things this cannot be written the obvious way:
///
/// `Io.net.Stream.read` does not compile in Zig 0.17.0. It destructures
/// `ReadResult`, a struct with named fields, as if it were a tuple.
///
/// `Reader.readSliceShort` reads until the buffer is **full** or the
/// stream ends, neither of which ever happens on `/events`: asking it for
/// 16 KiB of a stream that sends 350 bytes an hour hangs until the engine
/// stops. So `fill(1)` waits for the first byte and `buffered()` takes
/// exactly what came with it, which is the "read what is there" this
/// needs. `buf` is the reader's own buffer, so the bytes are already in
/// place and nothing is copied twice.
///
/// ponytail: `fill(1)` waits if nothing has arrived. Only called from a
/// frame that `Sources.watchFd` said was readable, so a byte is there.
/// Make the socket non-blocking if that stops being true.
fn readSome(socket: Io.net.Stream, io: Io, buf: []u8) !usize {
    var stream_reader = socket.reader(io, buf);
    stream_reader.interface.fill(1) catch |err| switch (err) {
        error.EndOfStream => return 0,
        // The real cause is stashed on the reader; losing it would leave
        // the UI with nothing useful to say.
        error.ReadFailed => return stream_reader.err orelse err,
    };
    return stream_reader.interface.bufferedLen();
}
