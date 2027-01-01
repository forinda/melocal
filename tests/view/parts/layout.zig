// SPDX-License-Identifier: MIT

//! Laying the map out, and above all laying it out the same way twice.

const std = @import("std");
const testing = std.testing;
const melocal = @import("melocal");

const subject = melocal.view.layout;
const Graph = melocal.graph.Graph;

const ms = 1_000_000;

/// Adds a node. `group` empty means it belongs to no project.
fn add(g: *Graph, key: []const u8, kind: []const u8, group: []const u8, id: []const u8) !void {
    try g.add(.{
        .id = id,
        .layout_key = key,
        .engine = .docker,
        .context = "local docker",
        .kind = kind,
        .name = key,
        .group = if (group.len == 0) null else group,
        .status = .ok,
        .reason = "",
        .labels = .{},
    });
}

/// A machine: two Compose projects and some loose odds and ends.
fn aMachine(g: *Graph, extra: usize) !void {
    for (0..4) |i| {
        var k: [32]u8 = undefined;
        var id: [32]u8 = undefined;
        try add(g, try std.fmt.bufPrint(&k, "shop/svc{d}", .{i}), "container", "shop", try std.fmt.bufPrint(&id, "c-shop-{d}", .{i}));
    }
    for (0..3) |i| {
        var k: [32]u8 = undefined;
        var id: [32]u8 = undefined;
        try add(g, try std.fmt.bufPrint(&k, "blog/svc{d}", .{i}), "container", "blog", try std.fmt.bufPrint(&id, "c-blog-{d}", .{i}));
    }
    for (0..extra) |i| {
        var k: [32]u8 = undefined;
        var id: [32]u8 = undefined;
        try add(g, try std.fmt.bufPrint(&k, "vol/v{d}", .{i}), "volume", "", try std.fmt.bufPrint(&id, "v-{d}", .{i}));
    }
}

/// Where a key ended up, or null.
fn posOf(p: *const subject.Placement, g: *const Graph, key: []const u8) ?[2]f32 {
    for (p.boxes.items) |box| {
        if (std.mem.eql(u8, g.nodes.items[box.node].layout_key, key)) return .{ box.x, box.y };
    }
    return null;
}

test "the same graph laid out twice gives the same positions" {
    const gpa = testing.allocator;

    var first_pos: std.ArrayList([2]f32) = .empty;
    defer first_pos.deinit(gpa);

    // Two separate runs, each from a memory that knows nothing, because
    // "the same every time" has to hold on a cold start too: a map that
    // only agrees with itself while the process lives is not stable, it
    // is merely consistent.
    for (0..2) |run| {
        var g: Graph = .init(gpa);
        defer g.deinit();
        try aMachine(&g, 5);

        var memory: subject.Memory = .init(gpa);
        defer memory.deinit();
        var p = try subject.place(gpa, &g, &memory);
        defer p.deinit(gpa);

        if (run == 0) {
            for (p.boxes.items) |box| try first_pos.append(gpa, .{ box.x, box.y });
        } else {
            try testing.expectEqual(first_pos.items.len, p.boxes.items.len);
            for (p.boxes.items, first_pos.items) |box, was| {
                try testing.expectEqual(was[0], box.x);
                try testing.expectEqual(was[1], box.y);
            }
        }
    }
}

test "a node replaced by one with the same layout key does not move" {
    const gpa = testing.allocator;
    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();

    var before: [2]f32 = undefined;
    {
        var g: Graph = .init(gpa);
        defer g.deinit();
        try aMachine(&g, 5);
        var p = try subject.place(gpa, &g, &memory);
        defer p.deinit(gpa);
        before = posOf(&p, &g, "shop/svc2").?;
    }

    // The container is recreated: a new id, the same layout key. This is
    // the whole reason layout keys exist, so it is asserted directly
    // rather than inferred from the map looking similar.
    {
        var g: Graph = .init(gpa);
        defer g.deinit();
        for (0..4) |i| {
            var k: [32]u8 = undefined;
            var id: [32]u8 = undefined;
            try add(&g, try std.fmt.bufPrint(&k, "shop/svc{d}", .{i}), "container", "shop", try std.fmt.bufPrint(&id, "RECREATED-{d}", .{i}));
        }
        for (0..3) |i| {
            var k: [32]u8 = undefined;
            var id: [32]u8 = undefined;
            try add(&g, try std.fmt.bufPrint(&k, "blog/svc{d}", .{i}), "container", "blog", try std.fmt.bufPrint(&id, "c-blog-{d}", .{i}));
        }
        for (0..5) |i| {
            var k: [32]u8 = undefined;
            var id: [32]u8 = undefined;
            try add(&g, try std.fmt.bufPrint(&k, "vol/v{d}", .{i}), "volume", "", try std.fmt.bufPrint(&id, "v-{d}", .{i}));
        }

        var p = try subject.place(gpa, &g, &memory);
        defer p.deinit(gpa);
        const after = posOf(&p, &g, "shop/svc2").?;
        try testing.expectEqual(before[0], after[0]);
        try testing.expectEqual(before[1], after[1]);
    }
}

