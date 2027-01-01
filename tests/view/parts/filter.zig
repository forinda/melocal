// SPDX-License-Identifier: MIT

//! Narrowing the map and the table to what somebody is looking for.

const std = @import("std");
const testing = std.testing;
const melocal = @import("melocal");

const subject = melocal.view.filter;
const table_part = melocal.view.table;
const Graph = melocal.graph.Graph;
const model = melocal.graph.model;

const ms = 1_000_000;

fn add(g: *Graph, id: []const u8, kind: []const u8, name: []const u8, group: []const u8, status: model.Status) !void {
    try g.add(.{
        .id = id,
        .layout_key = id,
        .engine = .docker,
        .context = "local docker",
        .kind = kind,
        .name = name,
        .group = if (group.len == 0) null else group,
        .status = status,
        .reason = null,
        .labels = .{},
    });
}

/// A machine with a container running an image on a port, a stopped
/// one in another project, and some odds and ends.
fn aMachine(g: *Graph) !void {
    try add(g, "c1", "container", "shop-web-1", "shop", .ok);
    try add(g, "c2", "container", "shop-db-1", "shop", .failed);
    try add(g, "c3", "container", "blog-web-1", "blog", .stopped);
    try add(g, "i1", "image", "postgres:16", "", .ok);
    try add(g, "i2", "image", "nginx:alpine", "", .ok);
    try add(g, "v1", "volume", "shop_data", "", .ok);
    try add(g, "p1", "port", "8080/tcp", "", .ok);
    try g.link(.{ .from = "c2", .to = "i1", .kind = .uses, .confidence = .declared, .evidence = "image" });
    try g.link(.{ .from = "c1", .to = "i2", .kind = .uses, .confidence = .declared, .evidence = "image" });
    try g.link(.{ .from = "p1", .to = "c1", .kind = .exposes, .confidence = .declared, .evidence = "published" });
}

/// The names that a query leaves showing, sorted, so a test can say
/// what it expects without knowing the graph's order.
fn showing(gpa: std.mem.Allocator, g: *const Graph, text: []const u8) ![][]const u8 {
    const q = subject.parse(text);
    var mask = try subject.apply(gpa, g, &q, false);
    defer mask.deinit(gpa);

    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(gpa);
    for (g.nodes.items, 0..) |node, i| {
        if (node.id.len == 0) continue;
        if (mask.holds(i)) try out.append(gpa, node.name);
    }
    const slice = try out.toOwnedSlice(gpa);
    std.mem.sort([]const u8, slice, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    return slice;
}

fn expectShowing(gpa: std.mem.Allocator, g: *const Graph, text: []const u8, want: []const []const u8) !void {
    const got = try showing(gpa, g, text);
    defer gpa.free(got);
    testing.expectEqual(want.len, got.len) catch |err| {
        std.debug.print("query \"{s}\" showed:\n", .{text});
        for (got) |n| std.debug.print("  {s}\n", .{n});
        return err;
    };
    for (want, got) |a, b| try testing.expectEqualStrings(a, b);
}

test "a bare word looks in the name" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try aMachine(&g);

    try expectShowing(gpa, &g, "shop-db", &.{"shop-db-1"});
    // Case is not something anybody should have to get right.
    try expectShowing(gpa, &g, "SHOP-DB", &.{"shop-db-1"});
}

test "filtering by type, status and project" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try aMachine(&g);

    try expectShowing(gpa, &g, "kind:image", &.{ "nginx:alpine", "postgres:16" });
    // `type:` means the same thing, because half the people who type
    // one mean the other.
    try expectShowing(gpa, &g, "type:image", &.{ "nginx:alpine", "postgres:16" });
    try expectShowing(gpa, &g, "status:failed", &.{"shop-db-1"});
    try expectShowing(gpa, &g, "project:blog", &.{"blog-web-1"});
}

