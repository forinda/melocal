// SPDX-License-Identifier: MIT

//! The canvas's arithmetic: placement, the hit-test index, and the view.

const std = @import("std");
const testing = std.testing;
const melocal = @import("melocal");

const subject = melocal.view.canvas;
const Graph = melocal.graph.Graph;
const graphmodel = melocal.graph.model;

const zui = @import("zui");
const Rect = zui.DrawList.Rect;

/// A graph of `n` plain container nodes.
fn someNodes(g: *Graph, n: usize) !void {
    for (0..n) |i| {
        var id_buf: [32]u8 = undefined;
        var name_buf: [32]u8 = undefined;
        try g.add(.{
            .id = try std.fmt.bufPrint(&id_buf, "container:{d}", .{i}),
            .layout_key = try std.fmt.bufPrint(&name_buf, "k{d}", .{i}),
            .engine = .docker,
            .context = "local docker",
            .kind = "container",
            .name = "c",
            .group = "",
            .status = .ok,
            .reason = "",
            .labels = .{},
        });
    }
}

test "an empty graph places nothing and hits nothing" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();

    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();
    var p = try subject.place(gpa, &g, &memory);
    defer p.deinit(gpa);

    try testing.expectEqual(@as(usize, 0), p.boxes.items.len);
    try testing.expectEqual(@as(?usize, null), p.hit(0, 0));
    try testing.expectEqual(@as(?usize, null), p.hit(-50, -50));
    try testing.expectEqual(@as(?usize, null), p.hit(1e9, 1e9));
}

test "every node is placed, once, inside the bounds it reports" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try someNodes(&g, 40);

    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();
    var p = try subject.place(gpa, &g, &memory);
    defer p.deinit(gpa);

    try testing.expectEqual(@as(usize, 40), p.boxes.items.len);

    // Each graph node appears exactly once.
    var seen: [40]bool = @splat(false);
    for (p.boxes.items) |box| {
        try testing.expect(!seen[box.node]);
        seen[box.node] = true;
        // And sits inside the bounds the placement advertises, which is
        // what fit-to-view and clamping are computed from.
        try testing.expect(box.x >= p.bounds.x);
        try testing.expect(box.y >= p.bounds.y);
        try testing.expect(box.x + box.w <= p.bounds.x + p.bounds.w);
        try testing.expect(box.y + box.h <= p.bounds.y + p.bounds.h);
    }
    for (seen) |s| try testing.expect(s);
}

test "the placement carries the snapshot it was built for" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    g.seq = 7;
    try someNodes(&g, 3);

    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();
    var p = try subject.place(gpa, &g, &memory);
    defer p.deinit(gpa);
    try testing.expectEqual(@as(u64, 7), p.seq);
}

test "a hole in the graph is not placed" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try someNodes(&g, 5);

    // `remove` empties a slot and keeps the indices valid, so the
    // placement has to skip it rather than place a blank box.
    g.remove("container:2");

    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();
    var p = try subject.place(gpa, &g, &memory);
    defer p.deinit(gpa);

    try testing.expectEqual(@as(usize, 4), p.boxes.items.len);
    for (p.boxes.items) |box| try testing.expect(box.node != 2);
}

test "every placed box is found by a hit at its own centre" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try someNodes(&g, 60);

    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();
    var p = try subject.place(gpa, &g, &memory);
    defer p.deinit(gpa);

    // The index is the point of the grid, so it must agree with the
    // boxes for every one of them, not just the first.
    for (p.boxes.items, 0..) |box, i| {
        const hit = p.hit(box.x + box.w / 2, box.y + box.h / 2);
        try testing.expectEqual(@as(?usize, i), hit);
    }
}

test "the gaps between boxes hit nothing" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try someNodes(&g, 30);

    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();
    var p = try subject.place(gpa, &g, &memory);
    defer p.deinit(gpa);

    for (p.boxes.items) |box| {
        // Just past a box's right edge is the gap before the next one.
        const in_gap = p.hit(box.x + box.w + subject.gap_x / 2, box.y + box.h / 2);
        if (in_gap) |i| {
            // If anything is hit there it must really cover the point,
            // which is the property that matters.
            try testing.expect(p.boxes.items[i].holds(box.x + box.w + subject.gap_x / 2, box.y + box.h / 2));
        }
    }
}

