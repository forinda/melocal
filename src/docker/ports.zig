// SPDX-License-Identifier: MIT

//! The port finder (D5, #14): every published port, its owner, and
//! clashes with processes Docker knows nothing about.
//!
//! "What is using port 5432?" is one of the questions the app exists to
//! answer, and the useful half of it is the case Docker cannot answer on
//! its own: a container that is stopped, publishing a port that something
//! else on the host has since taken. `docker ps` shows the mapping and
//! says nothing about who actually holds the socket.

const std = @import("std");
const model = @import("model.zig");

/// One published port and what holds it.
pub const Published = struct {
    host_port: u16,
    container_port: u16,
    protocol: []const u8,
    /// The container that published it.
    container: []const u8,
    /// Whether that container is running, which decides whether it
    /// actually holds the port right now.
    running: bool,
};

/// Every published port on the host, one entry per host port and
/// protocol, with the container that published it.
///
/// Docker lists a port once per host address, so `0.0.0.0` and `::` for
/// the same container port arrive as two entries; they are folded here,
/// or the port finder would report every port twice.
pub fn published(
    arena: std.mem.Allocator,
    cs: []const model.Container,
) ![]const Published {
    var out: std.ArrayList(Published) = .empty;
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer seen.deinit(arena);

    for (cs) |c| {
        for (c.Ports) |p| {
            const host = p.PublicPort orelse continue;
            // A host port is unique per protocol, not on its own.
            const key: u32 = @as(u32, host) << 1 | @intFromBool(std.mem.eql(u8, p.Type, "udp"));
            if (try seen.fetchPut(arena, key, {}) != null) continue;
            try out.append(arena, .{
                .host_port = host,
                .container_port = p.PrivatePort,
                .protocol = p.Type,
                .container = c.name(),
                .running = c.isRunning(),
            });
        }
    }

    std.mem.sort(Published, out.items, {}, struct {
        fn lt(_: void, a: Published, b: Published) bool {
            return a.host_port < b.host_port;
        }
    }.lt);
    return out.items;
}

/// `st` in `/proc/net/tcp`: the socket is listening.
const tcp_listen = "0A";

/// The TCP ports something on this host is listening on.
///
/// Read from `/proc/net/tcp` and `/proc/net/tcp6`, which is Linux only,
/// as the rest of the app is for now. Which process holds a port would
/// mean walking every `/proc/<pid>/fd` to match the socket's inode; that
/// is a lot of syscalls for a name, so it is left until something asks
/// for it.
pub fn listening(io: std.Io, arena: std.mem.Allocator) ![]const u16 {
    var out: std.ArrayList(u16) = .empty;
    for ([_][]const u8{ "/proc/net/tcp", "/proc/net/tcp6" }) |path| {
        // procfs reports a size of 0, so anything that trusts the stat
        // reads an empty file: these have to be streamed to EOF.
        const file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch continue;
        defer file.close(io);

        var buf: [8 << 10]u8 = undefined;
        var file_reader = file.readerStreaming(io, &buf);
        const text = file_reader.interface.allocRemaining(arena, .limited(4 << 20)) catch continue;
        try collectListening(arena, text, &out);
    }
    std.mem.sort(u16, out.items, {}, std.sort.asc(u16));
    return out.items;
}

/// The parsing half, kept apart from the reading so it can be tested
/// without a machine in a particular state.
fn collectListening(arena: std.mem.Allocator, text: []const u8, out: *std.ArrayList(u16)) !void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    _ = lines.next(); // the header
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        _ = fields.next() orelse continue; // sl
        const local = fields.next() orelse continue; // local_address
        const state = fields.next() orelse continue; // rem_address
        _ = state;
        const st = fields.next() orelse continue; // st
        if (!std.mem.eql(u8, st, tcp_listen)) continue;

        const colon = std.mem.lastIndexOfScalar(u8, local, ':') orelse continue;
        const port = std.fmt.parseInt(u16, local[colon + 1 ..], 16) catch continue;
        if (port == 0) continue;
        // The same port listening on IPv4 and IPv6 is one port.
        if (std.mem.indexOfScalar(u16, out.items, port) == null) try out.append(arena, port);
    }
}

/// A published port that something other than its container is holding.
pub const Clash = struct {
    host_port: u16,
    /// The container that expects this port when it starts.
    container: []const u8,
};

