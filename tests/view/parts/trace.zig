// SPDX-License-Identifier: MIT

//! What reaches a node, and what it reaches.

const std = @import("std");
const testing = std.testing;
const melocal = @import("melocal");

const subject = melocal.view.trace;
const filter_part = melocal.view.filter;
const Graph = melocal.graph.Graph;
const model = melocal.graph.model;

fn add(g: *Graph, id: []const u8, kind: []const u8, status: model.Status) !void {
    try g.add(.{
        .id = id,
        .layout_key = id,
        .engine = .docker,
        .context = "local docker",
        .kind = kind,
        .name = id,
        .group = null,
        .status = status,
        .reason = null,
        .labels = .{},
    });
}

fn link(g: *Graph, from: []const u8, to: []const u8) !void {
    try g.link(.{
        .from = from,
        .to = to,
        .kind = .mounts,
        .confidence = .declared,
        .evidence = "made up for the test",
    });
}

/// web -> api -> db -> data, with a lone node off to the side.
fn aChain(g: *Graph) !void {
    try add(g, "web", "container", .ok);
    try add(g, "api", "container", .ok);
    try add(g, "db", "container", .ok);
    try add(g, "data", "volume", .ok);
    try add(g, "lonely", "volume", .ok);
    try link(g, "web", "api");
    try link(g, "api", "db");
    try link(g, "db", "data");
}

fn sideOfName(g: *const Graph, r: *const subject.Reach, name: []const u8) subject.Side {
    return r.sideOf(g.by_id.get(name).?);
}

test "a trace separates what would break from what is needed" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try aChain(&g);

    var r = try subject.from(gpa, &g, g.by_id.get("db").?);
    defer r.deinit(gpa);

    // Deleting db breaks what points at it, and db needs what it
    // points at. Confusing the two is the one thing this view must
    // not do, because the question it answers is "what breaks if I
    // delete this?".
    try testing.expectEqual(subject.Side.origin, sideOfName(&g, &r, "db"));
    try testing.expectEqual(subject.Side.upstream, sideOfName(&g, &r, "api"));
    try testing.expectEqual(subject.Side.upstream, sideOfName(&g, &r, "web"));
    try testing.expectEqual(subject.Side.downstream, sideOfName(&g, &r, "data"));
    try testing.expectEqual(subject.Side.none, sideOfName(&g, &r, "lonely"));

    try testing.expectEqual(@as(usize, 2), r.up_count);
    try testing.expectEqual(@as(usize, 1), r.down_count);
}

test "a trace follows the whole chain, not only the first step" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try aChain(&g);

    var r = try subject.from(gpa, &g, g.by_id.get("data").?);
    defer r.deinit(gpa);

    // Everything upstream, two hops and three hops away included: the
    // web container does break if the volume goes, even though it
    // never touches it directly.
    try testing.expectEqual(@as(usize, 3), r.up_count);
    try testing.expectEqual(@as(usize, 0), r.down_count);
    try testing.expectEqual(subject.Side.upstream, sideOfName(&g, &r, "web"));
}

test "a cycle is walked once and does not hang" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try add(&g, "a", "container", .ok);
    try add(&g, "b", "container", .ok);
    try add(&g, "c", "container", .ok);
    try add(&g, "outside", "volume", .ok);
    try link(&g, "a", "b");
    try link(&g, "b", "c");
    try link(&g, "c", "a");

    var r = try subject.from(gpa, &g, g.by_id.get("a").?);
    defer r.deinit(gpa);

    // Both ways round the ring, so b and c are each reachable either
    // way. Saying "both" is more honest than picking one at random.
    try testing.expectEqual(subject.Side.origin, sideOfName(&g, &r, "a"));
    try testing.expectEqual(subject.Side.both, sideOfName(&g, &r, "b"));
    try testing.expectEqual(subject.Side.both, sideOfName(&g, &r, "c"));

    // And a cycle does not drag in the rest of the graph.
    try testing.expectEqual(subject.Side.none, sideOfName(&g, &r, "outside"));
}

test "a node in a cycle does not trace to itself" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try add(&g, "a", "container", .ok);
    try add(&g, "b", "container", .ok);
    try link(&g, "a", "b");
    try link(&g, "b", "a");

    var r = try subject.from(gpa, &g, g.by_id.get("a").?);
    defer r.deinit(gpa);

    // The origin is neither upstream nor downstream of itself. Without
    // this every node of a cycle reads as "both" including the one
    // somebody picked, which tells them nothing.
    try testing.expectEqual(subject.Side.origin, sideOfName(&g, &r, "a"));
    try testing.expectEqual(@as(usize, 1), r.up_count);
    try testing.expectEqual(@as(usize, 1), r.down_count);
}

test "a lone node traces to nothing rather than to everything" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try aChain(&g);

    var r = try subject.from(gpa, &g, g.by_id.get("lonely").?);
    defer r.deinit(gpa);
    try testing.expectEqual(@as(usize, 0), r.up_count);
    try testing.expectEqual(@as(usize, 0), r.down_count);
    try testing.expectEqual(subject.Side.none, sideOfName(&g, &r, "web"));
}

