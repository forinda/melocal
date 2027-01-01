// SPDX-License-Identifier: MIT

//! Tests for `src/store/activity.zig`.

const std = @import("std");
const melocal = @import("melocal");
const subject = melocal.store.activity;

const Log = subject.Log;
const max_name = subject.max_name;

const max_line = subject.max_line;
const scrub = subject.scrub;

const testing = std.testing;

test "a name cannot forge a second line" {
    var buf: [max_name]u8 = undefined;

    // The attack this is for: a container named so that one record reads
    // as two, with the forged one saying whatever its author likes.
    const forged = "web\nnow\tremove\tcontainer\tdatabase\tabc\tok\t";
    const clean = scrub(forged, &buf);
    try testing.expect(std.mem.indexOfScalar(u8, clean, '\n') == null);
    try testing.expect(std.mem.indexOfScalar(u8, clean, '\t') == null);
    try testing.expectEqualStrings("web now remove container database abc ok ", clean);
}

test "control bytes do not reach the log" {
    var buf: [max_name]u8 = undefined;

    // An escape sequence in a log is how a reader gets shown something
    // other than what the file says.
    const nasty = "web\x1b[2Jcleared\x00\x07";
    const clean = scrub(nasty, &buf);
    try testing.expectEqualStrings("web.[2Jcleared..", clean);
    for (clean) |c| try testing.expect(c >= 0x20 and c != 0x7f);
}

test "a record is one line, and a long name cannot make it two" {
    const gpa = testing.allocator;
    const io = testing.io;

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const dir = try std.fmt.allocPrint(arena, "/tmp/melocal-activity-{d}", .{std.Thread.getCurrentId()});
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, dir);

    var log = try Log.open(io, dir, "activity.log");
    defer log.close();

    // A name far longer than a line allows, with a newline in it.
    const huge = try arena.alloc(u8, 4096);
    @memset(huge, 'x');
    huge[10] = '\n';

    try log.append(.{ .at_ms = 1, .action = .stop, .kind = .container, .name = "web", .id = "abc123", .result = .started });
    try log.append(.{ .at_ms = 2, .action = .stop, .kind = .container, .name = huge, .id = "abc123", .result = .ok });
    try log.append(.{ .at_ms = 3, .action = .remove, .kind = .volume, .name = "data", .result = .failed, .detail = "it is in use" });
    log.close();

    var d = try std.Io.Dir.cwd().openDir(io, dir, .{});
    defer d.close(io);
    const text = try d.readFileAlloc(io, "activity.log", arena, .limited(1 << 20));

    // Three records, three lines, whatever was in the names.
    var lines: usize = 0;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
    while (it.next()) |line| {
        lines += 1;
        try testing.expect(line.len <= max_line);
    }
    try testing.expectEqual(@as(usize, 3), lines);

    // The action is recorded before it is attempted and its result after,
    // so a melocal killed mid-action still shows that it started.
    try testing.expect(std.mem.indexOf(u8, text, "stop\tcontainer\tweb\tabc123\tstarted") != null);
    try testing.expect(std.mem.indexOf(u8, text, "remove\tvolume\tdata\t\tfailed\tit is in use") != null);
}

test "a second run appends rather than replacing" {
    const gpa = testing.allocator;
    const io = testing.io;

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const dir = try std.fmt.allocPrint(arena, "/tmp/melocal-activity-append-{d}", .{std.Thread.getCurrentId()});
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, dir);

    {
        var log = try Log.open(io, dir, "activity.log");
        defer log.close();
        try log.append(.{ .at_ms = 1, .action = .connect, .kind = .engine, .result = .ok });
    }
    {
        // History is the point: opening the log again must not start it
        // over.
        var log = try Log.open(io, dir, "activity.log");
        defer log.close();
        try log.append(.{ .at_ms = 2, .action = .disconnect, .kind = .engine, .result = .ok });
    }

    var d = try std.Io.Dir.cwd().openDir(io, dir, .{});
    defer d.close(io);
    const text = try d.readFileAlloc(io, "activity.log", arena, .limited(1 << 20));

    try testing.expect(std.mem.indexOf(u8, text, "connect\tengine") != null);
    try testing.expect(std.mem.indexOf(u8, text, "disconnect\tengine") != null);
}