test "adding one node leaves the arrangement inside every group untouched" {
    const gpa = testing.allocator;
    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();

    var keys: std.ArrayList([]const u8) = .empty;
    defer {
        for (keys.items) |k| gpa.free(k);
        keys.deinit(gpa);
    }
    // Each node's offset from the corner of its own group, which is
    // what "kept still" has to mean here. A group that gains a node
    // gets taller, and the groups stacked below it move down by that
    // much; what must never happen is the nodes being rearranged.
    var was: std.ArrayList([2]f32) = .empty;
    defer was.deinit(gpa);

    {
        var g: Graph = .init(gpa);
        defer g.deinit();
        try aMachine(&g, 20);
        var p = try subject.place(gpa, &g, &memory);
        defer p.deinit(gpa);
        for (p.boxes.items) |box| {
            try keys.append(gpa, try gpa.dupe(u8, g.nodes.items[box.node].layout_key));
            try was.append(gpa, relative(&p, &g, box));
        }
    }

    {
        var g: Graph = .init(gpa);
        defer g.deinit();
        try aMachine(&g, 20);
        try add(&g, "shop/brand-new", "container", "shop", "c-new");

        var p = try subject.place(gpa, &g, &memory);
        defer p.deinit(gpa);

        for (keys.items, was.items) |key, old| {
            const box = boxFor(&p, &g, key) orelse return error.NodeVanished;
            const now = relative(&p, &g, box);
            try testing.expectEqual(old[0], now[0]);
            try testing.expectEqual(old[1], now[1]);
        }

        const fresh = boxFor(&p, &g, "shop/brand-new") orelse return error.NotPlaced;
        // And it went somewhere of its own rather than on top of
        // anything.
        for (p.boxes.items) |other| {
            if (other.x == fresh.x and other.y == fresh.y) {
                try testing.expectEqualStrings("shop/brand-new", g.nodes.items[other.node].layout_key);
            }
        }
    }
}

test "adding a node to one project does not move the nodes of another" {
    const gpa = testing.allocator;
    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();

    // "blog" sorts before "shop", so it is laid out above it: a project
    // growing must not disturb what is already on the map above it.
    var before: [2]f32 = undefined;
    {
        var g: Graph = .init(gpa);
        defer g.deinit();
        try aMachine(&g, 8);
        var p = try subject.place(gpa, &g, &memory);
        defer p.deinit(gpa);
        before = posOf(&p, &g, "blog/svc1").?;
    }
    {
        var g: Graph = .init(gpa);
        defer g.deinit();
        try aMachine(&g, 8);
        try add(&g, "shop/brand-new", "container", "shop", "c-new");
        var p = try subject.place(gpa, &g, &memory);
        defer p.deinit(gpa);
        const after = posOf(&p, &g, "blog/svc1").?;
        try testing.expectEqual(before[0], after[0]);
        try testing.expectEqual(before[1], after[1]);
    }
}

test "a group only ever translates: its nodes keep their arrangement" {
    const gpa = testing.allocator;
    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();

    var pairs: std.ArrayList([2]f32) = .empty;
    defer pairs.deinit(gpa);

    {
        var g: Graph = .init(gpa);
        defer g.deinit();
        try aMachine(&g, 4);
        var p = try subject.place(gpa, &g, &memory);
        defer p.deinit(gpa);
        for (p.boxes.items) |box| try pairs.append(gpa, relative(&p, &g, box));
    }
    {
        var g: Graph = .init(gpa);
        defer g.deinit();
        try aMachine(&g, 4);
        try add(&g, "shop/another", "container", "shop", "c-another");
        try add(&g, "blog/another", "container", "blog", "c-another-b");
        var p = try subject.place(gpa, &g, &memory);
        defer p.deinit(gpa);

        // Every offset that existed before still exists: two projects
        // both grew, and still nothing inside either was rearranged.
        for (pairs.items) |old| {
            var found = false;
            for (p.boxes.items) |box| {
                const now = relative(&p, &g, box);
                if (now[0] == old[0] and now[1] == old[1]) found = true;
            }
            try testing.expect(found);
        }
    }
}

