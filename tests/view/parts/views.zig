// SPDX-License-Identifier: MIT

//! Saving a screen and getting it back.

const std = @import("std");
const testing = std.testing;
const melocal = @import("melocal");

const subject = melocal.view.views;
const settings = melocal.store.settings;
const filter_part = melocal.view.filter;
const Graph = melocal.graph.Graph;
const model = melocal.graph.model;

fn add(g: *Graph, id: []const u8, key: []const u8, kind: []const u8, group: []const u8) !void {
    try g.add(.{
        .id = id,
        .layout_key = key,
        .engine = .docker,
        .context = "local docker",
        .kind = kind,
        .name = id,
        .group = if (group.len == 0) null else group,
        .status = .ok,
        .reason = null,
        .labels = .{},
    });
}

fn named(gpa: std.mem.Allocator, text: []const u8) !settings.Name {
    var n: settings.Name = .{};
    try n.text.appendSlice(gpa, text);
    return n;
}

test "a name is trimmed, and an empty one cannot be saved under" {
    try testing.expectEqualStrings("shop", subject.usable("  shop  ").?);
    try testing.expectEqual(@as(?[]const u8, null), subject.usable("   "));
    try testing.expectEqual(@as(?[]const u8, null), subject.usable(""));
    try testing.expectEqual(@as(?[]const u8, null), subject.usable("\t\n"));

    // A name longer than the box keeps is cut rather than refused: a
    // long name is a thing somebody did, not a mistake.
    const huge: [subject.max_name * 2]u8 = @splat('n');
    try testing.expectEqual(subject.max_name, subject.usable(&huge).?.len);
}

test "a view is found by name whatever the case or the spaces" {
    const gpa = testing.allocator;
    var views: std.ArrayList(settings.View) = .empty;
    defer {
        for (views.items) |*v| subject.free(gpa, v);
        views.deinit(gpa);
    }

    var one: settings.View = .{};
    try one.name.appendSlice(gpa, "Broken things");
    try views.append(gpa, one);

    try testing.expectEqual(@as(?usize, 0), subject.indexOf(views.items, "broken things"));
    try testing.expectEqual(@as(?usize, 0), subject.indexOf(views.items, "  Broken Things "));
    try testing.expectEqual(@as(?usize, null), subject.indexOf(views.items, "something else"));
    // An empty name matches nothing rather than the first view.
    try testing.expectEqual(@as(?usize, null), subject.indexOf(views.items, "  "));
}

test "a grouping survives being written down and read back" {
    const all = [_]melocal.view.layout.By{ .project, .context, .none, .{ .label = "team" } };
    for (all) |by| {
        const stored = subject.groupingOf(by);
        const key = switch (by) {
            .label => |k| k,
            else => "",
        };
        try testing.expect(subject.groupingFrom(stored, key).eql(by));
    }

    // A label grouping whose key was lost falls back to no grouping,
    // rather than grouping everything by a label nobody named.
    try testing.expect(subject.groupingFrom(.label, "").eql(.none));
}

test "a set of names goes out sorted and comes back whole" {
    const gpa = testing.allocator;
    var set: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var it = set.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        set.deinit(gpa);
    }
    for ([_][]const u8{ "shop", "blog", "infra" }) |name| {
        try set.put(gpa, try gpa.dupe(u8, name), {});
    }

    var names: std.ArrayList(settings.Name) = .empty;
    defer {
        for (names.items) |*n| n.text.deinit(gpa);
        names.deinit(gpa);
    }
    try subject.setNames(gpa, &names, &set);

    // Sorted, so the file does not churn every time a hash map's
    // order happens to come out differently.
    try testing.expectEqual(@as(usize, 3), names.items.len);
    try testing.expectEqualStrings("blog", names.items[0].text.items);
    try testing.expectEqualStrings("infra", names.items[1].text.items);
    try testing.expectEqualStrings("shop", names.items[2].text.items);

    var back: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var it = back.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        back.deinit(gpa);
    }
    try subject.intoSet(gpa, &back, names.items);
    try testing.expectEqual(@as(usize, 3), back.count());
    for ([_][]const u8{ "shop", "blog", "infra" }) |name| try testing.expect(back.contains(name));
}