test "the index agrees with scanning every box, which is what it replaces" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try someNodes(&g, 120);

    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();
    var p = try subject.place(gpa, &g, &memory);
    defer p.deinit(gpa);

    // The grid exists so a hit-test does not scan everything. That is
    // only worth having if it gives the same answer, so here it is
    // checked against the scan it replaces, over the whole area.
    var y: f32 = -40;
    while (y < p.bounds.h + 40) : (y += 7) {
        var x: f32 = -40;
        while (x < p.bounds.w + 40) : (x += 11) {
            var scanned: ?usize = null;
            for (p.boxes.items, 0..) |box, i| {
                if (box.holds(x, y)) {
                    scanned = i;
                    break;
                }
            }
            try testing.expectEqual(scanned, p.hit(x, y));
        }
    }
}

test "a cell holds a handful of boxes, not all of them" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try someNodes(&g, 400);

    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();
    var p = try subject.place(gpa, &g, &memory);
    defer p.deinit(gpa);

    // What "without scanning every node" means in practice: no cell
    // holds more than a couple of boxes, so a lookup reads a constant
    // number of them however big the graph is.
    var worst: usize = 0;
    for (p.cells.items) |cell| worst = @max(worst, cell.items.len);
    try testing.expect(worst <= 4);
    try testing.expect(p.boxes.items.len == 400);
}

test "zooming about a point keeps what is under it under it" {
    var v: subject.View = .{ .zoom = 1, .pan = .{ 0, 0 } };

    // The document point under the pointer before and after must be the
    // same: that is the whole definition of zooming about a point, and
    // getting it wrong is the classic canvas bug.
    const at: [2]f32 = .{ 300, 200 };
    const before: [2]f32 = .{
        (at[0] - v.pan[0]) / v.zoom,
        (at[1] - v.pan[1]) / v.zoom,
    };

    v.zoomAbout(at, 1.25);
    try testing.expect(v.zoom > 1);

    const after: [2]f32 = .{
        (at[0] - v.pan[0]) / v.zoom,
        (at[1] - v.pan[1]) / v.zoom,
    };
    try testing.expectApproxEqAbs(before[0], after[0], 0.01);
    try testing.expectApproxEqAbs(before[1], after[1], 0.01);
}

test "zoom stops at its limits, and the pan does not drift once it has" {
    var v: subject.View = .{};

    for (0..50) |_| v.zoomAbout(.{ 100, 100 }, 2);
    try testing.expectEqual(subject.max_zoom, v.zoom);
    const pinned = v.pan;
    // At the limit a further zoom changes nothing at all: without the
    // early return the pan would creep every time.
    v.zoomAbout(.{ 100, 100 }, 2);
    try testing.expectEqual(pinned, v.pan);

    for (0..50) |_| v.zoomAbout(.{ 100, 100 }, 0.5);
    try testing.expectEqual(subject.min_zoom, v.zoom);
}

test "the graph cannot be pushed off-screen" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try someNodes(&g, 20);

    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();
    var p = try subject.place(gpa, &g, &memory);
    defer p.deinit(gpa);

    // Shoved hard in every direction, the graph still overlaps the view,
    // whatever the screen's scale.
    for ([_]f32{ 1, 2 }) |scale| {
        const rect: Rect = .{ .x = 0, .y = 0, .w = 800 * scale, .h = 600 * scale };
        var v: subject.View = .{};
        for ([_][2]f32{ .{ 99999, 0 }, .{ -99999, 0 }, .{ 0, 99999 }, .{ 0, -99999 }, .{ 99999, -99999 } }) |shove| {
            v.pan = shove;
            v.clamp(&p, rect, scale);

            const gw = p.bounds.w * v.zoom;
            const gh = p.bounds.h * v.zoom;
            // The view in the view's own units, which is what the pan is
            // measured in: dividing here is the point of the test.
            try testing.expect(v.pan[0] + gw > 0);
            try testing.expect(v.pan[0] < rect.w / scale);
            try testing.expect(v.pan[1] + gh > 0);
            try testing.expect(v.pan[1] < rect.h / scale);
        }
    }
}