/// A box's offset from the corner of the group it is drawn in, or from
/// the map's corner when it belongs to no group.
fn relative(p: *const subject.Placement, g: *const Graph, box: subject.Box) [2]f32 {
    const area = g.nodes.items[box.node].group orelse {
        const loose = p.loose.?;
        return .{ box.x - loose.x, box.y - loose.y };
    };
    for (p.groups.items) |group| {
        if (std.mem.eql(u8, group.name, area)) return .{ box.x - group.x, box.y - group.y };
    }
    return .{ box.x, box.y };
}

fn boxFor(p: *const subject.Placement, g: *const Graph, key: []const u8) ?subject.Box {
    for (p.boxes.items) |box| {
        if (std.mem.eql(u8, g.nodes.items[box.node].layout_key, key)) return box;
    }
    return null;
}

test "removing one node leaves the arrangement inside every group untouched" {
    const gpa = testing.allocator;
    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();

    var was: std.ArrayList([2]f32) = .empty;
    defer was.deinit(gpa);
    var keys: std.ArrayList([]const u8) = .empty;
    defer {
        for (keys.items) |k| gpa.free(k);
        keys.deinit(gpa);
    }

    {
        var g: Graph = .init(gpa);
        defer g.deinit();
        try aMachine(&g, 10);
        var p = try subject.place(gpa, &g, &memory);
        defer p.deinit(gpa);
        for (p.boxes.items) |box| {
            const key = g.nodes.items[box.node].layout_key;
            if (std.mem.eql(u8, key, "shop/svc1")) continue;
            try keys.append(gpa, try gpa.dupe(u8, key));
            try was.append(gpa, .{ box.x, box.y });
        }
    }

    {
        var g: Graph = .init(gpa);
        defer g.deinit();
        try aMachine(&g, 10);
        g.remove("c-shop-1");

        var p = try subject.place(gpa, &g, &memory);
        defer p.deinit(gpa);
        for (keys.items, was.items) |key, old| {
            const now = posOf(&p, &g, key) orelse return error.NodeVanished;
            // Nothing moves at all here: a group never shrinks, so
            // removing a node leaves even the absolute positions alone.
            try testing.expectEqual(old[0], now[0]);
            try testing.expectEqual(old[1], now[1]);
        }
    }
}

test "a container that comes back goes back where it was" {
    const gpa = testing.allocator;
    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();

    var before: [2]f32 = undefined;
    {
        var g: Graph = .init(gpa);
        defer g.deinit();
        try aMachine(&g, 6);
        var p = try subject.place(gpa, &g, &memory);
        defer p.deinit(gpa);
        before = posOf(&p, &g, "shop/svc1").?;
    }
    // Gone.
    {
        var g: Graph = .init(gpa);
        defer g.deinit();
        try aMachine(&g, 6);
        g.remove("c-shop-1");
        var p = try subject.place(gpa, &g, &memory);
        defer p.deinit(gpa);
        try testing.expectEqual(@as(?[2]f32, null), posOf(&p, &g, "shop/svc1"));
    }
    // And back: its slot was freed for a newcomer but never given away,
    // so restarting a container does not move it.
    {
        var g: Graph = .init(gpa);
        defer g.deinit();
        try aMachine(&g, 6);
        var p = try subject.place(gpa, &g, &memory);
        defer p.deinit(gpa);
        const after = posOf(&p, &g, "shop/svc1").?;
        try testing.expectEqual(before[0], after[0]);
        try testing.expectEqual(before[1], after[1]);
    }
}

test "each project is a box, and its nodes are inside it" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try aMachine(&g, 4);

    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();
    var p = try subject.place(gpa, &g, &memory);
    defer p.deinit(gpa);

    try testing.expectEqual(@as(usize, 2), p.groups.items.len);

    for (p.groups.items) |group| {
        var inside: usize = 0;
        for (p.boxes.items) |box| {
            const node = g.nodes.items[box.node];
            const area = node.group orelse continue;
            if (!std.mem.eql(u8, area, group.name)) continue;
            inside += 1;
            // Drawn within the box that says it belongs to the project.
            try testing.expect(box.x >= group.x);
            try testing.expect(box.y >= group.y);
            try testing.expect(box.x + box.w <= group.x + group.w);
            try testing.expect(box.y + box.h <= group.y + group.h);
        }
        try testing.expect(inside > 0);
    }

    // The groups do not sit on top of one another.
    for (p.groups.items, 0..) |a, i| {
        for (p.groups.items[i + 1 ..]) |b| {
            const apart = a.y + a.h <= b.y or b.y + b.h <= a.y or
                a.x + a.w <= b.x or b.x + b.w <= a.x;
            try testing.expect(apart);
        }
    }
}