test "each side has a word, because a ring is nothing to a reader" {
    // Every side but `none` says something, and no two say the same.
    const sides = [_]subject.Side{ .origin, .upstream, .downstream, .both };
    for (sides, 0..) |a, i| {
        try testing.expect(subject.word(a).len > 0);
        for (sides[i + 1 ..]) |b| {
            try testing.expect(!std.mem.eql(u8, subject.word(a), subject.word(b)));
        }
    }
    try testing.expectEqualStrings("", subject.word(.none));
}

test "the trace says in words what it found" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try aChain(&g);

    var r = try subject.from(gpa, &g, g.by_id.get("db").?);
    defer r.deinit(gpa);

    var buf: [256]u8 = undefined;
    const said = subject.describe(&buf, &r, &g);
    try testing.expect(std.mem.indexOf(u8, said, "db") != null);
    try testing.expect(std.mem.indexOf(u8, said, "2 would break") != null);
    try testing.expect(std.mem.indexOf(u8, said, "1 it needs") != null);
}

test "problems only keeps the failures and what they are joined to" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try add(&g, "broken", "container", .failed);
    try add(&g, "its_volume", "volume", .ok);
    try add(&g, "fine", "container", .ok);
    try add(&g, "its_image", "image", .ok);
    try add(&g, "unrelated", "volume", .ok);
    try link(&g, "broken", "its_volume");
    try link(&g, "fine", "its_image");

    const q = filter_part.parse("");
    var mask = try filter_part.apply(gpa, &g, &q, true, null);
    defer mask.deinit(gpa);

    // The broken container arrives with the volume it cannot find
    // attached; a failure on its own is half the story.
    try testing.expect(mask.holds(g.by_id.get("broken").?));
    try testing.expect(mask.holds(g.by_id.get("its_volume").?));
    // And nothing else: the healthy container, its image and the
    // unrelated volume are what this view exists to get rid of.
    try testing.expect(!mask.holds(g.by_id.get("fine").?));
    try testing.expect(!mask.holds(g.by_id.get("its_image").?));
    try testing.expect(!mask.holds(g.by_id.get("unrelated").?));
    try testing.expectEqual(@as(usize, 2), mask.shown);
}

test "problems only is one hop, not the whole component" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try add(&g, "broken", "container", .failed);
    try add(&g, "next_to_it", "volume", .ok);
    try add(&g, "two_away", "container", .ok);
    try link(&g, "broken", "next_to_it");
    try link(&g, "two_away", "next_to_it");

    const q = filter_part.parse("");
    var mask = try filter_part.apply(gpa, &g, &q, true, null);
    defer mask.deinit(gpa);

    // Two hops out from a busy image is most of the machine, which is
    // the view this exists to replace.
    try testing.expect(mask.holds(g.by_id.get("next_to_it").?));
    try testing.expect(!mask.holds(g.by_id.get("two_away").?));
}

test "problems only on a healthy machine says so rather than looking broken" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try aChain(&g);

    const q = filter_part.parse("");
    var mask = try filter_part.apply(gpa, &g, &q, true, null);
    defer mask.deinit(gpa);
    try testing.expectEqual(@as(usize, 0), mask.shown);

    var buf: [320]u8 = undefined;
    const said = filter_part.describe(&buf, &mask, &q);
    try testing.expect(std.mem.indexOf(u8, said, "nothing is wrong") != null);
}

test "problems only and a typed filter narrow together" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try add(&g, "broken-container", "container", .failed);
    try add(&g, "broken-volume", "volume", .missing);
    try add(&g, "fine", "container", .ok);

    const q = filter_part.parse("kind:container");
    var mask = try filter_part.apply(gpa, &g, &q, true, null);
    defer mask.deinit(gpa);

    try testing.expect(mask.holds(g.by_id.get("broken-container").?));
    try testing.expect(!mask.holds(g.by_id.get("broken-volume").?));
    try testing.expect(!mask.holds(g.by_id.get("fine").?));

    var buf: [320]u8 = undefined;
    const said = filter_part.describe(&buf, &mask, &q);
    try testing.expect(std.mem.indexOf(u8, said, "Problems only") != null);
    try testing.expect(std.mem.indexOf(u8, said, "kind:container") != null);
}

test "tracing 500 nodes in a long chain stays inside a frame" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();

    var ids: std.ArrayList([]u8) = .empty;
    defer {
        for (ids.items) |id| gpa.free(id);
        ids.deinit(gpa);
    }
    for (0..500) |i| {
        const id = try std.fmt.allocPrint(gpa, "n{d}", .{i});
        try ids.append(gpa, id);
        try add(&g, id, "container", .ok);
        if (i > 0) try link(&g, ids.items[i - 1], id);
    }

    const ms = 1_000_000;
    const started = std.Io.Clock.awake.now(testing.io).nanoseconds;
    var r = try subject.from(gpa, &g, g.by_id.get("n250").?);
    defer r.deinit(gpa);
    const took = std.Io.Clock.awake.now(testing.io).nanoseconds - started;

    try testing.expectEqual(@as(usize, 250), r.up_count);
    try testing.expectEqual(@as(usize, 249), r.down_count);

    const debug = @import("builtin").mode == .debug;
    const budget: u64 = if (debug) 30 * ms else 3 * ms;
    if (took > budget) {
        std.debug.print("tracing a 500-long chain took {d:.2} ms ({s})\n", .{
            @as(f64, @floatFromInt(took)) / @as(f64, ms),
            if (debug) "debug" else "release",
        });
        return error.TooSlow;
    }
}