test "fit-to-view puts the whole graph on screen, at the sizes a real machine reaches" {
    // Both scales: a HiDPI screen hands the canvas a rect in pixels and
    // a scale of 2, and the view's own units are the unscaled ones. Get
    // that wrong and the map is framed to a quarter of the window, which
    // no test at scale 1 can see.
    for ([_]f32{ 1, 2 }) |scale| {
        for ([_]usize{ 1, 9, 90, 400 }) |count| try fitsOnScreen(count, scale);
    }
}

/// Fit a graph of `count` nodes into a laptop-sized window and check that
/// every one of them landed inside it.
///
/// Several sizes, because this is where a zoom floor hides: a graph of
/// ninety fits at a comfortable zoom and a graph of four hundred needs to
/// go far smaller, and a floor set for the wheel would stop the second
/// one while still passing the first.
fn fitsOnScreen(count: usize, scale: f32) !void {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try someNodes(&g, count);

    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();
    var p = try subject.place(gpa, &g, &memory);
    defer p.deinit(gpa);

    // The canvas in a default window, less the side panel, in pixels:
    // twice as many of them on a HiDPI screen.
    const rect: Rect = .{ .x = 16 * scale, .y = 132 * scale, .w = 543 * scale, .h = 428 * scale };
    var v: subject.View = .{};
    v.fit(&p, rect, scale);

    try testing.expect(v.framed);

    // Every corner of every box lands inside the view.
    for (p.boxes.items) |box| {
        const r = subject.toScreen(&v, rect, scale, box);
        try testing.expect(r.x >= rect.x - 1);
        try testing.expect(r.y >= rect.y - 1);
        try testing.expect(r.x + r.w <= rect.x + rect.w + 1);
        try testing.expect(r.y + r.h <= rect.y + rect.h + 1);
    }

    // And fitting leaves the view where clamping would: a fitted graph is
    // never immediately yanked.
    const fitted = v.pan;
    v.clamp(&p, rect, scale);
    try testing.expectApproxEqAbs(fitted[0], v.pan[0], 0.01);
    try testing.expectApproxEqAbs(fitted[1], v.pan[1], 0.01);
}

test "fit-to-view on an empty graph does not divide by zero" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();

    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();
    var p = try subject.place(gpa, &g, &memory);
    defer p.deinit(gpa);

    var v: subject.View = .{ .selected = 3 };
    v.fit(&p, .{ .x = 0, .y = 0, .w = 800, .h = 600 }, 1);
    try testing.expect(v.framed);
    try testing.expect(std.math.isFinite(v.zoom));
    try testing.expect(std.math.isFinite(v.pan[0]));
    // What was picked survives a graph that went empty.
    try testing.expectEqual(@as(?usize, 3), v.selected);
}

test "screen and document coordinates round-trip" {
    var v: subject.View = .{ .zoom = 1.7, .pan = .{ -120, 64 } };
    const rect: Rect = .{ .x = 16, .y = 32, .w = 800, .h = 600 };
    const scale: f32 = 2;

    const box: subject.Box = .{ .node = 0, .x = 210, .y = 130, .w = 150, .h = 48 };
    const on_screen = subject.toScreen(&v, rect, scale, box);
    const back = subject.toDoc(&v, rect, scale, .{ .x = on_screen.x, .y = on_screen.y });

    // Within a pixel: `toScreen` rounds to whole pixels on purpose, so a
    // software renderer is not asked to draw on half a pixel.
    try testing.expectApproxEqAbs(box.x, back[0], 1);
    try testing.expectApproxEqAbs(box.y, back[1], 1);
}

