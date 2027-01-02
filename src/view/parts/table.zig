// SPDX-License-Identifier: MIT

//! The same nodes as a sortable table (#24).
//!
//! Not a fallback. A graph drawn on a canvas is nothing to a screen
//! reader and is unreadable to anyone past a few hundred nodes, so the
//! table is how large sets are read and how the app is used without
//! sight. It shows exactly what the map shows, from the same snapshot,
//! and a row and a box select the same thing.
//!
//! Sorting is done here rather than by the widget: zui's table reports
//! which column was clicked and which way, and the rows it asks for are
//! whatever order this file puts them in. That keeps the order one
//! thing the rest of the app can read, instead of something only the
//! widget knows.

const std = @import("std");
const zui = @import("zui");

const App = @import("../App.zig");
const Graph = @import("../../graph/Graph.zig");
const model = @import("../../graph/model.zig");
const status_look = @import("status.zig");
const filter_part = @import("filter.zig");

const Ui = zui.builder.Ui(App);

/// Past this many nodes the canvas is not where anybody should start,
/// so the table opens instead and says why.
///
/// #4 set 500 visible nodes as what the canvas has to hold, and it
/// does: this machine's 400-odd draw in 6 ms. The number here is
/// twice that target, the point at which the map is a wall of boxes
/// whatever the frame rate says.
///
/// Not a hard limit: the map still draws, and one keystroke goes back
/// to it. It is the point at which a map of this machine is a wall of
/// boxes rather than something to read.
pub const too_many_to_draw = 1000;

pub const Column = enum {
    kind,
    name,
    group,
    status,
    reason,
    links,

    pub fn label(c: Column) []const u8 {
        return switch (c) {
            .kind => "Kind",
            .name => "Name",
            .group => "Project",
            .status => "Status",
            .reason => "Why",
            .links => "Links",
        };
    }
};

/// The columns must fit the narrow side of a default window with the
/// links panel open, or the last two are off the right edge and
/// somebody has to scroll sideways to find out what is wrong. These
/// add up to less than that width; they are draggable from there.
/// A fixed column is fixed: it does not give anything back when the
/// table is squeezed, so the four of them plus the two that grow
/// decide the narrowest table there can be. With a rail of controls
/// taking a quarter of the window before the table sees any of it,
/// the old widths added up to more than the window had and the last
/// column was drawn past the table's own edge.
pub const columns: []const zui.widgets.Column = &.{
    .{ .label = "Kind", .width = .{ .fixed = 56 }, .min = 48 },
    .{ .label = "Name", .width = .{ .grow = 2 }, .min = 80 },
    .{ .label = "Project", .width = .{ .fixed = 64 }, .min = 48 },
    .{ .label = "Status", .width = .{ .fixed = 52 }, .min = 48 },
    .{ .label = "Why", .width = .{ .grow = 1 }, .min = 56 },
    .{ .label = "Links", .width = .{ .fixed = 40 }, .min = 36 },
};

/// One row's worth, gathered once so sorting and drawing agree.
pub const Row = struct {
    /// Index into the graph's `nodes`.
    node: u32,
    links: u32,
};

/// The rows, in the order they are shown.
///
/// Rebuilt when the snapshot or the sort changes, not every frame: a
/// table redrawn while nothing has changed must not sort again.
pub const Rows = struct {
    seq: u64 = 0,
    sort: ?zui.widgets.Sort = null,
    /// The filter these rows were built for, so a changed filter
    /// rebuilds them and an unchanged one does not.
    filter: [filter_part.max_query]u8 = undefined,
    filter_len: usize = 0,
    /// How many nodes the mask these rows were built from held.
    ///
    /// The query text is not enough to tell one mask from another.
    /// Narrowing to what the selection touches changes which nodes
    /// are shown without changing a character of the query, and
    /// without this the rows are taken for fresh and never rebuilt:
    /// the list goes on naming whatever the last selection touched.
    shown: usize = 0,
    narrowed: bool = false,
    items: std.ArrayList(Row) = .empty,

    pub fn deinit(r: *Rows, gpa: std.mem.Allocator) void {
        r.items.deinit(gpa);
        r.* = .{};
    }
};

/// Whether `rows` is still the right answer for this graph, sort and
/// filter.
pub fn current(rows: *const Rows, g: *const Graph, sort: ?zui.widgets.Sort, mask: *const filter_part.Mask) bool {
    if (rows.seq != g.seq) return false;
    if (!std.mem.eql(u8, rows.filter[0..rows.filter_len], mask.query[0..mask.query_len])) return false;
    if (rows.shown != mask.shown or rows.narrowed != mask.filtering) return false;
    const a = rows.sort orelse return sort == null;
    const b = sort orelse return false;
    return a.column == b.column and a.descending == b.descending;
}