test "loose nodes get no box drawn round them" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    // Volumes belonging to no project. A box round them would say they
    // belonged together, which is a claim about the machine that is not
    // true.
    for (0..5) |i| {
        var k: [32]u8 = undefined;
        var id: [32]u8 = undefined;
        try add(&g, try std.fmt.bufPrint(&k, "vol/v{d}", .{i}), "volume", "", try std.fmt.bufPrint(&id, "v-{d}", .{i}));
    }

    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();
    var p = try subject.place(gpa, &g, &memory);
    defer p.deinit(gpa);

    try testing.expectEqual(@as(usize, 0), p.groups.items.len);
    try testing.expectEqual(@as(usize, 5), p.boxes.items.len);
}

test "a port is left of the container, which is left of its image" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try add(&g, "p/8080", "port", "shop", "port:8080");
    try add(&g, "shop/web", "container", "shop", "c-web");
    try add(&g, "n/front", "network", "shop", "net:front");
    try add(&g, "i/nginx", "image", "shop", "img:nginx");

    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();
    var p = try subject.place(gpa, &g, &memory);
    defer p.deinit(gpa);

    // Reading left to right from the outside world inward is the one
    // thing the column order is for.
    const port = posOf(&p, &g, "p/8080").?;
    const web = posOf(&p, &g, "shop/web").?;
    const net = posOf(&p, &g, "n/front").?;
    const img = posOf(&p, &g, "i/nginx").?;
    try testing.expect(port[0] < web[0]);
    try testing.expect(web[0] < net[0]);
    try testing.expect(net[0] < img[0]);
}

test "a cycle lays out without hanging" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    for (0..3) |i| {
        var k: [32]u8 = undefined;
        var id: [32]u8 = undefined;
        try add(&g, try std.fmt.bufPrint(&k, "ring/{d}", .{i}), "container", "ring", try std.fmt.bufPrint(&id, "c{d}", .{i}));
    }
    // a calls b calls c calls a. A layout that walked the edges looking
    // for a depth would go round for ever here; this one reads the kind
    // and never follows an edge at all, which is the dull version the
    // issue asked for and is why this test is cheap.
    for ([_][2][]const u8{ .{ "c0", "c1" }, .{ "c1", "c2" }, .{ "c2", "c0" } }) |pair| {
        try g.link(.{
            .from = pair[0],
            .to = pair[1],
            .kind = .calls,
            .confidence = .inferred,
            .evidence = "made up for the test",
        });
    }

    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();
    var p = try subject.place(gpa, &g, &memory);
    defer p.deinit(gpa);
    try testing.expectEqual(@as(usize, 3), p.boxes.items.len);
}

test "a node with no edges at all is still placed" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try add(&g, "alone", "container", "", "only");

    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();
    var p = try subject.place(gpa, &g, &memory);
    defer p.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), p.boxes.items.len);
    try testing.expect(p.bounds.w > 0);
    try testing.expect(p.bounds.h > 0);
}

test "an empty graph lays out to nothing, without dividing by zero" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();

    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();
    var p = try subject.place(gpa, &g, &memory);
    defer p.deinit(gpa);
    try testing.expectEqual(@as(usize, 0), p.boxes.items.len);
    try testing.expectEqual(@as(usize, 0), p.groups.items.len);
    try testing.expectEqual(@as(?usize, null), p.hit(0, 0));
}

test "five hundred nodes lay out inside a frame" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();

    // A machine far past anything real: 500 nodes across 20 projects.
    for (0..500) |i| {
        var k: [48]u8 = undefined;
        var id: [48]u8 = undefined;
        var group: [16]u8 = undefined;
        const kind = switch (i % 4) {
            0 => "container",
            1 => "volume",
            2 => "network",
            else => "image",
        };
        try add(
            &g,
            try std.fmt.bufPrint(&k, "proj{d}/thing{d}", .{ i % 20, i }),
            kind,
            try std.fmt.bufPrint(&group, "proj{d}", .{i % 20}),
            try std.fmt.bufPrint(&id, "n-{d}", .{i}),
        );
    }

    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();

    const started = std.Io.Clock.awake.now(testing.io).nanoseconds;
    var p = try subject.place(gpa, &g, &memory);
    defer p.deinit(gpa);
    const cold_ns: u64 = @intCast(std.Io.Clock.awake.now(testing.io).nanoseconds - started);

    try testing.expectEqual(@as(usize, 500), p.boxes.items.len);

    // Again, with everything remembered: this is the one that happens in
    // practice, since a relist is mostly the same machine as last time.
    const warm_started = std.Io.Clock.awake.now(testing.io).nanoseconds;
    var p2 = try subject.place(gpa, &g, &memory);
    defer p2.deinit(gpa);
    const warm_ns: u64 = @intCast(std.Io.Clock.awake.now(testing.io).nanoseconds - warm_started);

    // One frame at 60Hz is 16.6 ms, and the frame has to draw as well,
    // so laying out has to fit inside one with room to spare.
    //
    // Measured in the mode that ships. A Debug build runs this through
    // the testing allocator's safety checks, which cost more than the
    // algorithm does and would make a tight budget here a test of the
    // allocator rather than of the layout.
    const release = @import("builtin").mode != .debug;
    const budget: u64 = if (release) 4 * ms else 60 * ms;
    std.debug.print("\n    [#22] 500 nodes, {s}: cold {d:.2} ms, warm {d:.2} ms (budget {d} ms)\n", .{
        @tagName(@import("builtin").mode),
        @as(f64, @floatFromInt(cold_ns)) / 1e6,
        @as(f64, @floatFromInt(warm_ns)) / 1e6,
        budget / ms,
    });
    try testing.expect(cold_ns < budget);
    try testing.expect(warm_ns < budget);
}

