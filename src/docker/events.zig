// SPDX-License-Identifier: MIT

//! The Docker event stream (#15): what makes the map live.
//!
//! `/events` is a long-lived chunked response, one event per chunk, and
//! the map is wrong for as long as it is down. The recovery rule is
//! blunt on purpose: if the stream drops, reconnect and list everything
//! again, because events were missed while it was gone. Replaying from a
//! timestamp and hoping is how a map quietly stops matching reality.
//!
//! Nothing here blocks. The socket is handed to zui's `Sources.watchFd`,
//! so frames are told when it is readable and `drain` reads only what has
//! arrived. A chunk split across two reads is the normal case, not an
//! unlucky one, so the decoder keeps what it cannot yet use.

const std = @import("std");
const Io = std.Io;
const Client = @import("Client.zig");
const model = @import("model.zig");
const Body = @import("stream.zig").Body;
const Chunks = @import("chunks.zig").Chunks;

/// Who an event happened to.
pub const Actor = struct {
    ID: []const u8 = "",
    Attributes: ?model.Labels = null,

    pub fn attribute(a: Actor, key: []const u8) ?[]const u8 {
        const attrs = a.Attributes orelse return null;
        return attrs.map.get(key);
    }

    /// The resource's name, which every kind of actor carries.
    pub fn name(a: Actor) ?[]const u8 {
        return a.attribute("name");
    }
};

/// One line of `/events`.
pub const Event = struct {
    Type: []const u8 = "",
    Action: []const u8 = "",
    Actor: Actor = .{},
    scope: []const u8 = "",
    time: i64 = 0,
    timeNano: i64 = 0,

    /// The kinds the map draws. Anything else is read and ignored, so a
    /// new event type from a newer engine is not an error.
    pub const Kind = enum { container, image, volume, network, other };

    pub fn kind(e: Event) Kind {
        return std.meta.stringToEnum(Kind, e.Type) orelse .other;
    }

    /// Whether this event means a resource appeared, changed or went
    /// away, as opposed to something the map does not show. `attach` and
    /// `exec_start` happen constantly and change nothing about the shape
    /// of the graph.
    pub fn changesGraph(e: Event) bool {
        if (e.kind() == .other) return false;
        const noise = [_][]const u8{ "attach", "exec_create", "exec_start", "exec_die", "top", "resize" };
        for (noise) |n| if (std.mem.startsWith(u8, e.Action, n)) return false;
        return true;
    }

    /// A container's exit code, on a `die` event. [E7] shows this rather
    /// than flickering a container in a restart loop between states.
    pub fn exitCode(e: Event) ?i64 {
        const text = e.Actor.attribute("exitCode") orelse return null;
        return std.fmt.parseInt(i64, text, 10) catch null;
    }
};

/// A connection to `/events`, readable without blocking.
/// The event stream: `/events`, decoded into `Event` values.
pub const Stream = struct {
    body: Body,

    pub fn open(gpa: std.mem.Allocator, io: Io, socket_path: []const u8, api: Client.Version) !Stream {
        return .{ .body = try .open(gpa, io, socket_path, api, "/events") };
    }

    pub fn handle(s: *const Stream) std.posix.fd_t {
        return s.body.handle();
    }

    pub fn close(s: *Stream) void {
        s.body.close();
    }

    /// Set once the engine hung up, so the caller knows to relist.
    pub fn ended(s: *const Stream) bool {
        return s.body.ended;
    }

    /// Reads whatever has arrived and calls `onEvent` for each complete
    /// event. Returns the number of events handled. Call it when the
    /// socket is readable; it never waits for more.
    ///
    /// When the engine hangs up, `ended` is set: the caller reconnects
    /// and relists, because events were missed.
    pub fn drain(
        s: *Stream,
        arena: std.mem.Allocator,
        context: anytype,
        comptime onEvent: fn (@TypeOf(context), Event) void,
    ) !usize {
        _ = try s.body.fill();

        var count: usize = 0;
        while (true) {
            const payload = try s.body.next(s.body.gpa) orelse break;
            // One event per chunk, newline-terminated.
            const line = std.mem.trim(u8, payload, " \r\n");
            if (line.len == 0) continue;
            const event = std.json.parseFromSliceLeaky(Event, arena, line, parse_options) catch continue;
            onEvent(context, event);
            count += 1;
        }
        if (s.body.chunks.done) s.body.ended = true;
        return count;
    }
};

/// Strings are copied rather than left pointing into the buffer they were
/// parsed from: `Chunks` recycles that buffer on the next chunk, so an
/// event kept past its own arrival would otherwise read recycled bytes.
/// This cost one confusing test failure; it is not worth paying twice,
/// which is why a test parses a recorded event with exactly these.
pub const parse_options: std.json.ParseOptions = .{
    .ignore_unknown_fields = true,
    .allocate = .alloc_always,
};

/// How long to wait before reconnecting, doubling to a ceiling so a
/// stopped engine is not hammered.
pub const Backoff = struct {
    ms: u32 = first,

    pub const first = 250;
    pub const ceiling = 10_000;

    pub fn next(b: *Backoff) u32 {
        const now = b.ms;
        b.ms = @min(b.ms * 2, ceiling);
        return now;
    }

    pub fn reset(b: *Backoff) void {
        b.ms = first;
    }
};
