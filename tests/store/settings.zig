// SPDX-License-Identifier: MIT

//! Tests for `src/store/settings.zig`.

const std = @import("std");
const melocal = @import("melocal");
const zui = @import("zui");
const activity = melocal.store.activity;
const subject = melocal.store.settings;

const Settings = subject.Settings;
const Store = subject.Store;
const app_id = subject.app_id;
const file_name = subject.file_name;

const testing = std.testing;

test "the defaults are what a first launch gets, and they are sane" {
    const s: Settings = .{};
    try testing.expect(s.panel_open);
    // A divider that starts off the window, or at zero width, would make
    // the app look broken before anything has been configured.
    try testing.expect(s.split_at > 0.2 and s.split_at < 0.9);
    try testing.expectEqual(s, s.clamped());
}

test "a hand-edited file cannot put the divider off the window" {
    // The file is text on purpose, so these are values a person can
    // actually produce, not only a corrupted file.
    try testing.expectEqual(@as(f32, 0.9), (Settings{ .split_at = 40 }).clamped().split_at);
    try testing.expectEqual(@as(f32, 0.2), (Settings{ .split_at = -3 }).clamped().split_at);
    try testing.expectEqual(@as(f32, 0.72), (Settings{ .split_at = std.math.nan(f32) }).clamped().split_at);
    try testing.expectEqual(@as(f32, 0.72), (Settings{ .split_at = std.math.inf(f32) }).clamped().split_at);

    // A value already in range is left exactly alone.
    try testing.expectEqual(@as(f32, 0.5), (Settings{ .split_at = 0.5 }).clamped().split_at);
}

test "the app id is one zui.paths will accept" {
    // It is a directory name, and zui refuses anything that is not
    // reverse DNS: a bare "melocal" would be a path element owned by
    // nobody. Getting this wrong fails at runtime, on the first launch,
    // where nobody would see it until then.
    const gpa = testing.allocator;

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("HOME", "/home/dev");
    try env.put("XDG_CONFIG_HOME", "/home/dev/.config");
    try env.put("XDG_STATE_HOME", "/home/dev/.local/state");

    var dirs = try zui.paths.dirs(gpa, &env, app_id);
    defer dirs.deinit(gpa);

    try testing.expectEqualStrings("/home/dev/.config/" ++ app_id, dirs.config);
    // The activity log goes under state, not config: it is history, not
    // a setting somebody would carry to another machine.
    try testing.expectEqualStrings("/home/dev/.local/state/" ++ app_id, dirs.state);
}

/// A store in a directory of the test's own, so nothing touches the
/// settings of whoever is running the tests.
fn inTempDir(gpa: std.mem.Allocator, io: std.Io, dir: []const u8) !Store {
    try zui.paths.create(io, dir);
    return Store.load(gpa, io, dir, file_name, .{});
}

fn tempDir(arena: std.mem.Allocator, what: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "/tmp/melocal-settings-{s}-{d}", .{ what, std.Thread.getCurrentId() });
}

test "settings written in one run are read back in the next" {
    const gpa = testing.allocator;
    const io = testing.io;

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const dir = try tempDir(arena, "roundtrip");
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    {
        var store = try inTempDir(gpa, io, dir);
        defer store.deinit(); // writes what is owed

        // A first launch has no file, so the defaults.
        try testing.expectEqual(@as(f32, 0.72), store.value.split_at);
        try testing.expect(store.problem == null);

        store.value = .{ .split_at = 0.41, .panel_open = false };
        store.changed(0);
    }

    // A second launch reads what the first left.
    var again = try inTempDir(gpa, io, dir);
    defer again.deinit();
    try testing.expectEqual(@as(f32, 0.41), again.value.split_at);
    try testing.expect(!again.value.panel_open);
    try testing.expect(again.problem == null);
}

test "a corrupt or half-written file is reported and skipped, not a crash" {
    const gpa = testing.allocator;
    const io = testing.io;

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Each of these is a file melocal could actually meet: a disk that
    // filled mid-write, an editor that mangled it, a field of the wrong
    // type, and something that is not JSON at all.
    const broken = [_][]const u8{
        "{\"version\": 1, \"value\": {\"split_at\": 0.4",
        "",
        "not json, not even close",
        "{\"version\": 1, \"value\": {\"split_at\": \"wide\"}}",
        "{\"version\": 1, \"value\": null}",
        "\x00\x01\x02\x03",
    };

    for (broken, 0..) |bytes, i| {
        const dir = try std.fmt.allocPrint(arena, "{s}-{d}", .{ try tempDir(arena, "broken"), i });
        std.Io.Dir.cwd().deleteTree(io, dir) catch {};
        defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

        try zui.paths.create(io, dir);
        var d = try std.Io.Dir.cwd().openDir(io, dir, .{});
        defer d.close(io);
        try d.writeFile(io, .{ .sub_path = file_name, .data = bytes });

        // It opens, and with the defaults rather than whatever the file
        // half-said.
        var store = try Store.load(gpa, io, dir, file_name, .{});
        defer store.deinit();
        try testing.expectEqual(@as(f32, 0.72), store.value.split_at);
        try testing.expect(store.value.panel_open);

        // And it is reported, not swallowed: the file was kept, so
        // nothing a person had edited is thrown away silently.
        try testing.expect(store.problem != null);
    }
}

test "a file from a newer melocal is never written over" {
    const gpa = testing.allocator;
    const io = testing.io;

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const dir = try tempDir(arena, "newer");
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    try zui.paths.create(io, dir);
    var d = try std.Io.Dir.cwd().openDir(io, dir, .{});
    defer d.close(io);
    // Somebody ran a later melocal, then went back to this one. Writing
    // over it would silently drop whatever that version had added.
    try d.writeFile(io, .{
        .sub_path = file_name,
        .data = "{\"version\": 99, \"value\": {\"split_at\": 0.5}}",
    });

    {
        var store = try Store.load(gpa, io, dir, file_name, .{});
        defer store.deinit();
        try testing.expect(store.read_only);
        try testing.expect(store.problem != null);

        // Asking to save does nothing, including on the way out.
        store.value = .{ .split_at = 0.3 };
        store.changed(0);
    }

    // Still the newer file, untouched.
    const after = try d.readFileAlloc(io, file_name, arena, .limited(4096));
    try testing.expect(std.mem.indexOf(u8, after, "99") != null);
    try testing.expect(std.mem.indexOf(u8, after, "0.3") == null);
}
