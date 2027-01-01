// SPDX-License-Identifier: MIT

//! Tests for `src/store/dismissed.zig`.

const std = @import("std");
const melocal = @import("melocal");
const subject = melocal.store.dismissed;
const infer = melocal.graph.infer;

const testing = std.testing;

/// A store in a directory of its own, so a test never touches the real
/// one in the user's data directory.
///
/// `loadIn` takes the directory Zig made for this test, so there is no
/// path to guess, collide on or clean up by name.
fn openIn(gpa: std.mem.Allocator, dir: std.Io.Dir) !subject.Store {
    return subject.Store.loadIn(gpa, testing.io, dir, subject.file_name, .{});
}

test "a dismissal is remembered, and saying it twice changes nothing" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var store = try openIn(gpa, tmp.dir);
    defer store.deinit();

    const key = "local//compose_service/shop_web|local//compose_service/shop_db|DATABASE_URL";
    try testing.expect(!subject.has(&store, key));

    try subject.add(&store, key, 1000);
    try testing.expect(subject.has(&store, key));
    try testing.expectEqual(@as(usize, 1), store.value.keys.items.len);

    // Again is not a second entry.
    try subject.add(&store, key, 2000);
    try testing.expectEqual(@as(usize, 1), store.value.keys.items.len);

    // And something else is its own.
    try subject.add(&store, "a|b|OTHER", 3000);
    try testing.expectEqual(@as(usize, 2), store.value.keys.items.len);
    try testing.expect(subject.has(&store, "a|b|OTHER"));
}

test "a dismissal outlasts the window" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const key = "local//compose_service/shop_web|local//compose_service/shop_db|DATABASE_URL";

    // One run dismisses a guess and closes. `deinit` writes what is owed.
    {
        var store = try openIn(gpa, tmp.dir);
        defer store.deinit();
        try subject.add(&store, key, 1000);
    }

    // The next run finds it, which is the whole point: a guess dismissed
    // once must not come back tomorrow.
    {
        var store = try openIn(gpa, tmp.dir);
        defer store.deinit();
        try testing.expect(store.problem == null);
        try testing.expect(subject.has(&store, key));
        try testing.expectEqual(@as(usize, 1), store.value.keys.items.len);

        // And it can be taken back.
        subject.remove(&store, key, 2000);
        try testing.expect(!subject.has(&store, key));
    }

    // Taking it back lasts too.
    {
        var store = try openIn(gpa, tmp.dir);
        defer store.deinit();
        try testing.expect(!subject.has(&store, key));
    }
}

test "the file does not grow without limit" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var store = try openIn(gpa, tmp.dir);
    defer store.deinit();

    var buf: [64]u8 = undefined;
    for (0..subject.max_kept + 20) |i| {
        try subject.add(&store, try std.fmt.bufPrint(&buf, "a|b|VAR{d}", .{i}), @intCast(i));
    }

    // The oldest go, so a file that is never read does not become a file
    // that cannot be read.
    try testing.expectEqual(subject.max_kept, store.value.keys.items.len);
    try testing.expect(!subject.has(&store, "a|b|VAR0"));
    try testing.expect(subject.has(&store, "a|b|VAR531"));

    // A key too long to be sure of is not remembered rather than cut:
    // half a key would match the wrong link.
    var long: [subject.max_key + 1]u8 = undefined;
    @memset(&long, 'k');
    const before = store.value.keys.items.len;
    try subject.add(&store, &long, 9999);
    try testing.expectEqual(before, store.value.keys.items.len);
}

test "a dismissed guess is not drawn" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var store = try openIn(gpa, tmp.dir);
    defer store.deinit();

    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();

    // What `infer` would ask about these two.
    const key = try infer.dismissalKey(a, "local//container/web", "local//container/db", "DATABASE_URL");
    try testing.expect(!subject.asking(&store).has(key));

    try subject.add(&store, key, 1000);
    try testing.expect(subject.asking(&store).has(key));

    // And a different variable between the same two is still its own
    // guess: dismissing one does not dismiss them all.
    const other = try infer.dismissalKey(a, "local//container/web", "local//container/db", "REDIS_URL");
    try testing.expect(!subject.asking(&store).has(other));
}