// ---------------------------------------------------------------------
// Folding: collapsed groups and too many replicas (#23).

/// Marks `names` collapsed, for `placeSome`.
fn folded(gpa: std.mem.Allocator, set: *std.StringHashMapUnmanaged(void), names: []const []const u8) !void {
    for (names) |n| try set.put(gpa, n, {});
}

test "a collapsed project is one node standing for all of it" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try aMachine(&g, 5);

    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();

    var set: std.StringHashMapUnmanaged(void) = .empty;
    defer set.deinit(gpa);
    try folded(gpa, &set, &.{"shop"});

    var p = try subject.placeSome(gpa, &g, &memory, .{ .names = &set }, .project);
    defer p.deinit(gpa);

    // Four shop containers become one box that says so; blog's three
    // are untouched.
    var shop_boxes: usize = 0;
    var stands_for: usize = 0;
    for (p.boxes.items) |box| {
        const area = g.nodes.items[box.node].group orelse continue;
        if (!std.mem.eql(u8, area, "shop")) continue;
        shop_boxes += 1;
        stands_for = box.stands_for;
        try testing.expectEqualStrings("shop", box.group.?);
    }
    try testing.expectEqual(@as(usize, 1), shop_boxes);
    try testing.expectEqual(@as(usize, 4), stands_for);

    // And every folded node still points at the box standing for it,
    // so a link to one of them has somewhere to land.
    for (g.nodes.items, 0..) |node, i| {
        const area = node.group orelse continue;
        if (!std.mem.eql(u8, area, "shop")) continue;
        const box = p.boxOfNode(i) orelse return error.NoBox;
        try testing.expectEqualStrings("shop", p.boxes.items[box].group.?);
    }
}

test "collapsing a project and opening it again moves nothing" {
    const gpa = testing.allocator;
    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();

    var set: std.StringHashMapUnmanaged(void) = .empty;
    defer set.deinit(gpa);

    var was: std.ArrayList([2]f32) = .empty;
    defer was.deinit(gpa);
    var keys: std.ArrayList([]const u8) = .empty;
    defer {
        for (keys.items) |k| gpa.free(k);
        keys.deinit(gpa);
    }

    var g: Graph = .init(gpa);
    defer g.deinit();
    try aMachine(&g, 9);

    {
        var p = try subject.placeSome(gpa, &g, &memory, .{ .names = &set }, .project);
        defer p.deinit(gpa);
        for (p.boxes.items) |box| {
            try keys.append(gpa, try gpa.dupe(u8, g.nodes.items[box.node].layout_key));
            try was.append(gpa, .{ box.x, box.y });
        }
    }

    // Folded...
    try folded(gpa, &set, &.{"shop"});
    {
        var p = try subject.placeSome(gpa, &g, &memory, .{ .names = &set }, .project);
        defer p.deinit(gpa);
        // Everything outside the folded project is exactly where it
        // was: a collapsed group keeps the room it had, which is what
        // makes this free of any jump.
        for (keys.items, was.items) |key, old| {
            const box = boxFor(&p, &g, key) orelse continue;
            if (box.group != null) continue;
            try testing.expectEqual(old[0], box.x);
            try testing.expectEqual(old[1], box.y);
        }
    }

    // ...and open again, back to exactly the first layout.
    _ = set.remove("shop");
    {
        var p = try subject.placeSome(gpa, &g, &memory, .{ .names = &set }, .project);
        defer p.deinit(gpa);
        try testing.expectEqual(keys.items.len, p.boxes.items.len);
        for (keys.items, was.items) |key, old| {
            const box = boxFor(&p, &g, key) orelse return error.NodeVanished;
            try testing.expectEqual(old[0], box.x);
            try testing.expectEqual(old[1], box.y);
        }
    }
}