/// Builds the rows for a graph, in the order `sort` asks for.
/// The rows a graph gives, in the order `sort` asks for, narrowed to
/// what `mask` matches.
///
/// The table hides what does not match where the map fades it. The
/// same nodes match in both: a reader going through rows one at a time
/// would get nothing from rows that are there to be skipped, and the
/// map fades only because moving boxes would lose somebody's place.
pub fn build(gpa: std.mem.Allocator, g: *const Graph, sort: ?zui.widgets.Sort, mask: *const filter_part.Mask) !Rows {
    var rows: Rows = .{ .seq = g.seq, .sort = sort };
    rows.filter_len = mask.query_len;
    @memcpy(rows.filter[0..rows.filter_len], mask.query[0..rows.filter_len]);
    rows.shown = mask.shown;
    rows.narrowed = mask.filtering;
    errdefer rows.deinit(gpa);

    for (g.nodes.items, 0..) |node, i| {
        if (node.id.len == 0) continue;
        if (!mask.holds(i)) continue;
        try rows.items.append(gpa, .{ .node = @intCast(i), .links = 0 });
    }

    // Link counts in one pass over the edges rather than one pass per
    // row, which at a few hundred of each is the difference between
    // nothing and a noticeable pause.
    var by_node: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer by_node.deinit(gpa);
    for (g.edges.items) |edge| {
        for ([_][]const u8{ edge.from, edge.to }) |id| {
            const n = g.by_id.get(id) orelse continue;
            const e = try by_node.getOrPutValue(gpa, @intCast(n), 0);
            e.value_ptr.* += 1;
        }
    }
    for (rows.items.items) |*row| row.links = by_node.get(row.node) orelse 0;

    const order: Order = .{ .g = g, .sort = sort };
    std.mem.sort(Row, rows.items.items, order, Order.before);
    return rows;
}

const Order = struct {
    g: *const Graph,
    sort: ?zui.widgets.Sort,

    fn before(o: Order, a: Row, b: Row) bool {
        const s = o.sort orelse return o.tieBreak(a, b);
        const by: Column = switch (s.column) {
            0 => .kind,
            1 => .name,
            2 => .group,
            3 => .status,
            4 => .reason,
            else => .links,
        };
        const less = switch (by) {
            .links => if (a.links != b.links) a.links < b.links else return o.tieBreak(a, b),
            // By how bad it is, not alphabetically: sorting by status
            // is a way of asking what is wrong, and the alphabet puts
            // "failed" above "ok" by luck and "stopped" below it by
            // the same luck.
            .status => blk: {
                const x = status_look.rank(o.g.nodes.items[a.node].status);
                const y = status_look.rank(o.g.nodes.items[b.node].status);
                if (x == y) return o.tieBreak(a, b);
                break :blk x < y;
            },
            else => blk: {
                const x = o.cell(a, by);
                const y = o.cell(b, by);
                const cmp = std.mem.order(u8, x, y);
                if (cmp == .eq) return o.tieBreak(a, b);
                break :blk cmp == .lt;
            },
        };
        return if (s.descending) !less else less;
    }

    /// Ties are broken by layout key, so the order is the same every
    /// time: two rows that compare equal must not swap between frames
    /// or the table flickers under the reader.
    fn tieBreak(o: Order, a: Row, b: Row) bool {
        return std.mem.order(
            u8,
            o.g.nodes.items[a.node].layout_key,
            o.g.nodes.items[b.node].layout_key,
        ) == .lt;
    }

    fn cell(o: Order, r: Row, by: Column) []const u8 {
        const node = o.g.nodes.items[r.node];
        return switch (by) {
            .kind => node.kind,
            .name => node.name,
            .group => node.group orelse "",
            .status => status_look.look(node.status).word,
            .reason => node.reason orelse "",
            .links => "",
        };
    }
};

/// The text in one cell.
pub fn cellText(ui: *Ui, g: *const Graph, row: Row, column: usize) []const u8 {
    const node = g.nodes.items[row.node];
    return switch (column) {
        0 => node.kind,
        1 => node.name,
        2 => node.group orelse "",
        3 => status_look.look(node.status).word,
        4 => node.reason orelse "",
        else => ui.fmt("{d}", .{row.links}),
    };
}