test "reading a set twice does not leak what was in it" {
    const gpa = testing.allocator;
    var set: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var it = set.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        set.deinit(gpa);
    }

    var first: std.ArrayList(settings.Name) = .empty;
    defer {
        for (first.items) |*n| n.text.deinit(gpa);
        first.deinit(gpa);
    }
    try first.append(gpa, try named(gpa, "shop"));
    try subject.intoSet(gpa, &set, first.items);

    // Opening a second view has to let go of the first one's keys.
    var second: std.ArrayList(settings.Name) = .empty;
    defer {
        for (second.items) |*n| n.text.deinit(gpa);
        second.deinit(gpa);
    }
    try second.append(gpa, try named(gpa, "blog"));
    try subject.intoSet(gpa, &set, second.items);

    try testing.expectEqual(@as(usize, 1), set.count());
    try testing.expect(set.contains("blog"));
    try testing.expect(!set.contains("shop"));
}

test "a view naming things that are gone says which, and how many" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try add(&g, "c1", "local docker//compose_service/shop_web", "container", "shop");
    try add(&g, "v1", "local docker//volume/shop_data", "volume", "");

    var view: settings.View = .{};
    defer subject.free(gpa, &view);
    try view.name.appendSlice(gpa, "Last week");
    try view.collapsed.append(gpa, try named(gpa, "shop"));
    try view.collapsed.append(gpa, try named(gpa, "a project that is gone"));
    try view.pinned.append(gpa, try named(gpa, "local docker//compose_service/shop_web"));
    try view.pinned.append(gpa, try named(gpa, "local docker//compose_service/deleted"));

    const missing = subject.missingIn(&view, &g);
    try testing.expectEqual(@as(usize, 1), missing.projects);
    try testing.expectEqual(@as(usize, 1), missing.pinned);
    try testing.expect(missing.any());

    var buf: [256]u8 = undefined;
    const said = missing.describe(&buf, "Last week");
    try testing.expect(std.mem.indexOf(u8, said, "Last week") != null);
    try testing.expect(std.mem.indexOf(u8, said, "1 folded projects") != null);
    try testing.expect(std.mem.indexOf(u8, said, "1 pinned") != null);
}

test "a view whose things are all still here says nothing" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try add(&g, "c1", "local docker//compose_service/shop_web", "container", "shop");

    var view: settings.View = .{};
    defer subject.free(gpa, &view);
    try view.collapsed.append(gpa, try named(gpa, "shop"));
    try view.pinned.append(gpa, try named(gpa, "local docker//compose_service/shop_web"));

    const missing = subject.missingIn(&view, &g);
    try testing.expect(!missing.any());
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("", missing.describe(&buf, "Fine"));
}

test "a pinned node is shown whatever the filter says" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try add(&g, "kept", "key/kept", "container", "shop");
    try add(&g, "other", "key/other", "container", "shop");

    var pinned: filter_part.Pinned = .empty;
    defer pinned.deinit(gpa);
    try pinned.put(gpa, "key/kept", {});

    // The one container somebody is watching stays on screen while
    // they narrow everything else away from around it.
    const q = filter_part.parse("kind:volume");
    var mask = try filter_part.apply(gpa, &g, &q, false, &pinned);
    defer mask.deinit(gpa);

    try testing.expect(mask.holds(g.by_id.get("kept").?));
    try testing.expect(!mask.holds(g.by_id.get("other").?));
    try testing.expectEqual(@as(usize, 1), mask.shown);
}

test "a pin beats problems only as well" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    try add(&g, "healthy", "key/healthy", "container", "shop");

    var pinned: filter_part.Pinned = .empty;
    defer pinned.deinit(gpa);
    try pinned.put(gpa, "key/healthy", {});

    const q = filter_part.parse("");
    var mask = try filter_part.apply(gpa, &g, &q, true, &pinned);
    defer mask.deinit(gpa);
    try testing.expect(mask.holds(g.by_id.get("healthy").?));
}

test "a pin is by layout key, so a replaced container keeps it" {
    const gpa = testing.allocator;

    // A container replaced by `compose up` gets a new id and keeps
    // its layout key. A pin on the id would come unstuck exactly when
    // somebody was watching a restart, which is when they pinned it.
    var before: Graph = .init(gpa);
    defer before.deinit();
    try add(&before, "container:abc123", "local docker//compose_service/shop_db", "container", "shop");

    var after: Graph = .init(gpa);
    defer after.deinit();
    try add(&after, "container:def456", "local docker//compose_service/shop_db", "container", "shop");

    var pinned: filter_part.Pinned = .empty;
    defer pinned.deinit(gpa);
    try pinned.put(gpa, "local docker//compose_service/shop_db", {});

    const q = filter_part.parse("kind:volume");
    for ([_]*Graph{ &before, &after }) |g| {
        var mask = try filter_part.apply(gpa, g, &q, false, &pinned);
        defer mask.deinit(gpa);
        try testing.expectEqual(@as(usize, 1), mask.shown);
    }
}