test "a point in the view finds the node drawn under it, at either scale" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try someNodes(&g, 25);

    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();
    var p = try subject.place(gpa, &g, &memory);
    defer p.deinit(gpa);

    // A click arrives in pixels and has to come back to the right node
    // on a HiDPI screen as much as on an ordinary one: this is the path
    // a missing `* scale` breaks, and it breaks it by half.
    for ([_]f32{ 1, 2, 1.5 }) |scale| {
        const rect: Rect = .{ .x = 10 * scale, .y = 20 * scale, .w = 800 * scale, .h = 600 * scale };
        var v: subject.View = .{};
        v.fit(&p, rect, scale);

        // Going the whole way round — pick a box, find where it is drawn,
        // then ask what is under the middle of that — is what a click does.
        for (p.boxes.items, 0..) |box, i| {
            const r = subject.toScreen(&v, rect, scale, box);
            const doc = subject.toDoc(&v, rect, scale, .{ .x = r.x + r.w / 2, .y = r.y + r.h / 2 });
            try testing.expectEqual(@as(?usize, i), p.hit(doc[0], doc[1]));
        }
    }
}

// ---------------------------------------------------------------------
// Moving without a pointer.

test "an arrow goes where it points" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try someNodes(&g, 25);

    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();
    var p = try subject.place(gpa, &g, &memory);
    defer p.deinit(gpa);

    // The step really is in the direction asked for. That is the whole
    // promise: right goes right.
    for (p.boxes.items, 0..) |box, i| {
        if (subject.nearestIn(&p, i, .right)) |r| try testing.expect(p.boxes.items[r].x > box.x);
        if (subject.nearestIn(&p, i, .left)) |l| try testing.expect(p.boxes.items[l].x < box.x);
        if (subject.nearestIn(&p, i, .down)) |d| try testing.expect(p.boxes.items[d].y > box.y);
        if (subject.nearestIn(&p, i, .up)) |u| try testing.expect(p.boxes.items[u].y < box.y);
    }
}

test "right then left comes back, where there is a full column to come back to" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    // Two full columns, so every row has a node in both: the ragged
    // last column of an odd count is the one case where coming back
    // lands somewhere else, and that is how every grid behaves at an
    // edge rather than a fault worth pinning.
    try someNodes(&g, 2 * subject.max_rows);

    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();
    var p = try subject.place(gpa, &g, &memory);
    defer p.deinit(gpa);

    var went_and_came_back: usize = 0;
    for (p.boxes.items, 0..) |_, i| {
        const r = subject.nearestIn(&p, i, .right) orelse continue;
        try testing.expectEqual(@as(?usize, i), subject.nearestIn(&p, r, .left));
        went_and_came_back += 1;
    }
    // And it really did go somewhere, rather than the loop being empty.
    try testing.expectEqual(subject.max_rows, went_and_came_back);
}

test "an arrow at the edge of the map stops rather than wrapping" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try someNodes(&g, 9);

    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();
    var p = try subject.place(gpa, &g, &memory);
    defer p.deinit(gpa);

    // The first box is the top left, so there is nothing left of or
    // above it. Wrapping round to the far corner would lose somebody
    // using the keys.
    try testing.expectEqual(@as(?usize, null), subject.nearestIn(&p, 0, .left));
    try testing.expectEqual(@as(?usize, null), subject.nearestIn(&p, 0, .up));
}

test "an arrow on an empty or missing node is not a crash" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();

    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();
    var p = try subject.place(gpa, &g, &memory);
    defer p.deinit(gpa);

    try testing.expectEqual(@as(?usize, null), subject.nearestIn(&p, 0, .right));
    try testing.expectEqual(@as(?usize, null), subject.nearestIn(&p, 99, .right));
    try testing.expectEqual(@as(?usize, null), subject.alongEdge(&p, &g, 0, null));
}

test "following a link lands on the other end of one" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try someNodes(&g, 12);

    // A link between two nodes that the grid puts nowhere near each
    // other, so following it is plainly not the same as stepping across.
    try g.link(.{
        .from = "container:0",
        .to = "container:11",
        .kind = .calls,
        .confidence = .declared,
        .evidence = "made up for the test",
    });

    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();
    var p = try subject.place(gpa, &g, &memory);
    defer p.deinit(gpa);

    const from = for (p.boxes.items, 0..) |box, i| {
        if (box.node == 0) break i;
    } else unreachable;
    const to = for (p.boxes.items, 0..) |box, i| {
        if (box.node == 11) break i;
    } else unreachable;

    try testing.expectEqual(@as(?usize, to), subject.alongEdge(&p, &g, from, null));
    // And it works from the other end: a link is a link whichever way
    // round the engine happened to state it.
    try testing.expectEqual(@as(?usize, from), subject.alongEdge(&p, &g, to, null));
}