test "more than five replicas become one node with a count" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();

    // Seven containers of one service: same layout key, different ids,
    // which is exactly what a scaled Compose service looks like.
    for (0..7) |i| {
        var id: [32]u8 = undefined;
        try add(&g, "shop/web", "container", "shop", try std.fmt.bufPrint(&id, "c-web-{d}", .{i}));
    }
    // And one of something else, to be sure only the replicas fold.
    try add(&g, "shop/db", "container", "shop", "c-db");

    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();
    var p = try subject.place(gpa, &g, &memory);
    defer p.deinit(gpa);

    try testing.expectEqual(@as(usize, 2), p.boxes.items.len);
    for (p.boxes.items) |box| {
        const key = g.nodes.items[box.node].layout_key;
        if (std.mem.eql(u8, key, "shop/web")) {
            try testing.expectEqual(@as(usize, 7), box.stands_for);
        } else {
            try testing.expectEqual(@as(usize, 1), box.stands_for);
        }
    }
}

test "five replicas are all drawn, because five is worth seeing" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    for (0..subject.replicas_shown) |i| {
        var id: [32]u8 = undefined;
        try add(&g, "shop/web", "container", "shop", try std.fmt.bufPrint(&id, "c-web-{d}", .{i}));
    }

    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();
    var p = try subject.place(gpa, &g, &memory);
    defer p.deinit(gpa);

    // The boundary, asserted on purpose: the rule is more than five,
    // not five or more.
    try testing.expectEqual(subject.replicas_shown, p.boxes.items.len);
    for (p.boxes.items) |box| try testing.expectEqual(@as(usize, 1), box.stands_for);
}

test "every node points at a box, folded or not" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    for (0..9) |i| {
        var id: [32]u8 = undefined;
        try add(&g, "shop/web", "container", "shop", try std.fmt.bufPrint(&id, "c-web-{d}", .{i}));
    }
    try aMachine(&g, 3);

    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();
    var set: std.StringHashMapUnmanaged(void) = .empty;
    defer set.deinit(gpa);
    try folded(gpa, &set, &.{"blog"});

    var p = try subject.placeSome(gpa, &g, &memory, .{ .names = &set }, .project);
    defer p.deinit(gpa);

    // Nothing is left without a box: an edge ending on a node that
    // points nowhere is an edge that silently disappears.
    for (g.nodes.items, 0..) |node, i| {
        if (node.id.len == 0) continue;
        const box = p.boxOfNode(i) orelse {
            std.debug.print("\n{s} points at no box\n", .{node.layout_key});
            return error.Unplaced;
        };
        try testing.expect(box < p.boxes.items.len);
    }
}

// ---------------------------------------------------------------------
// Grouping by something other than the Compose project (#30).

/// Adds a node with a context and a label, for the groupings that are
/// not the Compose project.
fn addRich(g: *Graph, key: []const u8, kind: []const u8, group: []const u8, context: []const u8, labels: ?melocal.graph.model.StringMap, id: []const u8) !void {
    try g.add(.{
        .id = id,
        .layout_key = key,
        .engine = .docker,
        .context = context,
        .kind = kind,
        .name = key,
        .group = if (group.len == 0) null else group,
        .status = .ok,
        .reason = "",
        .labels = labels,
    });
}

/// The areas a placement ended up with, sorted.
fn areasOf(gpa: std.mem.Allocator, p: *const subject.Placement) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(gpa);
    for (p.groups.items) |group| try out.append(gpa, group.name);
    const slice = try out.toOwnedSlice(gpa);
    std.mem.sort([]const u8, slice, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    return slice;
}

test "grouping by project, by context and by nothing each give different areas" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try addRich(&g, "a", "container", "shop", "local docker", null, "a");
    try addRich(&g, "b", "container", "shop", "local docker", null, "b");
    try addRich(&g, "c", "container", "blog", "remote docker", null, "c");
    try addRich(&g, "d", "volume", "", "remote docker", null, "d");

    {
        var memory: subject.Memory = .init(gpa);
        defer memory.deinit();
        var p = try subject.placeSome(gpa, &g, &memory, .none, .project);
        defer p.deinit(gpa);
        const areas = try areasOf(gpa, &p);
        defer gpa.free(areas);
        try testing.expectEqual(@as(usize, 2), areas.len);
        try testing.expectEqualStrings("blog", areas[0]);
        try testing.expectEqualStrings("shop", areas[1]);
    }
    {
        var memory: subject.Memory = .init(gpa);
        defer memory.deinit();
        var p = try subject.placeSome(gpa, &g, &memory, .none, .context);
        defer p.deinit(gpa);
        const areas = try areasOf(gpa, &p);
        defer gpa.free(areas);
        try testing.expectEqual(@as(usize, 2), areas.len);
        try testing.expectEqualStrings("local docker", areas[0]);
        try testing.expectEqualStrings("remote docker", areas[1]);
    }
    {
        // Grouped by nothing, there are no boxes at all and everything
        // is loose: an area per node would be noise, not grouping.
        var memory: subject.Memory = .init(gpa);
        defer memory.deinit();
        var p = try subject.placeSome(gpa, &g, &memory, .none, .none);
        defer p.deinit(gpa);
        try testing.expectEqual(@as(usize, 0), p.groups.items.len);
        try testing.expect(p.loose != null);
    }
}

