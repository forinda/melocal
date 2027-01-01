// SPDX-License-Identifier: MIT

//! Tests for `src/docker/events.zig`.

const std = @import("std");
const melocal = @import("melocal");
const Client = melocal.docker.Client;
const model = melocal.docker.model;
const subject = melocal.docker.events;

const Backoff = subject.Backoff;
const Chunks = melocal.docker.chunks.Chunks;
const Event = subject.Event;
const Stream = subject.Stream;

const parse_options = subject.parse_options;

const testing = std.testing;

/// A real `/events` body, chunk framing and all, recorded while one
/// container was created, started, died and was removed.
const recorded = @embedFile("testdata/events-1.51.chunked");

const Collected = struct {
    list: std.ArrayList(Event) = .empty,
    gpa: std.mem.Allocator,

    fn take(c: *Collected, e: Event) void {
        c.list.append(c.gpa, e) catch unreachable;
    }
};

/// Feeds `bytes` to a decoder in pieces of `step`, parsing every event.
fn decodeInSteps(gpa: std.mem.Allocator, arena: std.mem.Allocator, bytes: []const u8, step: usize) ![]const Event {
    var chunks: Chunks = .{};
    defer chunks.deinit(gpa);

    var out: std.ArrayList(Event) = .empty;
    var i: usize = 0;
    while (i < bytes.len) {
        const end = @min(i + step, bytes.len);
        try chunks.push(gpa, bytes[i..end]);
        i = end;
        while (try chunks.next(gpa)) |payload| {
            const line = std.mem.trim(u8, payload, " \r\n");
            if (line.len == 0) continue;
            const e = try std.json.parseFromSliceLeaky(Event, arena, line, parse_options);
            try out.append(arena, e);
        }
    }
    return out.items;
}

test "a recorded event stream decodes, whole or a byte at a time" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const whole = try decodeInSteps(gpa, arena, recorded, recorded.len);
    try testing.expect(whole.len >= 6);

    // The same bytes arriving one at a time must give the same events.
    // A chunk split across reads is the normal case on a socket, so this
    // is the test that matters: 1, a prime, and a size that lands inside
    // a chunk header.
    for ([_]usize{ 1, 7, 64, 350 }) |step| {
        const split = try decodeInSteps(gpa, arena, recorded, step);
        try testing.expectEqual(whole.len, split.len);
        for (whole, split) |a, b| {
            try testing.expectEqualStrings(a.Action, b.Action);
            try testing.expectEqualStrings(a.Type, b.Type);
            try testing.expectEqualStrings(a.Actor.ID, b.Actor.ID);
            try testing.expectEqual(a.timeNano, b.timeNano);
        }
    }
}

test "the events of one container's life are recognised" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const es = try decodeInSteps(gpa, arena, recorded, recorded.len);

    var saw_create = false;
    var saw_die = false;
    var exit: ?i64 = null;
    var networks: usize = 0;
    for (es) |e| {
        switch (e.kind()) {
            .container => {
                if (std.mem.eql(u8, e.Action, "create")) saw_create = true;
                if (std.mem.eql(u8, e.Action, "die")) {
                    saw_die = true;
                    exit = e.exitCode();
                }
            },
            .network => networks += 1,
            else => {},
        }
        try testing.expect(e.Actor.ID.len > 0);
    }

    try testing.expect(saw_create);
    try testing.expect(saw_die);
    // hello-world exits cleanly, and the code is on the die event.
    try testing.expectEqual(@as(?i64, 0), exit);
    // It was connected to a network and disconnected again.
    try testing.expectEqual(@as(usize, 2), networks);
}

test "noise that changes no node is filtered, real changes are not" {
    const changes = [_]Event{
        .{ .Type = "container", .Action = "start" },
        .{ .Type = "container", .Action = "die" },
        .{ .Type = "volume", .Action = "create" },
        .{ .Type = "network", .Action = "connect" },
        .{ .Type = "image", .Action = "pull" },
    };
    for (changes) |e| try testing.expect(e.changesGraph());

    const noise = [_]Event{
        .{ .Type = "container", .Action = "attach" },
        .{ .Type = "container", .Action = "exec_create: /bin/sh" },
        .{ .Type = "container", .Action = "exec_start: /bin/sh" },
        .{ .Type = "container", .Action = "resize" },
        // A type this version has never heard of is read and ignored,
        // rather than treated as a change to something.
        .{ .Type = "builder", .Action = "prune" },
    };
    for (noise) |e| try testing.expect(!e.changesGraph());
}

test "backoff doubles to a ceiling and resets" {
    var b: Backoff = .{};
    try testing.expectEqual(@as(u32, 250), b.next());
    try testing.expectEqual(@as(u32, 500), b.next());
    try testing.expectEqual(@as(u32, 1000), b.next());

    for (0..20) |_| _ = b.next();
    try testing.expectEqual(Backoff.ceiling, b.next());

    b.reset();
    try testing.expectEqual(@as(u32, 250), b.next());
}

test "against the engine on this machine, the stream opens and is readable" {
    const gpa = testing.allocator;
    std.Io.Dir.accessAbsolute(testing.io, Client.default_socket, .{}) catch return error.SkipZigTest;

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();

    var stream = Stream.open(gpa, testing.io, Client.default_socket, Client.api_max) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied, error.ConnectionRefused, error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    defer stream.close();

    // The head was read and the body is ready; nothing has ended.
    try testing.expect(!stream.ended());
    try testing.expect(stream.handle() >= 0);

    // Not drained here. `drain` waits for its first byte, and on an idle
    // machine none is coming; in the app it is only called from a frame
    // that was told the socket is readable. The draining itself is
    // covered above, against recorded bytes in every split.
}