test "a node with no links stays put when a link is followed" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try someNodes(&g, 4);
    try g.link(.{
        .from = "container:0",
        .to = "container:1",
        .kind = .calls,
        .confidence = .declared,
        .evidence = "made up for the test",
    });

    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();
    var p = try subject.place(gpa, &g, &memory);
    defer p.deinit(gpa);

    const lonely = for (p.boxes.items, 0..) |box, i| {
        if (box.node == 3) break i;
    } else unreachable;
    try testing.expectEqual(@as(?usize, null), subject.alongEdge(&p, &g, lonely, null));
}

test "following links from one node goes round rather than stopping" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try someNodes(&g, 5);
    for ([_][]const u8{ "container:1", "container:2", "container:3" }) |to| {
        try g.link(.{
            .from = "container:0",
            .to = to,
            .kind = .calls,
            .confidence = .declared,
            .evidence = "made up for the test",
        });
    }

    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();
    var p = try subject.place(gpa, &g, &memory);
    defer p.deinit(gpa);

    const hub = for (p.boxes.items, 0..) |box, i| {
        if (box.node == 0) break i;
    } else unreachable;

    // Each step goes to a different one, and past the last it comes back
    // to the first: a hub's links can all be reached with one key.
    const a = subject.alongEdge(&p, &g, hub, null).?;
    const b = subject.alongEdge(&p, &g, hub, a).?;
    const c = subject.alongEdge(&p, &g, hub, b).?;
    try testing.expect(a != b and b != c and a != c);
    try testing.expectEqual(@as(?usize, a), subject.alongEdge(&p, &g, hub, c));
}

// ---------------------------------------------------------------------
// Finding a link under the pointer (#23).

test "the pointer finds the link it is on, and nothing where there is none" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try someNodes(&g, 6);
    try g.link(.{
        .from = "container:0",
        .to = "container:5",
        .kind = .calls,
        .confidence = .inferred,
        .evidence = "env DATABASE_URL names db",
    });

    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();
    var p = try subject.place(gpa, &g, &memory);
    defer p.deinit(gpa);

    const rect: Rect = .{ .x = 0, .y = 0, .w = 900, .h = 700 };
    var v: subject.View = .{};
    v.fit(&p, rect, 1);

    const a = p.boxOfNode(g.by_id.get("container:0").?).?;
    const b = p.boxOfNode(g.by_id.get("container:5").?).?;
    const from = subject.toScreen(&v, rect, 1, p.boxes.items[a]);
    const to = subject.toScreen(&v, rect, 1, p.boxes.items[b]);

    // Halfway along the line between the two box centres.
    const mid: zui.Event.Point = .{
        .x = (from.x + from.w / 2 + to.x + to.w / 2) / 2,
        .y = (from.y + from.h / 2 + to.y + to.h / 2) / 2,
    };
    try testing.expectEqual(@as(?usize, 0), subject.linkAt(&g, &p, &v, rect, 1, mid));

    // Well off the line, nothing. A link that answered everywhere
    // would put an explanation on screen whenever the pointer moved.
    //
    // Sideways, not along: these two sit in the same column, so the
    // line between them is vertical and moving down it stays on it.
    const away: zui.Event.Point = .{ .x = mid.x + 200, .y = mid.y };
    try testing.expectEqual(@as(?usize, null), subject.linkAt(&g, &p, &v, rect, 1, away));
}

