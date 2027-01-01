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

/// Which snapshot this is (#20). Every listing produces the next number.
///
/// With no browser and no HTTP boundary there is no consumer to fall
/// behind, so this is not a wire protocol's sequence. It is what makes a
/// missed update detectable instead of invisible: the window can say how
/// old the map is, and a test can say which snapshot it is asserting
/// against.
seq: u64 = 0,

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

/// Removes one link by its place in `edges`.
///
/// For a guess somebody has dismissed: the map should lose the line on
/// the click, not at the next relist. The nodes stay, because they are
/// still there.
pub fn unlink(g: *Graph, index: usize) void {
    if (index >= g.edges.items.len) return;
    _ = g.edges.orderedRemove(index);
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

/// Whether two snapshots describe the same machine: the same live nodes,
/// each with the same kind, name and status, and the same links between
/// them.
///
/// This is how a recovery is checked (#20). After an engine comes back,
/// comparing the recovered graph with a freshly listed one is the only
/// assertion that really says the map matches reality — counts can agree
/// while the contents do not.
///
/// The sequence numbers are not compared: two listings of an unchanged
/// machine are equal whatever order they happened in.
pub fn sameAs(g: *const Graph, other: *const Graph) bool {
    if (g.liveNodes() != other.liveNodes()) return false;
    if (g.edgeCount() != other.edgeCount()) return false;

    for (g.nodes.items) |node| {
        if (node.id.len == 0) continue;
        const match = other.byId(node.id) orelse return false;
        if (!std.mem.eql(u8, node.kind, match.kind)) return false;
        if (!std.mem.eql(u8, node.name, match.name)) return false;
        if (!std.mem.eql(u8, node.layout_key, match.layout_key)) return false;
        if (node.status != match.status) return false;
    }

    for (g.edges.items) |edge| {
        for (other.edges.items) |candidate| {
            if (std.mem.eql(u8, edge.from, candidate.from) and
                std.mem.eql(u8, edge.to, candidate.to) and
                edge.kind == candidate.kind and
                std.mem.eql(u8, edge.evidence, candidate.evidence)) break;
        } else return false;
    }
    return true;
}