test "a healthy stream does not grow without bound" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();

    var chunks: Chunks = .{};
    defer chunks.deinit(gpa);

    // The recorded stream, over and over, as it would arrive across a
    // long day: the decoder's own memory must settle, not climb.
    var capacity_after_first: usize = 0;
    for (0..200) |round| {
        try chunks.push(gpa, recorded);
        while (try chunks.next(gpa)) |payload| {
            const line = std.mem.trim(u8, payload, " \r\n");
            if (line.len == 0) continue;
            // Parsed and dropped, as the app does once the graph has taken
            // what it needs: the arena is the frame's, not the stream's.
            var scratch: std.heap.ArenaAllocator = .init(gpa);
            defer scratch.deinit();
            _ = std.json.parseFromSliceLeaky(Event, scratch.allocator(), line, parse_options) catch continue;
        }
        // The body never ends here, so the decoder stays ready.
        if (round == 0) capacity_after_first = chunks.buf.capacity;
    }

    // Whatever it settled on, 200 rounds later it is no larger.
    try testing.expectEqual(capacity_after_first, chunks.buf.capacity);
    try testing.expect(chunks.buf.items.len == 0);
    try testing.expect(chunks.buf.capacity <= recorded.len * 2);
    try testing.expect(chunks.payload.capacity <= Chunks.max_chunk);
}

/// A stand-in engine on a unix socket, for the cases a real one cannot be
/// made to produce on demand: hanging up mid-stream, and refusing.
///
/// Runs on its own thread because `accept` waits. Only the tests use it.
const StubEngine = struct {
    server: std.Io.net.Server,
    thread: ?std.Thread = null,
    path: []const u8,
    /// Sent after the head, before the hang-up.
    body: []const u8,
    /// Status line to answer with.
    status: []const u8 = "HTTP/1.1 200 OK",

    /// Listens, but does not serve yet: the thread takes a pointer to the
    /// stub, so it cannot be spawned until the caller owns it. Spawning
    /// inside here would hand the thread the address of a local that is
    /// about to be copied out and go away.
    fn listen(io: std.Io, path: []const u8, body: []const u8, status: []const u8) !StubEngine {
        const address: std.Io.net.UnixAddress = try .init(path);
        return .{
            .server = try address.listen(io, .{}),
            .path = path,
            .body = body,
            .status = status,
        };
    }

    fn spawn(stub: *StubEngine, io: std.Io) !void {
        stub.thread = try std.Thread.spawn(.{}, serve, .{ stub, io });
    }

    /// Answers one connection, then closes it: that close is the
    /// "engine hung up" every reconnect path turns on.
    fn serve(stub: *StubEngine, io: std.Io) void {
        const conn = stub.server.accept(io) catch return;
        defer conn.close(io);

        var buf: [4096]u8 = undefined;
        var reader = conn.reader(io, &buf);
        _ = reader.interface.fill(1) catch {};

        var out: [8192]u8 = undefined;
        var writer = conn.writer(io, &out);
        writer.interface.print("{s}\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n{s}", .{
            stub.status, stub.body,
        }) catch return;
        writer.interface.flush() catch return;
    }

    fn stop(stub: *StubEngine, io: std.Io) void {
        if (stub.thread) |t| t.join();
        stub.server.deinit(io);
        std.Io.Dir.cwd().deleteFile(io, stub.path) catch {};
    }
};

test "an engine that hangs up mid-stream ends the stream" {
    const gpa = testing.allocator;
    const io = testing.io;

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const path = try std.fmt.allocPrintSentinel(arena, "/tmp/melocal-stub-{d}.sock", .{std.Thread.getCurrentId()}, 0);
    std.Io.Dir.cwd().deleteFile(io, path) catch {};

    // Two whole events, then the connection closes: bytes worth reading
    // arrive before the hang-up, and both must be seen.
    var stub = try StubEngine.listen(io, path, recorded, "HTTP/1.1 200 OK");
    defer stub.stop(io);
    try stub.spawn(io);

    var stream = try Stream.open(gpa, io, path, Client.api_max);
    defer stream.close();

    var collected: Collected = .{ .gpa = gpa };
    defer collected.list.deinit(gpa);

    // Drain until the engine is gone, as a frame would across several
    // readable notifications.
    var rounds: usize = 0;
    while (!stream.ended() and rounds < 50) : (rounds += 1) {
        _ = stream.drain(arena, &collected, Collected.take) catch break;
    }

    // The hang-up was noticed, and nothing that arrived was lost.
    try testing.expect(stream.ended());
    try testing.expect(collected.list.items.len >= 6);
    try testing.expectEqualStrings("create", collected.list.items[0].Action);
}

test "an engine that refuses is an error, not a silent empty stream" {
    const gpa = testing.allocator;
    const io = testing.io;

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const path = try std.fmt.allocPrintSentinel(arena, "/tmp/melocal-stub-refuse-{d}.sock", .{std.Thread.getCurrentId()}, 0);
    std.Io.Dir.cwd().deleteFile(io, path) catch {};

    var stub = try StubEngine.listen(io, path, "", "HTTP/1.1 503 Service Unavailable");
    defer stub.stop(io);
    try stub.spawn(io);

    try testing.expectError(error.EngineRefused, Stream.open(gpa, io, path, Client.api_max));
}

test "a socket with nothing behind it does not open a stream" {
    const gpa = testing.allocator;
    try testing.expect(std.meta.isError(Stream.open(gpa, testing.io, "/definitely/not/a/socket", Client.api_max)));
}
