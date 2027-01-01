// SPDX-License-Identifier: MIT

//! Saving a screen and getting it back (#30).
//!
//! A view is what somebody had set up: the filter, the grouping, which
//! projects were folded, which nodes were pinned, and where the
//! divider sat. Not the window's size or position, which belong to the
//! compositor and would be a nuisance to have moved.
//!
//! The reading and writing is `zui.Persisted`'s, through
//! `store/settings.zig`. What is here is how a view is made from the
//! app, how it is put back, and what to say when part of it is about
//! something that is no longer on the machine.

const std = @import("std");

const settings = @import("../../store/settings.zig");
const layout = @import("layout.zig");
const Graph = @import("../../graph/Graph.zig");

pub const max_name = 48;

/// What of a restored view is about things that are gone.
///
/// A view is a thing somebody set up weeks ago, and the machine has
/// moved on: the project they folded is deleted, the container they
/// pinned was replaced by one with a different name. Opening it
/// anyway and saying what is missing is the only behaviour that is
/// not annoying; refusing to open it would be worse, and opening it
/// silently would leave somebody looking for a node that is not
/// coming.
pub const Missing = struct {
    projects: usize = 0,
    pinned: usize = 0,

    pub fn any(m: Missing) bool {
        return m.projects + m.pinned > 0;
    }

    /// One sentence, or "" when everything in the view is still here.
    pub fn describe(m: Missing, buf: []u8, name: []const u8) []const u8 {
        if (!m.any()) return "";
        if (m.projects > 0 and m.pinned > 0) {
            return std.fmt.bufPrint(buf, "Opened \"{s}\". {d} folded projects and {d} pinned things in it are no longer here.", .{ name, m.projects, m.pinned }) catch "";
        }
        if (m.projects > 0) {
            return std.fmt.bufPrint(buf, "Opened \"{s}\". {d} of its folded projects are no longer here.", .{ name, m.projects }) catch "";
        }
        return std.fmt.bufPrint(buf, "Opened \"{s}\". {d} of its pinned things are no longer here.", .{ name, m.pinned }) catch "";
    }
};

/// The stored form of a grouping.
pub fn groupingOf(by: layout.By) settings.Grouping {
    return switch (by) {
        .project => .project,
        .context => .context,
        .label => .label,
        .none => .none,
    };
}

/// A grouping back from its stored form. `label_key` is only read for
/// `.label`, and an empty one falls back to no grouping rather than
/// grouping everything by a label nobody named.
pub fn groupingFrom(g: settings.Grouping, label_key: []const u8) layout.By {
    return switch (g) {
        .project => .project,
        .context => .context,
        .none => .none,
        .label => if (label_key.len == 0) .none else .{ .label = label_key },
    };
}

/// Which stored view has this name, ignoring case and surrounding
/// space, or null.
pub fn indexOf(views: []const settings.View, name: []const u8) ?usize {
    const want = std.mem.trim(u8, name, " \t");
    if (want.len == 0) return null;
    for (views, 0..) |v, i| {
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, v.name.items, " \t"), want)) return i;
    }
    return null;
}

/// A name that can be saved: trimmed, and not empty.
pub fn usable(name: []const u8) ?[]const u8 {
    const out = std.mem.trim(u8, name, " \t\r\n");
    if (out.len == 0) return null;
    return out[0..@min(out.len, max_name)];
}

/// Replaces `into` with `text`.
pub fn setText(gpa: std.mem.Allocator, into: *std.ArrayList(u8), text: []const u8) !void {
    into.clearRetainingCapacity();
    try into.appendSlice(gpa, text);
}

/// Fills a list of names from a set of keys, sorted so the file does
/// not churn when a hash map's order changes.
pub fn setNames(
    gpa: std.mem.Allocator,
    into: *std.ArrayList(settings.Name),
    keys: *const std.StringHashMapUnmanaged(void),
) !void {
    for (into.items) |*n| n.text.deinit(gpa);
    into.clearRetainingCapacity();

    var it = keys.keyIterator();
    while (it.next()) |key| {
        var one: settings.Name = .{};
        errdefer one.text.deinit(gpa);
        try one.text.appendSlice(gpa, key.*);
        try into.append(gpa, one);
    }
    std.mem.sort(settings.Name, into.items, {}, struct {
        fn lt(_: void, a: settings.Name, b: settings.Name) bool {
            return std.mem.order(u8, a.text.items, b.text.items) == .lt;
        }
    }.lt);
}

/// Puts a list of names into a set, owning a copy of each.
pub fn intoSet(
    gpa: std.mem.Allocator,
    set: *std.StringHashMapUnmanaged(void),
    names: []const settings.Name,
) !void {
    var it = set.keyIterator();
    while (it.next()) |key| gpa.free(key.*);
    set.clearRetainingCapacity();

    for (names) |n| {
        if (n.text.items.len == 0) continue;
        if (set.contains(n.text.items)) continue;
        const owned = try gpa.dupe(u8, n.text.items);
        errdefer gpa.free(owned);
        try set.put(gpa, owned, {});
    }
}

/// How much of a view is about things the machine no longer has.
pub fn missingIn(view: *const settings.View, g: *const Graph) Missing {
    var out: Missing = .{};
    for (view.collapsed.items) |name| {
        if (name.text.items.len == 0) continue;
        if (!hasProject(g, name.text.items)) out.projects += 1;
    }
    for (view.pinned.items) |key| {
        if (key.text.items.len == 0) continue;
        if (!hasLayoutKey(g, key.text.items)) out.pinned += 1;
    }
    return out;
}

fn hasProject(g: *const Graph, name: []const u8) bool {
    for (g.nodes.items) |node| {
        if (node.id.len == 0) continue;
        const group = node.group orelse continue;
        if (std.mem.eql(u8, group, name)) return true;
    }
    return false;
}

fn hasLayoutKey(g: *const Graph, key: []const u8) bool {
    for (g.nodes.items) |node| {
        if (node.id.len == 0) continue;
        if (std.mem.eql(u8, node.layout_key, key)) return true;
    }
    return false;
}

/// Frees a view's own strings.
pub fn free(gpa: std.mem.Allocator, v: *settings.View) void {
    v.name.deinit(gpa);
    v.query.deinit(gpa);
    v.group_label.deinit(gpa);
    for (v.collapsed.items) |*n| n.text.deinit(gpa);
    v.collapsed.deinit(gpa);
    for (v.pinned.items) |*n| n.text.deinit(gpa);
    v.pinned.deinit(gpa);
    v.* = .{};
}
