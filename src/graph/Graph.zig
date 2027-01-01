// SPDX-License-Identifier: MIT

//! A snapshot of what is running, as nodes and links (#17).
//!
//! ## One arena per snapshot
//!
//! Everything a graph holds — every node, every edge, every string in
//! them, and the index maps — lives in one arena. A resync builds a new
//! graph and drops the old one whole, so a relist cannot leak the
//! previous map and cannot leave a node pointing at freed bytes.
//!
//! That is the reason for the arena, not speed: melocal relists on every
//! event that changes the graph, which on a busy machine is often, and
//! freeing a graph node by node is where a missed `free` or a dangling
//! label would hide.
//!
//! Strings are copied in on the way: `add` dupes what it is given, so the
//! caller may hand it bytes from a JSON reply that is about to be thrown
//! away.

const std = @import("std");

const model = @import("model.zig");

pub const Node = model.Node;
pub const Edge = model.Edge;

const Graph = @This();

arena_state: std.heap.ArenaAllocator,
nodes: std.ArrayList(Node) = .empty,
edges: std.ArrayList(Edge) = .empty,

/// Node id to its index in `nodes`.
by_id: std.StringHashMapUnmanaged(usize) = .empty,
/// Layout key to the indices sharing it. A key is shared while a
/// replacement overlaps its predecessor, which is most of a rollout.
by_layout_key: std.StringHashMapUnmanaged(std.ArrayList(usize)) = .empty,
/// Group (Compose project, namespace) to the indices in it.
by_group: std.StringHashMapUnmanaged(std.ArrayList(usize)) = .empty,

pub fn init(gpa: std.mem.Allocator) Graph {
    return .{ .arena_state = .init(gpa) };
}

/// Drops the whole snapshot: nodes, edges, strings and indices.
pub fn deinit(g: *Graph) void {
    g.arena_state.deinit();
    g.* = undefined;
}

pub fn arena(g: *Graph) std.mem.Allocator {
    return g.arena_state.allocator();
}

pub const Error = error{ OutOfMemory, DuplicateId };

/// Adds a node, copying its strings into the snapshot's arena.
///
/// A second node with the same id is an error rather than an overwrite:
/// two things claiming one id means whatever built the graph is wrong,
/// and silently keeping one of them would hide it.
pub fn add(g: *Graph, node: Node) Error!void {
    const a = g.arena();
    if (g.by_id.contains(node.id)) return error.DuplicateId;

    const copy: Node = .{
        .id = try a.dupe(u8, node.id),
        .layout_key = try a.dupe(u8, node.layout_key),
        .engine = node.engine,
        .context = try a.dupe(u8, node.context),
        .kind = try a.dupe(u8, node.kind),
        .name = try a.dupe(u8, node.name),
        .group = if (node.group) |group| try a.dupe(u8, group) else null,
        .status = node.status,
        .reason = if (node.reason) |reason| try a.dupe(u8, reason) else null,
        .labels = if (node.labels) |labels| try dupeLabels(a, labels) else null,
    };

    const index = g.nodes.items.len;
    try g.nodes.append(a, copy);
    errdefer _ = g.nodes.pop();

    try g.by_id.put(a, copy.id, index);
    try appendIndex(&g.by_layout_key, a, copy.layout_key, index);
    if (copy.group) |group| try appendIndex(&g.by_group, a, group, index);
}

/// Copies a label map, keys and values, into the snapshot's arena.
///
/// `StringMap` holds slices, so assigning the struct keeps the caller's
/// bytes: for a node built from a Docker reply that is the reply's
/// buffer, freed as soon as the relist returns. Every other string in
/// `add` is duped and this one was not, which is the kind of gap a test
/// that does not look at labels will never find.
fn dupeLabels(a: std.mem.Allocator, labels: model.StringMap) Error!model.StringMap {
    var copy: model.StringMap = .{};
    try copy.map.ensureTotalCapacity(a, labels.map.count());

    var it = labels.map.iterator();
    while (it.next()) |entry| {
        copy.map.putAssumeCapacity(
            try a.dupe(u8, entry.key_ptr.*),
            try a.dupe(u8, entry.value_ptr.*),
        );
    }
    return copy;
}

fn appendIndex(
    map: *std.StringHashMapUnmanaged(std.ArrayList(usize)),
    a: std.mem.Allocator,
    key: []const u8,
    index: usize,
) Error!void {
    const entry = try map.getOrPut(a, key);
    if (!entry.found_existing) entry.value_ptr.* = .empty;
    try entry.value_ptr.append(a, index);
}

