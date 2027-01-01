// SPDX-License-Identifier: MIT

//! Tests for `src/docker/ports.zig`.

const std = @import("std");
const melocal = @import("melocal");
const model = melocal.docker.model;
const subject = melocal.docker.ports;

const Published = subject.Published;
const collectListening = subject.collectListening;
const listening = subject.listening;
const published = subject.published;

const clashes = subject.clashes;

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
