// SPDX-License-Identifier: MIT

//! Settings that outlive a run (#12), in a file under the XDG config
//! directory.
//!
//! The spec called for SQLite. A zui binary links no libc, so SQLite
//! would mean taking libc on for a handful of values that have no
//! queries, no joins and no concurrent writers. zui's own `Persisted`
//! already does the hard parts of keeping a struct in a file, and does
//! them better than hand-rolled code would:
//!
//!   * versioned JSON, with an upgrade chain for older shapes
//!   * a temporary file, synced, renamed over the old one, and the
//!     directory synced: a crash leaves the old file or the new one,
//!     never half of one
//!   * a file that does not read is renamed `.broken` and the defaults
//!     are used, rather than the app refusing to start
//!   * a file from a newer version is never written over
//!   * saves batched on the frame clock, written on a worker, so frames
//!     never wait for the disk
//!
//! So this file is the shape of the data and where it lives, and nothing
//! about files at all.
//!
//! Only preferences belong here. Nothing read from an engine is written:
//! if this directory is deleted melocal forgets how the window was
//! arranged and nothing else, which is the rule the store is designed
//! around.

const std = @import("std");
const zui = @import("zui");

const activity = @import("activity.zig");

/// Reverse DNS, because `zui.paths` requires it of an app id: it becomes
/// a directory name, so `melocal` alone would be a path element with no
/// owner in it. The window's title is still just "melocal".
pub const app_id = "io.github.forinda.melocal";

/// The file's name inside the config directory.
pub const file_name = "settings.json";

/// What melocal remembers between runs.
///
/// Every field needs a default that is correct on a first launch, since
/// that is what a missing or unreadable file falls back to.
pub const Settings = struct {
    /// Where the divider sits between the canvas and the detail panel,
    /// as a fraction of the width (#11).
    split_at: f32 = 0.72,
    /// Whether the detail panel is shown.
    panel_open: bool = true,

    /// Clamps anything a hand-edited or older file may hold.
    ///
    /// The file is the user's to edit, which is half the point of text,
    /// so a fraction of 40 or -3 is a thing that happens. A divider
    /// dragged off the window cannot be dragged back, so this is the
    /// difference between an odd setting and an app that has to be fixed
    /// by deleting its config.
    pub fn clamped(s: Settings) Settings {
        var out = s;
        if (!std.math.isFinite(out.split_at)) out.split_at = 0.72;
        out.split_at = std.math.clamp(out.split_at, 0.2, 0.9);
        return out;
    }
};

pub const Store = zui.Persisted(Settings, .{});

/// Opens the store, making the config directory if it is not there.
///
/// The directory is the user's alone, mode 0700, which is `zui.paths`'
/// doing and the right default for anything an app keeps.
pub fn open(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) !Store {
    var dirs = try zui.paths.dirs(gpa, env, app_id);
    defer dirs.deinit(gpa);

    try zui.paths.create(io, dirs.config);
    return Store.load(gpa, io, dirs.config, file_name, .{});
}

/// Opens the activity log under the state directory, which is where
/// history goes: it is about this machine, not a preference anyone would
/// carry to another one.
pub fn openLog(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) !activity.Log {
    var dirs = try zui.paths.dirs(gpa, env, app_id);
    defer dirs.deinit(gpa);

    try zui.paths.create(io, dirs.state);
    return activity.Log.open(io, dirs.state, log_name);
}

/// The activity log's name inside the state directory.
pub const log_name = "activity.log";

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