test "filtering by image finds the container as well as the image" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try aMachine(&g);

    // The container is what somebody is looking for when they type an
    // image name; the image node alone would be a useless answer.
    try expectShowing(gpa, &g, "image:postgres", &.{ "postgres:16", "shop-db-1" });
}

test "filtering by port finds the container it is published on" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try aMachine(&g);

    try expectShowing(gpa, &g, "port:8080", &.{ "8080/tcp", "shop-web-1" });
}

test "filtering by label, by key and by key=value" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();

    var labels: model.StringMap = .{};
    try labels.map.put(gpa, "com.example.team", "platform");
    defer labels.map.deinit(gpa);
    try g.add(.{
        .id = "c1",
        .layout_key = "c1",
        .engine = .docker,
        .context = "local docker",
        .kind = "container",
        .name = "labelled",
        .status = .ok,
        .labels = labels,
    });
    try add(&g, "c2", "container", "plain", "", .ok);

    try expectShowing(gpa, &g, "label:com.example.team", &.{"labelled"});
    try expectShowing(gpa, &g, "label:com.example.team=platform", &.{"labelled"});
    try expectShowing(gpa, &g, "label:com.example.team=other", &.{});
}

test "terms narrow, they do not widen" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try aMachine(&g);

    // Two words mean both, which is what every search box anybody has
    // used does. An OR here would make the second word useless.
    try expectShowing(gpa, &g, "kind:container project:shop", &.{ "shop-db-1", "shop-web-1" });
    try expectShowing(gpa, &g, "kind:container project:shop status:failed", &.{"shop-db-1"});
    try expectShowing(gpa, &g, "kind:container kind:image", &.{});
}

test "an empty query filters nothing, and says so" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try aMachine(&g);

    const q = subject.parse("   ");
    try testing.expect(q.empty());
    var mask = try subject.apply(gpa, &g, &q, false);
    defer mask.deinit(gpa);
    try testing.expect(!mask.filtering);
    try testing.expectEqual(g.liveNodes(), mask.shown);
    // Everything holds, including slots past the end, because nothing
    // is being filtered.
    for (0..g.nodes.items.len) |i| try testing.expect(mask.holds(i));

    var buf: [320]u8 = undefined;
    const said = subject.describe(&buf, &mask, &q);
    try testing.expect(std.mem.indexOf(u8, said, "No filter") != null);
}

test "what is hidden is said in words, not only by fading" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try aMachine(&g);

    const q = subject.parse("status:failed");
    var mask = try subject.apply(gpa, &g, &q, false);
    defer mask.deinit(gpa);

    // Fading is invisible to a screen reader. Without this sentence a
    // reader has no way of knowing the map is not showing everything.
    var buf: [320]u8 = undefined;
    const said = subject.describe(&buf, &mask, &q);
    try testing.expect(std.mem.indexOf(u8, said, "status:failed") != null);
    try testing.expect(std.mem.indexOf(u8, said, "1 of 7") != null);
}

test "a query that matches nothing says that, rather than looking empty" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try aMachine(&g);

    const q = subject.parse("kind:nothingatall");
    var mask = try subject.apply(gpa, &g, &q, false);
    defer mask.deinit(gpa);
    try testing.expectEqual(@as(usize, 0), mask.shown);

    var buf: [320]u8 = undefined;
    const said = subject.describe(&buf, &mask, &q);
    try testing.expect(std.mem.indexOf(u8, said, "matches nothing") != null);
}

test "an unknown prefix is a name to look for, not an error" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try aMachine(&g);

    // "postgres:16" is an image tag. A search box that rejected it, or
    // read "postgres" as a field and found none, would be wrong in the
    // most annoying way: silently.
    try expectShowing(gpa, &g, "postgres:16", &.{"postgres:16"});
}

test "a query longer than the box keeps is cut, not grown into" {
    const huge: [subject.max_query * 2]u8 = @splat('x');
    const q = subject.parse(&huge);
    try testing.expectEqual(subject.max_query, q.text().len);

    // And far more terms than anybody would type stops at the cap
    // rather than running off the end of the array.
    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(testing.allocator);
    for (0..subject.max_terms * 3) |_| try many.appendSlice(testing.allocator, "a ");
    const q2 = subject.parse(many.items);
    try testing.expect(q2.count <= subject.max_terms);
}

