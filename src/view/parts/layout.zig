// SPDX-License-Identifier: MIT

//! Where the map's nodes go (#22).
//!
//! Layered and grouped, not force-directed: a force-directed layout
//! drifts, so the same machine looks different on every launch and the
//! map cannot be learned. Here a node's place is decided by what it is
//! and what it belongs to, both of which are stable.
//!
//! ## Keeping still
//!
//! The hard requirement is not "lay out well", it is "lay out the same".
//! Three things have to hold, and each is a test:
//!
//!   * the same graph twice gives the same positions,
//!   * a node replaced by one with the same `layout_key` does not move,
//!   * adding or removing one node does not move the rest.
//!
//! The first two fall out of keying on `layout_key` and sorting by it.
//! The third does not: if positions were handed out by counting through
//! a sorted list, inserting one node would shift everything after it.
//! So `Memory` remembers which slot a key had and hands it back, and a
//! new key takes the lowest free slot instead of pushing anybody along.
//! `Memory` is the reason this is not a pure function.
//!
//! ## Nesting
//!
//! One level today, because Docker gives one: a container's Compose
//! project. Namespaces inside clusters arrive with [E8]; `Area` is keyed
//! by a string so a `cluster/namespace` path will fit without changing
//! the shape of this.

const std = @import("std");
const model = @import("../../graph/model.zig");
const Graph = @import("../../graph/Graph.zig");

/// A node box, in document units.
pub const node_w = 150;
pub const node_h = 48;
pub const gap_x = 40;
pub const gap_y = 36;

/// The most rows a layer stacks before it starts another column beside
/// itself. Without this a machine with two hundred volumes is one
/// column two hundred tall, which is not a map.
pub const max_rows = 12;

/// Padding inside a group box, and between group boxes.
pub const group_pad = 28;
pub const group_gap = 48;

/// More nodes than this sharing one layout key are drawn as one node
/// with a count. Five replicas of a service are worth seeing; fifty are
/// a wall that hides everything else.
pub const replicas_shown = 5;

/// The most keys remembered. Past it new keys are placed but not
/// remembered, so they may move later; a few thousand nodes is already
/// far past what this is for.
pub const max_remembered = 4096;

/// Which column of the map a kind belongs in, reading left to right from
/// the outside world inward: a host port, then the thing listening on
/// it, then what that attaches to, then what it was built from.
pub fn layerOf(kind: []const u8) u8 {
    if (std.mem.eql(u8, kind, "port")) return 0;
    if (std.mem.eql(u8, kind, "container")) return 1;
    if (std.mem.eql(u8, kind, "image")) return 3;
    return 2;
}

pub const layers = 4;

/// Where one node sits: which group, which column, and how far down.
pub const Slot = struct {
    area: []const u8,
    layer: u8,
    index: u32,
};

/// A placed node, in document units.
pub const Box = struct {
    /// Its index in the graph's `nodes`. When `stands_for` is more than
    /// one, this is the first of them and the rest are not drawn.
    node: usize,
    /// How many nodes this box is drawn for: 1 normally, more when
    /// replicas were folded together, and the whole group when it is
    /// the collapsed form of one.
    stands_for: usize = 1,
    /// Set when this box is a whole group folded into one.
    group: ?[]const u8 = null,
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    pub fn holds(b: Box, x: f32, y: f32) bool {
        return x >= b.x and x < b.x + b.w and y >= b.y and y < b.y + b.h;
    }
};

/// A group drawn around its nodes.
pub const Group = struct {
    name: []const u8,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
};

pub const Rect = struct { x: f32, y: f32, w: f32, h: f32 };