test "grouping by a label puts the ones sharing a value together" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();

    var platform: melocal.graph.model.StringMap = .{};
    defer platform.map.deinit(gpa);
    try platform.map.put(gpa, "team", "platform");
    var web: melocal.graph.model.StringMap = .{};
    defer web.map.deinit(gpa);
    try web.map.put(gpa, "team", "web");

    try addRich(&g, "a", "container", "shop", "local docker", platform, "a");
    try addRich(&g, "b", "container", "blog", "local docker", platform, "b");
    try addRich(&g, "c", "container", "shop", "local docker", web, "c");
    // No such label: loose, not in an area called "".
    try addRich(&g, "d", "container", "shop", "local docker", null, "d");

    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();
    var p = try subject.placeSome(gpa, &g, &memory, .none, .{ .label = "team" });
    defer p.deinit(gpa);

    const areas = try areasOf(gpa, &p);
    defer gpa.free(areas);
    try testing.expectEqual(@as(usize, 2), areas.len);
    try testing.expectEqualStrings("platform", areas[0]);
    try testing.expectEqualStrings("web", areas[1]);

    // Grouping cuts across projects: the two platform containers are
    // in different Compose projects and are drawn together anyway,
    // which is the whole reason to group by a label.
    const a = p.boxes.items[p.boxOfNode(g.by_id.get("a").?).?];
    const b = p.boxes.items[p.boxOfNode(g.by_id.get("b").?).?];
    try testing.expect(a.group == null and b.group == null);
    try testing.expectEqualStrings("platform", areaNameAt(&p, a));
    try testing.expectEqualStrings("platform", areaNameAt(&p, b));
}

/// Which area's box a placed box sits inside.
fn areaNameAt(p: *const subject.Placement, box: subject.Box) []const u8 {
    for (p.groups.items) |group| {
        if (box.x >= group.x and box.y >= group.y and
            box.x + box.w <= group.x + group.w and
            box.y + box.h <= group.y + group.h) return group.name;
    }
    return "";
}

test "a node with no value for the grouping is loose rather than in an empty area" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try addRich(&g, "a", "container", "shop", "local docker", null, "a");
    try addRich(&g, "b", "volume", "", "local docker", null, "b");

    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();
    var p = try subject.placeSome(gpa, &g, &memory, .none, .project);
    defer p.deinit(gpa);

    // An area called "" would be drawn as a box with no name on it,
    // which reads as a project somebody forgot to name.
    for (p.groups.items) |group| try testing.expect(group.name.len > 0);
    try testing.expect(p.loose != null);
}

test "every node is placed exactly once whatever it is grouped by" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try aMachine(&g, 6);

    const groupings = [_]subject.By{ .project, .context, .none, .{ .label = "team" } };
    for (groupings) |by| {
        var memory: subject.Memory = .init(gpa);
        defer memory.deinit();
        var p = try subject.placeSome(gpa, &g, &memory, .none, by);
        defer p.deinit(gpa);

        var seen: std.AutoHashMapUnmanaged(usize, void) = .empty;
        defer seen.deinit(gpa);
        for (p.boxes.items) |box| {
            try testing.expect(!seen.contains(box.node));
            try seen.put(gpa, box.node, {});
        }
        try testing.expectEqual(g.liveNodes(), p.boxes.items.len);
    }
}

test "a grouping says what it is in a word, and no two say the same" {
    const all = [_]subject.By{ .project, .context, .none, .{ .label = "team" } };
    for (all, 0..) |a, i| {
        try testing.expect(subject.By.word(a).len > 0);
        for (all[i + 1 ..]) |b| {
            try testing.expect(!std.mem.eql(u8, subject.By.word(a), subject.By.word(b)));
        }
    }
    // Two labels on different keys are not the same grouping.
    try testing.expect(!subject.By.eql(.{ .label = "team" }, .{ .label = "tier" }));
    try testing.expect(subject.By.eql(.{ .label = "team" }, .{ .label = "team" }));
    try testing.expect(!subject.By.eql(.project, .context));
}

// ---------------------------------------------------------------------
// Nodes moved by hand (#22 follow-up).