test "the mask is not worked out again for a query that has not changed" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    g.seq = 3;
    try aMachine(&g);

    const q = subject.parse("kind:container");
    var mask = try subject.apply(gpa, &g, &q, false);
    defer mask.deinit(gpa);

    try testing.expect(mask.current(&g, &q, false));
    const other = subject.parse("kind:image");
    try testing.expect(!mask.current(&g, &other, false));
    g.seq = 4;
    try testing.expect(!mask.current(&g, &q, false));
}

test "filtering 500 nodes fits inside a frame" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();

    for (0..500) |i| {
        var id: [32]u8 = undefined;
        var name: [48]u8 = undefined;
        try add(
            &g,
            try std.fmt.bufPrint(&id, "c{d}", .{i}),
            if (i % 3 == 0) "image" else "container",
            try std.fmt.bufPrint(&name, "svc-{d}", .{i}),
            if (i % 2 == 0) "shop" else "",
            if (i % 7 == 0) .failed else .ok,
        );
    }

    const q = subject.parse("kind:container project:shop status:failed");
    const started = std.Io.Clock.awake.now(testing.io).nanoseconds;
    var mask = try subject.apply(gpa, &g, &q, false);
    defer mask.deinit(gpa);
    const took = std.Io.Clock.awake.now(testing.io).nanoseconds - started;

    try testing.expect(mask.shown > 0);
    // A frame at 60 Hz is 16.6 ms and the filter is one small part of
    // it. Debug is far slower than anything shipped, so the budget
    // says which mode it is judging.
    const debug = @import("builtin").mode == .debug;
    const budget: u64 = if (debug) 20 * ms else 2 * ms;
    if (took > budget) {
        std.debug.print("filtering 500 nodes took {d:.2} ms ({s})\n", .{
            @as(f64, @floatFromInt(took)) / @as(f64, ms),
            if (debug) "debug" else "release",
        });
        return error.TooSlow;
    }
}

test "the table shows exactly what the map does not fade" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try aMachine(&g);

    // The two views present it differently on purpose: the table hides
    // a non-match where the map fades it. The set has to be the same
    // either way, or they are two answers to one question.
    const q = subject.parse("project:shop");
    var mask = try subject.apply(gpa, &g, &q, false);
    defer mask.deinit(gpa);

    var rows = try table_part.build(gpa, &g, null, &mask);
    defer rows.deinit(gpa);

    try testing.expectEqual(mask.shown, rows.items.items.len);
    for (rows.items.items) |row| try testing.expect(mask.holds(row.node));
}

test "the layout does not move while somebody types" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try aMachine(&g);

    var memory = melocal.view.layout.Memory.init(gpa);
    defer memory.deinit();
    var before = try melocal.view.layout.place(gpa, &g, &memory);
    defer before.deinit(gpa);

    // Typing a query must not move a single box. Laying out only what
    // matches would be the obvious thing to build and would throw away
    // the reader's place on every keystroke, which is the whole reason
    // a non-match fades instead of vanishing.
    const queries = [_][]const u8{ "s", "sh", "shop", "shop-db", "kind:image", "nothingatall" };
    for (queries) |text| {
        const q = subject.parse(text);
        var mask = try subject.apply(gpa, &g, &q, false);
        defer mask.deinit(gpa);

        var after = try melocal.view.layout.place(gpa, &g, &memory);
        defer after.deinit(gpa);
        try testing.expectEqual(before.boxes.items.len, after.boxes.items.len);
        for (before.boxes.items, after.boxes.items) |a, b| {
            try testing.expectEqual(a.node, b.node);
            try testing.expectEqual(a.x, b.x);
            try testing.expectEqual(a.y, b.y);
        }
    }
}