/// What a key had last time, so it can have it again.
///
/// Lives across snapshots, unlike everything else here: that is the
/// whole point of it.
pub const Memory = struct {
    gpa: std.mem.Allocator,
    /// layout_key, duped here, to the slot it was given.
    slots: std.StringHashMapUnmanaged(Slot) = .empty,
    /// Per area and layer, the most columns it has ever needed.
    ///
    /// High-water marks, so a layer never narrows. A layer that shrank
    /// when a container stopped would drag every layer right of it
    /// leftwards, which is exactly the shifting this is here to stop.
    widest: std.StringHashMapUnmanaged(u32) = .empty,
    /// Per area, the most rows it has ever needed, for the same reason.
    tallest: std.StringHashMapUnmanaged(u32) = .empty,
    /// How far a node has been dragged from its slot, by layout key.
    ///
    /// Kept here with the slots, and for the same reason: a machine
    /// that relists every few seconds would otherwise snap a node back
    /// the moment somebody let go of it. The offset is in document
    /// units and is applied when the box is placed, before the grid
    /// index is built, so what is under the pointer stays correct.
    moved: std.StringHashMapUnmanaged([2]f32) = .empty,

    pub fn init(gpa: std.mem.Allocator) Memory {
        return .{ .gpa = gpa };
    }

    pub fn deinit(m: *Memory) void {
        var it = m.slots.iterator();
        while (it.next()) |e| {
            m.gpa.free(e.key_ptr.*);
            m.gpa.free(e.value_ptr.area);
        }
        m.slots.deinit(m.gpa);
        freeKeys(&m.widest, m.gpa);
        freeKeys(&m.tallest, m.gpa);
        freeKeys(&m.moved, m.gpa);
        m.* = undefined;
    }

    fn freeKeys(map: anytype, gpa: std.mem.Allocator) void {
        var it = map.iterator();
        while (it.next()) |e| gpa.free(e.key_ptr.*);
        map.deinit(gpa);
    }

    /// Forgets everything. For a test, and for a deliberate re-layout.
    pub fn clear(m: *Memory) void {
        const gpa = m.gpa;
        m.deinit();
        m.* = .init(gpa);
    }

    fn remember(m: *Memory, key: []const u8, slot: Slot) !void {
        if (m.slots.getPtr(key)) |existing| {
            if (!std.mem.eql(u8, existing.area, slot.area)) {
                m.gpa.free(existing.area);
                existing.area = try m.gpa.dupe(u8, slot.area);
            }
            existing.layer = slot.layer;
            existing.index = slot.index;
            return;
        }
        if (m.slots.count() >= max_remembered) return;

        const key_copy = try m.gpa.dupe(u8, key);
        errdefer m.gpa.free(key_copy);
        const area_copy = try m.gpa.dupe(u8, slot.area);
        errdefer m.gpa.free(area_copy);
        try m.slots.put(m.gpa, key_copy, .{
            .area = area_copy,
            .layer = slot.layer,
            .index = slot.index,
        });
    }

    /// Moves a node by `by`, on top of wherever it has been moved to
    /// already, and says where it ended up.
    ///
    /// Adding rather than setting, because a drag arrives as a delta
    /// and somebody dragging a node twice means the second drag to
    /// carry on from the first.
    pub fn nudge(m: *Memory, key: []const u8, by: [2]f32) ![2]f32 {
        if (m.moved.getPtr(key)) |held| {
            held[0] += by[0];
            held[1] += by[1];
            return held.*;
        }
        if (m.moved.count() >= max_remembered) return by;
        const copy = try m.gpa.dupe(u8, key);
        errdefer m.gpa.free(copy);
        try m.moved.put(m.gpa, copy, by);
        return by;
    }

    /// Puts a node back where the layout wanted it.
    pub fn unnudge(m: *Memory, key: []const u8) void {
        if (m.moved.fetchRemove(key)) |gone| m.gpa.free(gone.key);
    }

    fn raise(map: *std.StringHashMapUnmanaged(u32), gpa: std.mem.Allocator, key: []const u8, value: u32) !u32 {
        if (map.getPtr(key)) |held| {
            held.* = @max(held.*, value);
            return held.*;
        }
        const copy = try gpa.dupe(u8, key);
        errdefer gpa.free(copy);
        try map.put(gpa, copy, value);
        return value;
    }
};