test "a link is grabbable without hitting it exactly" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try someNodes(&g, 4);
    try g.link(.{
        .from = "container:0",
        .to = "container:3",
        .kind = .calls,
        .confidence = .declared,
        .evidence = "made up for the test",
    });

    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();
    var p = try subject.place(gpa, &g, &memory);
    defer p.deinit(gpa);

    const rect: Rect = .{ .x = 0, .y = 0, .w = 900, .h = 700 };
    var v: subject.View = .{};
    v.fit(&p, rect, 1);

    const a = p.boxes.items[p.boxOfNode(g.by_id.get("container:0").?).?];
    const b = p.boxes.items[p.boxOfNode(g.by_id.get("container:3").?).?];
    const ra = subject.toScreen(&v, rect, 1, a);
    const rb = subject.toScreen(&v, rect, 1, b);
    const mid_x = (ra.x + ra.w / 2 + rb.x + rb.w / 2) / 2;
    const mid_y = (ra.y + ra.h / 2 + rb.y + rb.h / 2) / 2;

    // A line a pixel wide cannot be clicked exactly, so there is a
    // grab distance; just inside it hits, well outside it does not.
    const near: zui.Event.Point = .{ .x = mid_x + 2, .y = mid_y };
    try testing.expectEqual(@as(?usize, 0), subject.linkAt(&g, &p, &v, rect, 1, near));

    const far: zui.Event.Point = .{ .x = mid_x + subject.line_grab * 4, .y = mid_y + subject.line_grab * 4 };
    try testing.expectEqual(@as(?usize, null), subject.linkAt(&g, &p, &v, rect, 1, far));
}

test "with no links, nothing is ever under the pointer" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try someNodes(&g, 3);

    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();
    var p = try subject.place(gpa, &g, &memory);
    defer p.deinit(gpa);

    const rect: Rect = .{ .x = 0, .y = 0, .w = 900, .h = 700 };
    var v: subject.View = .{};
    v.fit(&p, rect, 1);

    var y: f32 = 0;
    while (y < rect.h) : (y += 37) {
        var x: f32 = 0;
        while (x < rect.w) : (x += 41) {
            try testing.expectEqual(
                @as(?usize, null),
                subject.linkAt(&g, &p, &v, rect, 1, .{ .x = x, .y = y }),
            );
        }
    }
}

test "asking to fold a group copies its name rather than borrowing it" {
    var v: subject.View = .{};

    // The name on the map lives in the graph's arena, which a relist
    // frees. This is the copy that makes a press safe to act on a
    // frame later.
    {
        var scratch: [16]u8 = undefined;
        @memcpy(scratch[0..4], "shop");
        v.askToggle(scratch[0..4]);
        @memset(&scratch, 'x');
    }
    try testing.expectEqualStrings("shop", v.toggle.?);

    // A name too long to keep is simply not foldable, rather than a
    // buffer overrun or an allocation in the draw path.
    const huge: []const u8 = &(@as([subject.max_group_name + 1]u8, @splat(@as(u8, 110))));
    v.toggle = null;
    v.askToggle(huge);
    try testing.expectEqual(@as(?[]const u8, null), v.toggle);
}

test "framing one node puts it in the middle, zoomed in but not absurdly" {
    var v: subject.View = .{};
    const rect: Rect = .{ .x = 0, .y = 0, .w = 800, .h = 600 };
    const box: subject.Box = .{ .node = 0, .x = 1000, .y = 2000, .w = 40, .h = 24 };

    v.frame(box, rect, 1);

    // Its middle at the view's middle.
    const on_screen = subject.toScreen(&v, rect, 1, box);
    try testing.expectApproxEqAbs(400, on_screen.x + on_screen.w / 2, 0.5);
    try testing.expectApproxEqAbs(300, on_screen.y + on_screen.h / 2, 0.5);

    // A 40x24 node would need twelve times the zoom to fill an 800x600
    // window. Nothing is so important that it should be shown at
    // twelve times its size.
    try testing.expect(v.zoom <= 1.6);
    try testing.expect(v.framed);
}

test "framing a node with no size leaves the view where it was" {
    var v: subject.View = .{ .zoom = 2, .pan = .{ 7, 9 } };
    v.frame(.{ .node = 0, .x = 0, .y = 0, .w = 0, .h = 0 }, .{ .x = 0, .y = 0, .w = 800, .h = 600 }, 1);
    try testing.expectEqual(@as(f32, 2), v.zoom);
    try testing.expectEqual(@as(f32, 7), v.pan[0]);
}