/// Adds a link. Both ends must already be nodes: an edge to something
/// that is not there would be drawn as a line to nowhere, and the thing
/// it points at is what `Status.missing` is for.
pub fn link(g: *Graph, edge: Edge) (Error || error{NoSuchNode})!void {
    if (!g.by_id.contains(edge.from)) return error.NoSuchNode;
    if (!g.by_id.contains(edge.to)) return error.NoSuchNode;

    const a = g.arena();
    try g.edges.append(a, .{
        .from = g.byId(edge.from).?.id,
        .to = g.byId(edge.to).?.id,
        .kind = edge.kind,
        .confidence = edge.confidence,
        .evidence = try a.dupe(u8, edge.evidence),
    });
}

pub fn byId(g: *const Graph, id: []const u8) ?*Node {
    const index = g.by_id.get(id) orelse return null;
    return &g.nodes.items[index];
}

/// Every node sharing a layout key, which is more than one while a
/// replacement overlaps what it replaces.
pub fn byLayoutKey(g: *const Graph, key: []const u8, out: []*Node) []const *Node {
    return collect(g, &g.by_layout_key, key, out);
}

pub fn byGroup(g: *const Graph, group: []const u8, out: []*Node) []const *Node {
    return collect(g, &g.by_group, group, out);
}

fn collect(
    g: *const Graph,
    map: *const std.StringHashMapUnmanaged(std.ArrayList(usize)),
    key: []const u8,
    out: []*Node,
) []const *Node {
    const list = map.get(key) orelse return out[0..0];
    const n = @min(list.items.len, out.len);
    for (list.items[0..n], 0..) |index, i| out[i] = @constCast(&g.nodes.items[index]);
    return out[0..n];
}

/// How many nodes share a layout key, without collecting them.
pub fn countForLayoutKey(g: *const Graph, key: []const u8) usize {
    const list = g.by_layout_key.get(key) orelse return 0;
    return list.items.len;
}

/// Replaces a node's changeable parts, keeping its place in the indices.
///
/// Only what an event can actually change: a container's state and the
/// reason for it. Its id, kind and layout key are what it is.
/// ponytail: each call dupes its reason into the arena and the old one
/// is not reclaimed, so a graph kept across very many status changes
/// grows by a few bytes a change. It is bounded in practice because every
/// graph-changing event relists and builds a new snapshot, which drops
/// the arena. If that ever stops being true, keep the reason in a fixed
/// buffer on the node instead.
pub fn setStatus(g: *Graph, id: []const u8, status: model.Status, reason: ?[]const u8) Error!void {
    const node = g.byId(id) orelse return;
    node.status = status;
    node.reason = if (reason) |text| try g.arena().dupe(u8, text) else null;
}

/// Removes a node and every edge touching it.
///
/// Leaving an edge behind would draw a line from or to nothing, which is
/// how a map ends up claiming a container still talks to one that was
/// removed ten minutes ago.
pub fn remove(g: *Graph, id: []const u8) void {
    const index = g.by_id.fetchRemove(id) orelse return;
    const node = g.nodes.items[index.value];

    dropIndex(&g.by_layout_key, node.layout_key, index.value);
    if (node.group) |group| dropIndex(&g.by_group, group, index.value);

    // The node's slot stays, emptied, so every other index stays
    // correct: compacting the list would renumber everything and there
    // is no shortage of memory in a snapshot that is about to be
    // dropped whole.
    g.nodes.items[index.value].status = .missing;
    g.nodes.items[index.value].id = "";

    var kept: usize = 0;
    for (g.edges.items) |edge| {
        if (std.mem.eql(u8, edge.from, node.id) or std.mem.eql(u8, edge.to, node.id)) continue;
        g.edges.items[kept] = edge;
        kept += 1;
    }
    g.edges.shrinkRetainingCapacity(kept);
}

fn dropIndex(
    map: *std.StringHashMapUnmanaged(std.ArrayList(usize)),
    key: []const u8,
    index: usize,
) void {
    const list = map.getPtr(key) orelse return;
    for (list.items, 0..) |held, i| {
        if (held == index) {
            _ = list.orderedRemove(i);
            return;
        }
    }
}

/// How many nodes the map would draw: the removed slots are not among
/// them.
pub fn liveNodes(g: *const Graph) usize {
    return g.by_id.count();
}

pub fn edgeCount(g: *const Graph) usize {
    return g.edges.items.len;
}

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