/// Everything placed, and an index over it.
pub const Placement = struct {
    /// Which snapshot this was built for.
    seq: u64 = 0,
    boxes: std.ArrayList(Box) = .empty,
    groups: std.ArrayList(Group) = .empty,
    /// The area holding everything that belongs to no project.
    ///
    /// No box is drawn round it, because a box would say those nodes
    /// belonged together. It is kept because it still has a corner, and
    /// where a loose node sits relative to that corner is the thing
    /// that has to stay still.
    loose: ?Rect = null,
    /// The grid, as a list of box indices per cell.
    cells: std.ArrayList(std.ArrayList(u32)) = .empty,
    /// For each node in the graph, which box is its own, or `unplaced`.
    ///
    /// Drawing the edges needs this for both ends of every edge, and
    /// searching the boxes for them was the whole cost of a frame:
    /// several hundred edges times several hundred boxes times a string
    /// compare, every time the map moved.
    of_node: std.ArrayList(u32) = .empty,
    cols: usize = 0,
    rows: usize = 0,
    bounds: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },

    pub const unplaced = std.math.maxInt(u32);

    pub fn deinit(p: *Placement, gpa: std.mem.Allocator) void {
        for (p.cells.items) |*cell| cell.deinit(gpa);
        p.cells.deinit(gpa);
        p.of_node.deinit(gpa);
        p.groups.deinit(gpa);
        p.boxes.deinit(gpa);
        p.* = .{};
    }

    pub const cell_w = node_w + gap_x;
    pub const cell_h = node_h + gap_y;

    /// The boxes in the cell a point falls in.
    pub fn at(p: *const Placement, x: f32, y: f32) []const u32 {
        if (p.cols == 0 or p.rows == 0) return &.{};
        if (x < p.bounds.x or y < p.bounds.y) return &.{};
        const cx: usize = @intFromFloat(@max(0, (x - p.bounds.x) / cell_w));
        const cy: usize = @intFromFloat(@max(0, (y - p.bounds.y) / cell_h));
        if (cx >= p.cols or cy >= p.rows) return &.{};
        return p.cells.items[cy * p.cols + cx].items;
    }

    /// What is under a point, or null.
    pub fn hit(p: *const Placement, x: f32, y: f32) ?usize {
        // A box can overlap the cell beside or above it, so those are
        // looked at too: still a constant number of cells, never the
        // whole graph.
        var dy: i32 = -1;
        while (dy <= 0) : (dy += 1) {
            var dx: i32 = -1;
            while (dx <= 0) : (dx += 1) {
                const nx = x + @as(f32, @floatFromInt(dx)) * cell_w;
                const ny = y + @as(f32, @floatFromInt(dy)) * cell_h;
                for (p.at(nx, ny)) |i| {
                    if (p.boxes.items[i].holds(x, y)) return i;
                }
            }
        }
        return null;
    }

    /// Where a node's box is, by its index in the graph.
    pub fn boxOfNode(p: *const Placement, node: usize) ?usize {
        if (node >= p.of_node.items.len) return null;
        const box = p.of_node.items[node];
        return if (box == unplaced) null else box;
    }
};

/// One node on its way to a slot.
const Pending = struct {
    node: usize,
    key: []const u8,
    area: []const u8,
    layer: u8,
};

fn byKey(_: void, a: Pending, b: Pending) bool {
    return std.mem.order(u8, a.key, b.key) == .lt;
}

