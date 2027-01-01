// SPDX-License-Identifier: MIT

//! Tests for `src/graph/Graph.zig`.

const std = @import("std");
const melocal = @import("melocal");
const model = melocal.graph.model;
const subject = melocal.graph.Graph;

const Graph = melocal.graph.Graph;
const Node = subject.Node;

const testing = std.testing;

/// A container node, for the tests below.
fn aContainer(id: []const u8, key: []const u8, name: []const u8, group: ?[]const u8) Node {
    return .{
        .id = id,
        .layout_key = key,
        .engine = .docker,
        .context = "local",
        .kind = "container",
        .name = name,
        .group = group,
        .status = .ok,
    };
}

test "nodes are found by id, by layout key and by group" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();

    try g.add(aContainer("a1", "local//compose_service/shop_db", "shop-db-1", "shop"));
    try g.add(aContainer("b1", "local//compose_service/shop_web", "shop-web-1", "shop"));
    try g.add(aContainer("c1", "local//container/standalone", "standalone", null));

    try testing.expectEqual(@as(usize, 3), g.liveNodes());
    try testing.expectEqualStrings("shop-db-1", g.byId("a1").?.name);
    try testing.expect(g.byId("nope") == null);

    var found: [8]*Node = undefined;
    try testing.expectEqual(@as(usize, 2), g.byGroup("shop", &found).len);
    try testing.expectEqual(@as(usize, 1), g.byLayoutKey("local//compose_service/shop_db", &found).len);
    // A node with no group is in no group, rather than in one called "".
    try testing.expectEqual(@as(usize, 0), g.byGroup("", &found).len);
}

test "a replacement shares its layout key with what it replaces" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();

    const key = "local//compose_service/shop_db";

    // Mid-rollout: the old container is still there while the new one
    // starts, so both are in the graph under one key. The map draws them
    // in one place, which is what somebody watching a deploy expects.
    try g.add(aContainer("old", key, "shop-db-1", "shop"));
    try g.add(aContainer("new", key, "shop-db-1", "shop"));

    try testing.expectEqual(@as(usize, 2), g.countForLayoutKey(key));

    var found: [8]*Node = undefined;
    const both = g.byLayoutKey(key, &found);
    try testing.expectEqual(@as(usize, 2), both.len);
    try testing.expectEqualStrings("old", both[0].id);
    try testing.expectEqualStrings("new", both[1].id);

    // The old one goes and the key stays, now with one node under it.
    g.remove("old");
    try testing.expectEqual(@as(usize, 1), g.countForLayoutKey(key));
    try testing.expectEqualStrings("new", g.byLayoutKey(key, &found)[0].id);
}

test "two things claiming one id is an error, not a silent overwrite" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();

    try g.add(aContainer("a1", "k", "first", null));
    // Whatever built this graph is wrong; keeping one of them quietly
    // would hide that.
    try testing.expectError(error.DuplicateId, g.add(aContainer("a1", "k", "second", null)));
    try testing.expectEqualStrings("first", g.byId("a1").?.name);
    try testing.expectEqual(@as(usize, 1), g.liveNodes());
}

test "removing a node takes its edges with it" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();

    try g.add(aContainer("web", "k1", "web", "shop"));
    try g.add(aContainer("db", "k2", "db", "shop"));
    try g.add(aContainer("cache", "k3", "cache", "shop"));

    try g.link(.{ .from = "web", .to = "db", .kind = .uses, .confidence = .declared, .evidence = "depends_on" });
    try g.link(.{ .from = "web", .to = "cache", .kind = .uses, .confidence = .inferred, .evidence = "env REDIS_URL" });
    try g.link(.{ .from = "cache", .to = "db", .kind = .calls, .confidence = .observed, .evidence = "" });
    try testing.expectEqual(@as(usize, 3), g.edgeCount());

    // The case the story names: a node that still has edges. Leaving them
    // would draw lines to a container removed ten minutes ago.
    g.remove("web");
    try testing.expectEqual(@as(usize, 2), g.liveNodes());
    try testing.expectEqual(@as(usize, 1), g.edgeCount());
    try testing.expectEqualStrings("cache", g.edges.items[0].from);

    // And it is gone from every index, not just from `by_id`.
    var found: [8]*Node = undefined;
    try testing.expect(g.byId("web") == null);
    try testing.expectEqual(@as(usize, 0), g.countForLayoutKey("k1"));
    try testing.expectEqual(@as(usize, 2), g.byGroup("shop", &found).len);

    // Removing it again, or removing something that was never there, is
    // quiet: a relist may try both.
    g.remove("web");
    g.remove("never-existed");
    try testing.expectEqual(@as(usize, 2), g.liveNodes());
}

