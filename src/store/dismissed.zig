// SPDX-License-Identifier: MIT

//! The inferred links somebody has said are wrong (#19).
//!
//! An inferred link is a guess, and a guess that cannot be got rid of is
//! worse than no guess: it sits on the map being wrong. Dismissing one
//! hides it, and this is what makes the dismissal outlast the window.
//!
//! The key is built from the two ends' **layout keys**, not their ids
//! (`graph/infer.zig` writes it), so dismissing a guess about a service
//! keeps it dismissed after the container is replaced. Keyed by id it
//! would come back on the next deploy, which is the same as not
//! remembering at all.

const std = @import("std");
const zui = @import("zui");

const settings = @import("settings.zig");

pub const file_name = "dismissed.json";

/// How many dismissals are kept. The oldest goes when the list is full:
/// a file that grows without limit is a file that eventually does not
/// read, and a dismissal nobody has seen in a thousand guesses is not
/// worth a broken one.
pub const max_kept = 512;

/// The longest key stored. Two layout keys and a variable name; anything
/// longer is not remembered rather than truncated, because half a key
/// would match the wrong link.
pub const max_key = 512;

pub const Dismissals = struct {
    /// Oldest first. `std.ArrayList` because that is the shape zui's
    /// value model keeps, so loading and freeing are its business.
    keys: std.ArrayList(std.ArrayList(u8)) = .empty,
};

pub const Store = zui.Persisted(Dismissals, .{});

/// Opens the file in the app's data directory, beside the settings.
pub fn open(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) !Store {
    var dirs = try zui.paths.dirs(gpa, env, settings.app_id);
    defer dirs.deinit(gpa);
    try zui.paths.create(io, dirs.data);
    return Store.load(gpa, io, dirs.data, file_name, .{});
}

pub fn has(store: *const Store, key: []const u8) bool {
    for (store.value.keys.items) |held| {
        if (std.mem.eql(u8, held.items, key)) return true;
    }
    return false;
}

/// Remembers a dismissal. Saying the same thing twice changes nothing.
///
/// `now_ms` is the frame clock, so the save is batched with the rest.
pub fn add(store: *Store, key: []const u8, now_ms: i64) !void {
    if (key.len == 0 or key.len > max_key) return;
    if (store.read_only) return;
    if (has(store, key)) return;

    const gpa = store.gpa;
    if (store.value.keys.items.len >= max_kept) {
        var oldest = store.value.keys.orderedRemove(0);
        oldest.deinit(gpa);
    }

    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(gpa);
    try text.appendSlice(gpa, key);
    try store.value.keys.append(gpa, text);

    store.changed(now_ms);
}

/// Forgets a dismissal, so the guess is drawn again.
pub fn remove(store: *Store, key: []const u8, now_ms: i64) void {
    if (store.read_only) return;
    for (store.value.keys.items, 0..) |held, i| {
        if (!std.mem.eql(u8, held.items, key)) continue;
        var gone = store.value.keys.orderedRemove(i);
        gone.deinit(store.gpa);
        store.changed(now_ms);
        return;
    }
}

/// The `Dismissed` that `graph/infer.zig` asks with.
pub fn asking(store: *const Store) @import("../graph/infer.zig").Dismissed {
    return .{
        .context = store,
        .holds = struct {
            fn holds(context: *const anyopaque, key: []const u8) bool {
                return has(@ptrCast(@alignCast(context)), key);
            }
        }.holds,
    };
}