fn byName(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// Which groups are folded into a single node.
pub const Collapsed = struct {
    names: *const std.StringHashMapUnmanaged(void),

    pub fn holds(c: Collapsed, name: []const u8) bool {
        return c.names.contains(name);
    }

    /// Nothing collapsed.
    pub const none: Collapsed = .{ .names = &empty_set };
};

const empty_set: std.StringHashMapUnmanaged(void) = .empty;

/// What decides which box a node is drawn inside (#30).
///
/// The map is only as useful as its grouping: by Compose project is
/// right on a laptop with ten projects, by context is right when two
/// engines are in play, and by a label is what somebody reaches for
/// when their own convention is the one that matters.
///
/// Namespace and cluster-node are the Kubernetes ones this issue also
/// asks for. They are not here because no node has a namespace yet:
/// they belong with #8, and adding empty cases now would be a picker
/// offering two choices that do nothing.
pub const By = union(enum) {
    /// The Compose project, or a namespace when there is one.
    project,
    /// The engine and context a thing came from: "local docker".
    context,
    /// The value of one label, for somebody's own convention.
    label: []const u8,
    /// No grouping at all: everything loose, laid out by layer.
    none,

    pub fn eql(a: By, b: By) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .label => std.mem.eql(u8, a.label, b.label),
            else => true,
        };
    }

    /// What to call this in a sentence.
    pub fn word(by: By) []const u8 {
        return switch (by) {
            .project => "project",
            .context => "context",
            .label => "label",
            .none => "nothing",
        };
    }
};

/// Which area a node belongs to, or "" for none.
///
/// The string belongs to the graph's arena or is static, so it lives
/// as long as the snapshot the node came from.
pub fn areaOf(node: model.Node, by: By) []const u8 {
    return switch (by) {
        .project => node.group orelse "",
        .context => node.context,
        .none => "",
        .label => |key| {
            const labels = node.labels orelse return "";
            return labels.map.get(key) orelse "";
        },
    };
}

/// Lays the graph out, keeping what it can where it was.
///
/// `memory` is read and written: it is what makes a second call on a
/// slightly different graph leave the unchanged part alone. Pass a fresh
/// one to lay out from nothing.
pub fn place(gpa: std.mem.Allocator, g: *const Graph, memory: *Memory) !Placement {
    return placeSome(gpa, g, memory, .none, .project);
}

/// As `place`, with some groups folded into one node each, grouped by
/// whatever `by` says.
/// Which nodes to place at all.
///
/// A layout of the whole machine with most of it hidden is a layout
/// full of holes: the few nodes left sit where they sat in a crowd,
/// which is far apart, so framing them zooms out until each is a
/// smudge. Told what is shown, the layout packs only those and they
/// arrive next to each other, which is the whole point of having
/// asked for them.
pub const Shown = struct {
    /// Answers for a node's index in the graph. Null places all.
    holds: ?*const fn (*const anyopaque, usize) bool = null,
    ctx: *const anyopaque = undefined,

    pub fn has(s: Shown, i: usize) bool {
        const f = s.holds orelse return true;
        return f(s.ctx, i);
    }

    pub const all: Shown = .{};
};

pub fn placeSome(gpa: std.mem.Allocator, g: *const Graph, memory: *Memory, collapsed: Collapsed, by: By) !Placement {
    return placeShown(gpa, g, memory, collapsed, by, .all);
}