test "an edge needs both its ends" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();

    try g.add(aContainer("web", "k1", "web", null));
    // A line to nowhere is not a link. Something referred to but absent
    // is a node with status .missing, which is a different drawing.
    try testing.expectError(error.NoSuchNode, g.link(.{ .from = "web", .to = "ghost", .kind = .uses, .confidence = .declared }));
    try testing.expectError(error.NoSuchNode, g.link(.{ .from = "ghost", .to = "web", .kind = .uses, .confidence = .declared }));
    try testing.expectEqual(@as(usize, 0), g.edgeCount());
}

test "a status changes without the node moving" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();

    try g.add(aContainer("a1", "k", "web", "shop"));
    try g.setStatus("a1", .failed, "exited with code 137");

    const found = g.byId("a1").?;
    try testing.expectEqual(model.Status.failed, found.status);
    try testing.expectEqualStrings("exited with code 137", found.reason.?);
    // Still in its place, which is what an event changing a state must
    // not disturb.
    try testing.expectEqual(@as(usize, 1), g.countForLayoutKey("k"));

    // And back again, with the reason cleared rather than left stale.
    try g.setStatus("a1", .ok, null);
    try testing.expectEqual(model.Status.ok, g.byId("a1").?.status);
    try testing.expect(g.byId("a1").?.reason == null);

    // A status for something absent is quiet: an event can arrive for a
    // container already gone from the snapshot.
    try g.setStatus("gone", .failed, "x");
}

test "a snapshot owns its strings, so its source can be thrown away" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();

    // Exactly what happens for real: the node is built from bytes in a
    // JSON reply that is freed as soon as the relist returns.
    {
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        const sa = scratch.allocator();
        const temporary = try sa.dupe(u8, "shop-db-1");
        const id = try sa.dupe(u8, "26ed251dd36a");

        // Labels too. They are the easiest part to forget, because
        // assigning the map compiles and looks like the rest: a snapshot
        // that kept the caller's map would read a freed JSON buffer the
        // first time anything grouped by a Compose label.
        var labels: model.StringMap = .{};
        try labels.map.put(sa, try sa.dupe(u8, "com.docker.compose.project"), try sa.dupe(u8, "shop"));
        try labels.map.put(sa, try sa.dupe(u8, "com.docker.compose.service"), try sa.dupe(u8, "db"));

        var node_in: Node = aContainer(id, "k", temporary, "shop");
        node_in.labels = labels;
        try g.add(node_in);

        scratch.deinit();
    }

    // If `add` had kept the caller's bytes, every one of these would read
    // freed memory.
    const found = g.byId("26ed251dd36a").?;
    try testing.expectEqualStrings("shop-db-1", found.name);
    try testing.expectEqualStrings("26ed251dd36a", found.id);

    const labels = found.labels.?;
    try testing.expectEqual(@as(usize, 2), labels.map.count());
    try testing.expectEqualStrings("shop", labels.map.get("com.docker.compose.project").?);
    try testing.expectEqualStrings("db", labels.map.get("com.docker.compose.service").?);
}

test "a resync drops the whole previous graph" {
    const gpa = testing.allocator;

    // 200 relists of a machine with a few hundred things on it. If a
    // snapshot leaked, the test allocator would say so; the point of one
    // arena per snapshot is that this cannot half-free.
    for (0..200) |round| {
        var g: Graph = .init(gpa);
        defer g.deinit();

        var buf: [64]u8 = undefined;
        for (0..50) |i| {
            const id = try std.fmt.bufPrint(&buf, "c{d}-{d}", .{ round, i });
            try g.add(aContainer(id, "local//compose_service/shop_db", "shop-db", "shop"));
        }
        try testing.expectEqual(@as(usize, 50), g.liveNodes());
    }
}
