// SPDX-License-Identifier: MIT

//! What reaches a node, and what it reaches (#29).
//!
//! The question this answers is "what breaks if I delete this volume?",
//! and the honest answer has two halves that must not be confused:
//! what this node *depends on* and what *depends on it*. Deleting a
//! thing hurts what is downstream of it; a thing is broken by what is
//! upstream of it. A view that highlighted both the same way would
//! answer neither question.
//!
//! Direction follows the edge: `from` points at `to`. A container
//! mounts a volume, so the container is upstream of the volume, and
//! deleting the volume breaks the container.

const std = @import("std");

const Graph = @import("../../graph/Graph.zig");
const model = @import("../../graph/model.zig");

/// Where a node stands relative to the one being traced.
pub const Side = enum {
    /// Not reached at all.
    none,
    /// The node the trace started from.
    origin,
    /// Reaches the origin: what would break if the origin went.
    upstream,
    /// The origin reaches it: what the origin needs.
    downstream,
    /// Both, which a cycle makes possible and which is worth saying
    /// rather than picking one at random.
    both,
};

pub const Reach = struct {
    up: std.DynamicBitSetUnmanaged = .{},
    down: std.DynamicBitSetUnmanaged = .{},
    /// The node index the trace started from.
    origin: usize = 0,
    seq: u64 = 0,
    /// How many nodes each way, not counting the origin.
    up_count: usize = 0,
    down_count: usize = 0,

    pub fn deinit(r: *Reach, gpa: std.mem.Allocator) void {
        r.up.deinit(gpa);
        r.down.deinit(gpa);
        r.* = .{};
    }

    pub fn sideOf(r: *const Reach, i: usize) Side {
        if (i == r.origin) return .origin;
        if (i >= r.up.bit_length) return .none;
        const u = r.up.isSet(i);
        const d = r.down.isSet(i);
        if (u and d) return .both;
        if (u) return .upstream;
        if (d) return .downstream;
        return .none;
    }

    /// Whether this trace is still the answer for this graph and node.
    pub fn current(r: *const Reach, g: *const Graph, origin: usize) bool {
        return r.seq == g.seq and r.origin == origin and r.up.bit_length == g.nodes.items.len;
    }
};

/// A word for each side, for a screen reader and for the panel.
///
/// The highlight is a ring and a colour, and neither is anything to a
/// reader. This is how the two directions stay distinguishable without
/// being seen.
pub fn word(s: Side) []const u8 {
    return switch (s) {
        .none => "",
        .origin => "traced from here",
        .upstream => "breaks if this goes",
        .downstream => "this needs it",
        .both => "both ways, in a cycle",
    };
}

/// Walks the graph both ways from one node.
///
/// Breadth-first with a visited set each way, so a cycle is walked
/// once and stops, rather than hanging or ending up marking every node
/// in the graph as reachable from every other.
pub fn from(gpa: std.mem.Allocator, g: *const Graph, origin: usize) !Reach {
    var r: Reach = .{ .origin = origin, .seq = g.seq };
    errdefer r.deinit(gpa);
    const n = g.nodes.items.len;
    r.up = try .initEmpty(gpa, n);
    r.down = try .initEmpty(gpa, n);
    if (origin >= n or g.nodes.items[origin].id.len == 0) return r;

    // One pass over the edges into adjacency lists, because walking
    // the edge list once per visited node is quadratic and this runs
    // while somebody is moving the selection.
    var out: Adjacency = .empty;
    defer freeAdjacency(gpa, &out);
    var in: Adjacency = .empty;
    defer freeAdjacency(gpa, &in);
    for (g.edges.items) |edge| {
        const a = g.by_id.get(edge.from) orelse continue;
        const b = g.by_id.get(edge.to) orelse continue;
        try push(gpa, &out, @intCast(a), @intCast(b));
        try push(gpa, &in, @intCast(b), @intCast(a));
    }

    r.down_count = try walk(gpa, &out, &r.down, origin);
    r.up_count = try walk(gpa, &in, &r.up, origin);
    return r;
}

const Adjacency = std.AutoHashMapUnmanaged(u32, std.ArrayList(u32));

/// The map owns a list per node, and its own `deinit` frees none of
/// them.
fn freeAdjacency(gpa: std.mem.Allocator, a: *Adjacency) void {
    var it = a.valueIterator();
    while (it.next()) |list| list.deinit(gpa);
    a.deinit(gpa);
}

fn push(gpa: std.mem.Allocator, into: *Adjacency, at: u32, to: u32) !void {
    const e = try into.getOrPutValue(gpa, at, .empty);
    try e.value_ptr.append(gpa, to);
}

/// Marks everything reachable from `origin`, and says how many. The
/// origin itself is walked from but never marked: it is neither
/// upstream nor downstream of itself, and marking it would make every
/// node in a cycle read as "both" for no reason.
fn walk(
    gpa: std.mem.Allocator,
    adjacency: *const Adjacency,
    into: *std.DynamicBitSetUnmanaged,
    origin: usize,
) !usize {
    var queue: std.ArrayList(u32) = .empty;
    defer queue.deinit(gpa);
    try queue.append(gpa, @intCast(origin));

    var found: usize = 0;
    var head: usize = 0;
    while (head < queue.items.len) : (head += 1) {
        const at = queue.items[head];
        const next = adjacency.get(at) orelse continue;
        for (next.items) |to| {
            if (to == origin) continue;
            if (into.isSet(to)) continue;
            into.set(to);
            found += 1;
            try queue.append(gpa, to);
        }
    }
    return found;
}

/// What a trace is showing, in a sentence.
pub fn describe(buf: []u8, r: *const Reach, g: *const Graph) []const u8 {
    if (r.origin >= g.nodes.items.len) return "";
    const name = g.nodes.items[r.origin].name;
    return std.fmt.bufPrint(
        buf,
        "Tracing {s}: {d} would break if it went, {d} it needs.",
        .{ name, r.up_count, r.down_count },
    ) catch "Tracing.";
}
