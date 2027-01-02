// SPDX-License-Identifier: MIT

//! The table: every node, in an order somebody chose (#24).

const std = @import("std");
const testing = std.testing;
const zui = @import("zui");
const melocal = @import("melocal");

const subject = melocal.view.table;
const status_look = melocal.view.status;
const Graph = melocal.graph.Graph;
const filter_part = melocal.view.filter;

/// A mask that matches everything, for the tests that are not about
/// filtering.
var no_filter: filter_part.Mask = .{};
const model = melocal.graph.model;

fn add(g: *Graph, id: []const u8, kind: []const u8, name: []const u8, group: []const u8, status: model.Status, reason: []const u8) !void {
    try g.add(.{
        .id = id,
        .layout_key = id,
        .engine = .docker,
        .context = "local docker",
        .kind = kind,
        .name = name,
        .group = if (group.len == 0) null else group,
        .status = status,
        .reason = if (reason.len == 0) null else reason,
        .labels = .{},
    });
}

/// A machine with one of most things on it.
fn aMachine(g: *Graph) !void {
    try add(g, "c1", "container", "shop-web-1", "shop", .ok, "");
    try add(g, "c2", "container", "shop-db-1", "shop", .failed, "Exited (137) 2 hours ago");
    try add(g, "c3", "container", "blog-web-1", "blog", .stopped, "");
    try add(g, "v1", "volume", "shop_data", "", .ok, "");
    try add(g, "i1", "image", "postgres:16", "", .ok, "");
    try add(g, "n1", "network", "shop_default", "shop", .ok, "");
}

fn namesInOrder(gpa: std.mem.Allocator, rows: *const subject.Rows, g: *const Graph) ![][]const u8 {
    const out = try gpa.alloc([]const u8, rows.items.items.len);
    for (rows.items.items, 0..) |row, i| out[i] = g.nodes.items[row.node].name;
    return out;
}

test "every node on the machine has a row, once" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try aMachine(&g);

    var rows = try subject.build(gpa, &g, null, &no_filter);
    defer rows.deinit(gpa);

    try testing.expectEqual(g.liveNodes(), rows.items.items.len);

    // Every node exactly once: a table that quietly dropped a row would
    // be worse than no table, because nobody would know to look
    // elsewhere for what is missing.
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer seen.deinit(gpa);
    for (rows.items.items) |row| {
        try testing.expect(!seen.contains(row.node));
        try seen.put(gpa, row.node, {});
        try testing.expect(g.nodes.items[row.node].id.len != 0);
    }
}

test "a removed node leaves no row behind" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try aMachine(&g);
    const was = g.liveNodes();

    // `remove` empties the slot and keeps the indices valid, so a row
    // built from a stale index would read an emptied node rather than
    // fail. This is the test that says it does not.
    g.remove("c2");

    var rows = try subject.build(gpa, &g, null, &no_filter);
    defer rows.deinit(gpa);
    try testing.expectEqual(was - 1, rows.items.items.len);
    for (rows.items.items) |row| {
        try testing.expect(!std.mem.eql(u8, g.nodes.items[row.node].id, "c2"));
    }
}

test "sorting by name sorts by name, both ways" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try aMachine(&g);

    var up = try subject.build(gpa, &g, .{ .column = 1, .descending = false }, &no_filter);
    defer up.deinit(gpa);
    const a = try namesInOrder(gpa, &up, &g);
    defer gpa.free(a);
    for (a[1..], 0..) |name, i| {
        try testing.expect(std.mem.order(u8, a[i], name) != .gt);
    }

    var down = try subject.build(gpa, &g, .{ .column = 1, .descending = true }, &no_filter);
    defer down.deinit(gpa);
    const b = try namesInOrder(gpa, &down, &g);
    defer gpa.free(b);
    for (b[1..], 0..) |name, i| {
        try testing.expect(std.mem.order(u8, b[i], name) != .lt);
    }
}

test "sorting by status sorts by how bad it is, not by the alphabet" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try aMachine(&g);

    var rows = try subject.build(gpa, &g, .{ .column = 3, .descending = true }, &no_filter);
    defer rows.deinit(gpa);

    // Sorting by status is a way of asking what is wrong. Alphabetical
    // would put "failed" above "ok" by luck and "stopped" below it by
    // the same luck, which answers a different question each time.
    const worst = g.nodes.items[rows.items.items[0].node];
    try testing.expectEqual(model.Status.failed, worst.status);
}