test "a node stays where it was dragged, across a relist" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try add(&g, "container/c1", "container", "shop", "c1");
    try add(&g, "container/c2", "container", "shop", "c2");

    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();

    var before = try subject.place(gpa, &g, &memory);
    defer before.deinit(gpa);
    const box = before.boxOfNode(g.by_id.get("c1").?).?;
    const was_x = before.boxes.items[box].x;
    const was_y = before.boxes.items[box].y;

    const key = g.nodes.items[g.by_id.get("c1").?].layout_key;
    _ = try memory.nudge(key, .{ 120, -40 });

    var after = try subject.place(gpa, &g, &memory);
    defer after.deinit(gpa);
    const moved = after.boxOfNode(g.by_id.get("c1").?).?;
    try testing.expectEqual(was_x + 120, after.boxes.items[moved].x);
    try testing.expectEqual(was_y - 40, after.boxes.items[moved].y);

    // And nothing else moved with it.
    const other_before = before.boxes.items[before.boxOfNode(g.by_id.get("c2").?).?];
    const other_after = after.boxes.items[after.boxOfNode(g.by_id.get("c2").?).?];
    try testing.expectEqual(other_before.x, other_after.x);
    try testing.expectEqual(other_before.y, other_after.y);
}

test "dragging twice carries on from the first drag" {
    const gpa = testing.allocator;
    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();

    // A drag arrives as a delta, so the second has to add to the first
    // rather than replace it; otherwise a node jumps back to its slot
    // every time somebody picks it up again.
    try testing.expectEqual([2]f32{ 10, 5 }, try memory.nudge("k", .{ 10, 5 }));
    try testing.expectEqual([2]f32{ 16, 20 }, try memory.nudge("k", .{ 6, 15 }));
    try testing.expectEqual(@as(?[2]f32, .{ 16, 20 }), memory.moved.get("k"));
}

test "a node put back goes back to its slot" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try add(&g, "container/c1", "container", "shop", "c1");

    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();
    var before = try subject.place(gpa, &g, &memory);
    defer before.deinit(gpa);
    const was = before.boxes.items[0];

    const key = g.nodes.items[0].layout_key;
    _ = try memory.nudge(key, .{ 300, 300 });
    memory.unnudge(key);
    // Putting back something that was never moved is not an error.
    memory.unnudge("never moved");

    var after = try subject.place(gpa, &g, &memory);
    defer after.deinit(gpa);
    try testing.expectEqual(was.x, after.boxes.items[0].x);
    try testing.expectEqual(was.y, after.boxes.items[0].y);
}

test "a dragged node is still what the pointer finds there" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try add(&g, "container/c1", "container", "shop", "c1");

    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();
    // The grid index is built from where the boxes ended up, so a box
    // moved a long way has to still be hit where it is drawn. This is
    // the thing that would silently break if the offset were applied
    // at paint instead of at placement.
    _ = try memory.nudge(g.nodes.items[0].layout_key, .{ 777, 555 });

    var p = try subject.place(gpa, &g, &memory);
    defer p.deinit(gpa);
    const box = p.boxes.items[0];
    try testing.expectEqual(@as(?usize, 0), p.hit(box.x + box.w / 2, box.y + box.h / 2));
    try testing.expectEqual(@as(?usize, null), p.hit(box.x - 200, box.y));
}

test "a filtered map is laid out over only what it shows" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    for (0..12) |i| {
        var id: [16]u8 = undefined;
        var key: [32]u8 = undefined;
        const n = try std.fmt.bufPrint(&id, "c{d}", .{i});
        const k = try std.fmt.bufPrint(&key, "container/c{d}", .{i});
        try add(&g, k, "container", "shop", n);
    }

    var memory: subject.Memory = .init(gpa);
    defer memory.deinit();
    var all = try subject.place(gpa, &g, &memory);
    defer all.deinit(gpa);

    // Two of the twelve. Laid out from the whole machine's memory
    // they would keep the places they had in a crowd, which is what
    // made a focused map a pair of smudges far apart.
    const Only = struct {
        fn two(_: *const anyopaque, i: usize) bool {
            return i == 0 or i == 11;
        }
    };
    var packed_memory: subject.Memory = .init(gpa);
    defer packed_memory.deinit();
    var few = try subject.placeShown(gpa, &g, &packed_memory, .none, .project, .{
        .holds = Only.two,
        .ctx = &g,
    });
    defer few.deinit(gpa);

    try testing.expectEqual(@as(usize, 12), all.boxes.items.len);
    try testing.expectEqual(@as(usize, 2), few.boxes.items.len);
    // And they are beside each other, not eleven rows apart.
    try testing.expect(few.bounds.h < all.bounds.h);
    // Less than half the height of the crowd they came out of: the
    // exact number is the group padding's business, the point is
    // that two nodes take the room of two nodes.
    try testing.expect(few.bounds.h < all.bounds.h / 2);
}