pub fn placeShown(
    gpa: std.mem.Allocator,
    g: *const Graph,
    memory: *Memory,
    collapsed: Collapsed,
    by: By,
    shown: Shown,
) !Placement {
    var p: Placement = .{ .seq = g.seq };
    errdefer p.deinit(gpa);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Everything that needs a place, with what decides it.
    var pending: std.ArrayList(Pending) = .empty;
    for (g.nodes.items, 0..) |node, i| {
        if (node.id.len == 0) continue;
        if (!shown.has(i)) continue;
        try pending.append(arena, .{
            .node = i,
            .key = node.layout_key,
            .area = areaOf(node, by),
            .layer = layerOf(node.kind),
        });
    }
    if (pending.items.len == 0) {
        try p.of_node.ensureTotalCapacity(gpa, g.nodes.items.len);
        for (0..g.nodes.items.len) |_| p.of_node.appendAssumeCapacity(Placement.unplaced);
        return p;
    }

    // Sorted by key, so which node gets the lowest free slot does not
    // depend on the order the engine happened to list things in.
    std.mem.sort(Pending, pending.items, {}, byKey);

    // Each distinct group gets a number, so a slot can be one integer
    // rather than a formatted string. Formatting one per probe was what
    // put the cold layout of 500 nodes over a frame.
    var area_no: std.StringHashMapUnmanaged(u32) = .empty;
    for (pending.items) |item| {
        if (area_no.contains(item.area)) continue;
        try area_no.put(arena, item.area, area_no.count());
    }

    // Slots already spoken for this time round.
    var taken: std.AutoHashMapUnmanaged(u64, void) = .empty;
    var slots = try arena.alloc(Slot, pending.items.len);

    // First pass: everybody who has been here before and can have their
    // old slot back, takes it. Nobody is pushed along by a newcomer.
    var settled = try arena.alloc(bool, pending.items.len);
    @memset(settled, false);
    for (pending.items, 0..) |item, n| {
        const had = memory.slots.get(item.key) orelse continue;
        if (!std.mem.eql(u8, had.area, item.area) or had.layer != item.layer) continue;
        const mark = slotKey(area_no.get(item.area).?, item.layer, had.index);
        if (taken.contains(mark)) continue;
        try taken.put(arena, mark, {});
        slots[n] = .{ .area = item.area, .layer = item.layer, .index = had.index };
        settled[n] = true;
    }

    // Second pass: everybody else takes the lowest free index in their
    // own column. Lowest rather than next, so a gap left by something
    // that went away is filled instead of the map growing for ever.
    for (pending.items, 0..) |item, n| {
        if (settled[n]) continue;
        const no = area_no.get(item.area).?;
        var index: u32 = 0;
        while (true) : (index += 1) {
            const mark = slotKey(no, item.layer, index);
            if (!taken.contains(mark)) {
                try taken.put(arena, mark, {});
                break;
            }
        }
        slots[n] = .{ .area = item.area, .layer = item.layer, .index = index };
    }

    for (pending.items, 0..) |item, n| {
        memory.remember(item.key, slots[n]) catch {};
    }

    // How wide each column of each group is, and how tall each group.
    // Worked out here with integer keys and written back once each, so
    // the cost is per group rather than per node.
    var wide_now: std.AutoHashMapUnmanaged(u64, u32) = .empty;
    var tall_now: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    for (pending.items, 0..) |item, n| {
        const no = area_no.get(item.area).?;
        const wk = slotKey(no, item.layer, 0);
        const cols = slots[n].index / max_rows + 1;
        const wr = try wide_now.getOrPutValue(arena, wk, 0);
        wr.value_ptr.* = @max(wr.value_ptr.*, cols);
        const tr = try tall_now.getOrPutValue(arena, no, 0);
        tr.value_ptr.* = @max(tr.value_ptr.*, @min(max_rows, slots[n].index + 1));
    }
    // High-water marks, so nothing ever narrows.
    var area_it = area_no.iterator();
    while (area_it.next()) |e| {
        const no = e.value_ptr.*;
        for (0..layers) |layer| {
            const cols = wide_now.get(slotKey(no, @intCast(layer), 0)) orelse continue;
            const key = try areaLayerKey(arena, e.key_ptr.*, @intCast(layer));
            _ = try Memory.raise(&memory.widest, memory.gpa, key, cols);
        }
        if (tall_now.get(no)) |rows| {
            _ = try Memory.raise(&memory.tallest, memory.gpa, e.key_ptr.*, rows);
        }
    }

    // The groups, in name order, stacked down the map. Ungrouped last,
    // because a Compose project is the thing somebody came to look at
    // and the loose volumes and images are the background.
    var names: std.ArrayList([]const u8) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (pending.items) |item| {
        if (item.area.len == 0) continue;
        if (seen.contains(item.area)) continue;
        try seen.put(arena, item.area, {});
        try names.append(arena, item.area);
    }
    std.mem.sort([]const u8, names.items, {}, byName);
    var has_loose = false;
    for (pending.items) |item| {
        if (item.area.len == 0) has_loose = true;
    }
    if (has_loose) try names.append(arena, "");

    // Each group's origin and size.
    var origin: std.StringHashMapUnmanaged(Rect) = .empty;
    var y: f32 = 0;
    for (names.items) |name| {
        var w: f32 = 0;
        for (0..layers) |layer| {
            const k = try areaLayerKey(arena, name, @intCast(layer));
            const cols = memory.widest.get(k) orelse 0;
            w += @as(f32, @floatFromInt(cols)) * Placement.cell_w;
        }
        const rows = memory.tallest.get(name) orelse 0;
        const h = @as(f32, @floatFromInt(rows)) * Placement.cell_h;
        const r: Rect = .{
            .x = 0,
            .y = y,
            .w = @max(w, Placement.cell_w) + 2 * group_pad,
            .h = @max(h, Placement.cell_h) + 2 * group_pad,
        };
        try origin.put(arena, name, r);
        // A group with no name gets no box drawn round it: those nodes
        // belong to nothing, and a box would say they belonged together.
        if (name.len > 0) {
            try p.groups.append(gpa, .{
                .name = name,
                .x = r.x,
                .y = r.y,
                .w = r.w,
                .h = r.h,
            });
        } else {
            p.loose = r;
        }
        y += r.h + group_gap;
    }

    // Where each column of each group starts: every column left of it,
    // at its own remembered width. Worked out once per group rather
    // than once per node, which is the difference between this costing
    // nothing and costing most of the layout.
    var column_x: std.AutoHashMapUnmanaged(u64, f32) = .empty;
    var col_it = area_no.iterator();
    while (col_it.next()) |e| {
        var dx: f32 = 0;
        for (0..layers) |layer| {
            try column_x.put(arena, slotKey(e.value_ptr.*, @intCast(layer), 0), dx);
            const k = try areaLayerKey(arena, e.key_ptr.*, @intCast(layer));
            const cols = memory.widest.get(k) orelse 0;
            dx += @as(f32, @floatFromInt(cols)) * Placement.cell_w;
        }
    }

    // Everything is placed before anything is folded, so a group's
    // size is the same whether it is collapsed or not. That is what
    // makes expanding one again move nothing at all: collapsing hides
    // detail, it does not reclaim the room, and the room is exactly
    // what a jump would come from.
    try p.of_node.ensureTotalCapacity(gpa, g.nodes.items.len);
    for (0..g.nodes.items.len) |_| p.of_node.appendAssumeCapacity(Placement.unplaced);

    // How many share each layout key, for the replica count.
    var replicas: std.StringHashMapUnmanaged(usize) = .empty;
    for (pending.items) |item| {
        const e = try replicas.getOrPutValue(arena, item.key, 0);
        e.value_ptr.* += 1;
    }
    // And how many are in each group, for a collapsed one.
    var in_area: std.StringHashMapUnmanaged(usize) = .empty;
    for (pending.items) |item| {
        const e = try in_area.getOrPutValue(arena, item.area, 0);
        e.value_ptr.* += 1;
    }

    // Which key or group has already been drawn once.
    var drawn: std.StringHashMapUnmanaged(u32) = .empty;

    for (pending.items, 0..) |item, n| {
        const slot = slots[n];
        const area = origin.get(item.area).?;
        const collapse_group = item.area.len > 0 and collapsed.holds(item.area);
        const fold_replicas = !collapse_group and (replicas.get(item.key) orelse 1) > replicas_shown;

        // A folded node is not drawn again; it points at the box that
        // stands for it, so a link to it still has somewhere to go.
        if (collapse_group or fold_replicas) {
            const fold_key = if (collapse_group) item.area else item.key;
            if (drawn.get(fold_key)) |box| {
                p.of_node.items[item.node] = box;
                continue;
            }
            try drawn.put(arena, fold_key, @intCast(p.boxes.items.len));
        }

        var dx = column_x.get(slotKey(area_no.get(item.area).?, slot.layer, 0)).?;
        dx += @as(f32, @floatFromInt(slot.index / max_rows)) * Placement.cell_w;
        const dy = @as(f32, @floatFromInt(slot.index % max_rows)) * Placement.cell_h;

        // A collapsed group's one node sits at the group's corner,
        // where the eye already is, rather than wherever its first
        // member happened to be slotted.
        var at_x = if (collapse_group) area.x + group_pad else area.x + group_pad + dx;
        var at_y = if (collapse_group) area.y + group_pad else area.y + group_pad + dy;

        // Where somebody put it, if they put it anywhere. A folded
        // group is left alone: the box is the group, not the node whose
        // key this is, and moving it would move something else when the
        // group was opened again.
        if (!collapse_group) {
            if (memory.moved.get(item.key)) |shift| {
                at_x += shift[0];
                at_y += shift[1];
            }
        }

        p.of_node.items[item.node] = @intCast(p.boxes.items.len);
        try p.boxes.append(gpa, .{
            .node = item.node,
            .stands_for = if (collapse_group)
                in_area.get(item.area) orelse 1
            else if (fold_replicas)
                replicas.get(item.key) orelse 1
            else
                1,
            .group = if (collapse_group) item.area else null,
            .x = at_x,
            .y = at_y,
            .w = node_w,
            .h = node_h,
        });
    }

    try finish(gpa, &p);
    return p;
}