test "the order does not wobble between two builds of the same thing" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try aMachine(&g);

    // Two nodes that compare equal on the sorted column must not swap:
    // a table that reshuffled under a reader each frame would be
    // unusable exactly where it matters most, with many equal rows.
    const sorts = [_]?zui.widgets.Sort{
        null,
        .{ .column = 0 },
        .{ .column = 2 },
        .{ .column = 3 },
        .{ .column = 5, .descending = true },
    };
    for (sorts) |sort| {
        var first = try subject.build(gpa, &g, sort, &no_filter);
        defer first.deinit(gpa);
        var again = try subject.build(gpa, &g, sort, &no_filter);
        defer again.deinit(gpa);
        try testing.expectEqual(first.items.items.len, again.items.items.len);
        for (first.items.items, again.items.items) |x, y| {
            try testing.expectEqual(x.node, y.node);
        }
    }
}

test "the link count is what the graph says, counting both ends" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try aMachine(&g);
    try g.link(.{ .from = "c1", .to = "v1", .kind = .mounts, .confidence = .declared, .evidence = "mount" });
    try g.link(.{ .from = "c1", .to = "n1", .kind = .joins, .confidence = .declared, .evidence = "network" });
    try g.link(.{ .from = "c2", .to = "v1", .kind = .mounts, .confidence = .declared, .evidence = "mount" });

    var rows = try subject.build(gpa, &g, null, &no_filter);
    defer rows.deinit(gpa);

    var by_name: std.StringHashMapUnmanaged(u32) = .empty;
    defer by_name.deinit(gpa);
    for (rows.items.items) |row| try by_name.put(gpa, g.nodes.items[row.node].name, row.links);

    try testing.expectEqual(@as(u32, 2), by_name.get("shop-web-1").?);
    try testing.expectEqual(@as(u32, 2), by_name.get("shop_data").?);
    try testing.expectEqual(@as(u32, 1), by_name.get("shop-db-1").?);
    try testing.expectEqual(@as(u32, 0), by_name.get("postgres:16").?);
}

test "rows are rebuilt when the snapshot or the sort changes, and not otherwise" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    g.seq = 7;
    try aMachine(&g);

    var rows = try subject.build(gpa, &g, null, &no_filter);
    defer rows.deinit(gpa);

    // Sorting a few hundred rows every frame while nothing has changed
    // is the kind of waste that only shows up on somebody else's
    // slower machine.
    try testing.expect(subject.current(&rows, &g, null, &no_filter));
    try testing.expect(!subject.current(&rows, &g, .{ .column = 1 }, &no_filter));

    g.seq = 8;
    try testing.expect(!subject.current(&rows, &g, null, &no_filter));
}

test "an empty machine has an empty table rather than no table" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();

    var rows = try subject.build(gpa, &g, .{ .column = 3 }, &no_filter);
    defer rows.deinit(gpa);
    try testing.expectEqual(@as(usize, 0), rows.items.items.len);
}

test "narrowing the map rebuilds the rows, though the query never changed" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try aMachine(&g);

    const q = filter_part.parse("kind:container");
    var mask = try filter_part.apply(gpa, &g, &q, false, null);
    defer mask.deinit(gpa);
    try testing.expect(mask.filtering);
    const all = mask.shown;
    try testing.expectEqual(@as(usize, 3), all);

    var rows = try subject.build(gpa, &g, null, &mask);
    defer rows.deinit(gpa);
    try testing.expectEqual(all, rows.items.items.len);

    // What narrowing to a selection does: the same query, one node
    // fewer. Nothing the old staleness check looked at has changed,
    // so without this the rows are taken for fresh and go on naming
    // what the last selection touched.
    for (0..g.nodes.items.len) |i| {
        if (!mask.bits.isSet(i)) continue;
        mask.bits.unset(i);
        break;
    }
    mask.shown = all - 1;

    try testing.expect(!subject.current(&rows, &g, null, &mask));
    var after = try subject.build(gpa, &g, null, &mask);
    defer after.deinit(gpa);
    try testing.expectEqual(all - 1, after.items.items.len);
}