/// Ports a stopped container publishes that are currently held by
/// something else, which is exactly why it will refuse to start.
///
/// A running container's port is its own by definition: two processes
/// cannot bind the same port, so there is nothing to report there.
pub fn clashes(
    arena: std.mem.Allocator,
    ps: []const Published,
    in_use: []const u16,
) ![]const Clash {
    var out: std.ArrayList(Clash) = .empty;
    for (ps) |p| {
        if (p.running) continue;
        if (!std.mem.eql(u8, p.protocol, "tcp")) continue;
        if (std.mem.indexOfScalar(u16, in_use, p.host_port) == null) continue;
        try out.append(arena, .{ .host_port = p.host_port, .container = p.container });
    }
    return out.items;
}

const testing = std.testing;

fn decode(arena: std.mem.Allocator, json: []const u8) ![]const model.Container {
    return std.json.parseFromSliceLeaky([]const model.Container, arena, json, .{ .ignore_unknown_fields = true });
}

test "published ports: one entry per host port, unpublished ones left out" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cs = try decode(arena, @embedFile("testdata/containers-1.51.json"));
    const ps = try published(arena, cs);

    // minio binds 4610 on both 0.0.0.0 and ::, and must be reported once.
    var count_4610: usize = 0;
    for (ps) |p| if (p.host_port == 4610) {
        count_4610 += 1;
    };
    try testing.expectEqual(@as(usize, 1), count_4610);

    // Ports with no PublicPort are not published and are not listed.
    for (ps) |p| try testing.expect(p.host_port != 0);

    // Sorted, so the port finder reads in order.
    for (ps[1..], ps[0 .. ps.len - 1]) |next_p, prev| {
        try testing.expect(prev.host_port <= next_p.host_port);
    }

    // Each names the container that published it, and whether it is
    // actually holding the port now.
    for (ps) |p| {
        try testing.expect(p.container.len > 0);
        if (p.host_port == 4610) try testing.expect(p.running);
        // seaweedfs is stopped, so its ports are published but not held.
        if (p.host_port == 4635) try testing.expect(!p.running);
    }
}

test "listening ports are read from a /proc/net/tcp table" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Real lines: 11FA is 4602 listening, FEC4 is 65220 on loopback, and
    // the third is an established connection, which is not a listener.
    const table =
        \\  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode
        \\   0: 00000000:11FA 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 31519 1 0000000000000000 100 0 0 10 0
        \\   1: 0100007F:FEC4 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 43104 2 0000000000000000 100 0 0 10 0
        \\   2: 0100007F:1538 0100007F:8B2A 01 00000000:00000000 00:00000000 00000000  1000        0 99999 1 0000000000000000 100 0 0 10 0
        \\
    ;
    var out: std.ArrayList(u16) = .empty;
    try collectListening(arena, table, &out);

    try testing.expectEqual(@as(usize, 2), out.items.len);
    try testing.expectEqual(@as(u16, 0x11FA), out.items[0]);
    try testing.expectEqual(@as(u16, 0xFEC4), out.items[1]);
    // The established socket's port is not a listener.
    try testing.expect(std.mem.indexOfScalar(u16, out.items, 0x1538) == null);
}

test "a stopped container's port, held by something else, is a clash" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const ps = [_]Published{
        .{ .host_port = 5432, .container_port = 5432, .protocol = "tcp", .container = "shop-db", .running = false },
        .{ .host_port = 8080, .container_port = 80, .protocol = "tcp", .container = "shop-api", .running = false },
        .{ .host_port = 6379, .container_port = 6379, .protocol = "tcp", .container = "shop-cache", .running = true },
    };
    // Something on the host holds 5432 and 6379.
    const in_use = [_]u16{ 5432, 6379 };

    const found = try clashes(arena, &ps, &in_use);

    // Only the stopped container whose port is taken: 8080 is free, and
    // 6379 is held by its own running container.
    try testing.expectEqual(@as(usize, 1), found.len);
    try testing.expectEqual(@as(u16, 5432), found[0].host_port);
    try testing.expectEqualStrings("shop-db", found[0].container);
}

test "the host's own listening ports can be read" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const ls = try listening(testing.io, arena);

    // This machine is listening on something: an empty result means the
    // read silently failed, which is the bug this test exists to catch
    // (procfs reports a size of 0, so a size-based read returns nothing).
    try testing.expect(ls.len > 0);
    for (ls[1..], ls[0 .. ls.len - 1]) |next_p, prev| {
        try testing.expect(prev <= next_p);
    }
}