/// A group, a column and a row as one integer.
///
/// Packed rather than formatted: the second pass probes this key once
/// per index it tries, and building a string each time was most of the
/// cost of laying out a large machine from cold.
fn slotKey(area_no: u32, layer: u8, index: u32) u64 {
    return (@as(u64, area_no) << 40) | (@as(u64, layer) << 32) | index;
}

fn areaLayerKey(arena: std.mem.Allocator, area: []const u8, layer: u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}\x00{d}", .{ area, layer });
}

/// Works out the bounds and builds the hit-test grid.
///
/// The node index is filled in as the boxes are made, because a folded
/// node points at the box standing for it rather than at one of its
/// own, and only that loop knows which.
fn finish(gpa: std.mem.Allocator, p: *Placement) !void {
    if (p.boxes.items.len == 0) return;

    var min_x: f32 = std.math.floatMax(f32);
    var min_y: f32 = std.math.floatMax(f32);
    var max_x: f32 = -std.math.floatMax(f32);
    var max_y: f32 = -std.math.floatMax(f32);
    for (p.boxes.items) |box| {
        min_x = @min(min_x, box.x);
        min_y = @min(min_y, box.y);
        max_x = @max(max_x, box.x + box.w);
        max_y = @max(max_y, box.y + box.h);
    }
    // The group boxes count too, or one would hang outside the bounds
    // that fit-to-view is computed from.
    for (p.groups.items) |group| {
        min_x = @min(min_x, group.x);
        min_y = @min(min_y, group.y);
        max_x = @max(max_x, group.x + group.w);
        max_y = @max(max_y, group.y + group.h);
    }
    p.bounds = .{ .x = min_x, .y = min_y, .w = max_x - min_x, .h = max_y - min_y };

    p.cols = @max(1, @as(usize, @intFromFloat(@ceil(p.bounds.w / Placement.cell_w))));
    p.rows = @max(1, @as(usize, @intFromFloat(@ceil(p.bounds.h / Placement.cell_h))));
    try p.cells.ensureTotalCapacity(gpa, p.cols * p.rows);
    for (0..p.cols * p.rows) |_| p.cells.appendAssumeCapacity(.empty);

    for (p.boxes.items, 0..) |box, i| {
        const cx = @min(p.cols - 1, @as(usize, @intFromFloat((box.x - p.bounds.x) / Placement.cell_w)));
        const cy = @min(p.rows - 1, @as(usize, @intFromFloat((box.y - p.bounds.y) / Placement.cell_h)));
        try p.cells.items[cy * p.cols + cx].append(gpa, @intCast(i));
    }
}
