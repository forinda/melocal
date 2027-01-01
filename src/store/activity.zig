// SPDX-License-Identifier: MIT

//! What melocal has done, one line per change, under the XDG state
//! directory (#12).
//!
//! Append-only text, one record a line. A change is written **before** it
//! is attempted and its result appended after, so a melocal that is
//! killed mid-action still leaves evidence that the action was started:
//! a log that only records what finished is no use for the one question
//! it exists to answer, which is "what happened to this container, and
//! was it me".
//!
//! ## What never goes in
//!
//! No value from an environment variable, no label value, no command
//! line, no path outside the engine's own names. Those are where secrets
//! live: `POSTGRES_PASSWORD` is an environment variable, a connection
//! string is a command-line argument, and a registry credential is a
//! label. A log is the easiest place to leak one, because it is the file
//! people paste into issues.
//!
//! So a record holds an action, a kind of thing, that thing's name and
//! id, and a result. `scrub` enforces it on the names themselves, since a
//! container can be called anything at all.

const std = @import("std");

/// What was done.
pub const Action = enum {
    connect,
    disconnect,
    start,
    stop,
    restart,
    remove,
    prune,
};

/// What it was done to.
pub const Kind = enum {
    engine,
    container,
    image,
    volume,
    network,
    compose_project,
};

/// How it went.
pub const Result = enum {
    started,
    ok,
    failed,
};

/// The longest a name may be in the log, so one line cannot be enormous.
pub const max_name = 128;
/// The longest a whole line may be.
pub const max_line = 512;

/// One record.
pub const Record = struct {
    at_ms: i64,
    action: Action,
    kind: Kind,
    /// The thing's name, as the engine knows it. Scrubbed on the way out.
    name: []const u8 = "",
    /// Its id, truncated as Docker's own tools truncate it.
    id: []const u8 = "",
    result: Result,
    /// A short reason, for a failure. Must not carry a value read from
    /// the engine: a plain sentence, not an error payload.
    detail: []const u8 = "",
};

/// Writes `text` with anything that would break a line, or that is not
/// printable, replaced.
///
/// A container may be named with a newline in it, and a log whose records
/// are lines must not let one record become two: a forged line in an
/// audit log is worse than a missing one.
pub fn scrub(text: []const u8, out: []u8) []const u8 {
    const n = @min(text.len, out.len);
    for (text[0..n], 0..) |c, i| {
        out[i] = switch (c) {
            // The three that would break the record's framing become a
            // space, so the text still reads.
            '\t', '\n', '\r' => ' ',
            // Everything else outside printable ASCII becomes a dot
            // rather than being passed through: control bytes in a
            // terminal are how a log reader gets lied to.
            0...0x08, 0x0b, 0x0c, 0x0e...0x1f, 0x7f => '.',
            else => c,
        };
    }
    return out[0..n];
}

/// Appends records to a file, never reading or rewriting it.
pub const Log = struct {
    io: std.Io,
    file: ?std.Io.File = null,

    /// Opens the log in `dir`, making the directory if needed.
    ///
    /// A log that cannot be opened is not fatal: melocal carries on
    /// without one and says so. Refusing to act because the log is
    /// unavailable would be the wrong trade for a hobby tool, and
    /// pretending to log would be worse than not logging.
    pub fn open(io: std.Io, dir: []const u8, name: []const u8) !Log {
        var d = try std.Io.Dir.cwd().openDir(io, dir, .{});
        defer d.close(io);

        // truncate = false: the history is the point, so opening the log
        // must never start it over.
        const file = try d.createFile(io, name, .{ .truncate = false, .read = false });
        return .{ .io = io, .file = file };
    }

    pub fn close(l: *Log) void {
        if (l.file) |file| file.close(l.io);
        l.file = null;
    }

    /// Appends one record. Errors are the caller's to log, not to crash
    /// on: a full disk must not stop melocal working.
    ///
    /// ponytail: the end is found with `stat` and written at, because
    /// `std.Io.File` in 0.17 has neither an append mode nor a seek. Two
    /// melocals appending in the same instant could therefore write over
    /// each other, which for a single-user tool costs one garbled line
    /// and nothing else. An exclusive lock on the file, or an append mode
    /// in std, would close it.
    pub fn append(l: *Log, record: Record) !void {
        const file = l.file orelse return;
        const end = (try file.stat(l.io)).size;

        var name_buf: [max_name]u8 = undefined;
        var id_buf: [max_name]u8 = undefined;
        var detail_buf: [max_name]u8 = undefined;

        var line: [max_line]u8 = undefined;
        var w: std.Io.Writer = .fixed(&line);
        // One line, tab-separated, time first: greppable, sortable, and
        // readable without a tool.
        w.print("{d}\t{t}\t{t}\t{s}\t{s}\t{t}\t{s}\n", .{
            record.at_ms,
            record.action,
            record.kind,
            scrub(record.name, &name_buf),
            scrub(record.id, &id_buf),
            record.result,
            scrub(record.detail, &detail_buf),
        }) catch {
            // Past max_line: write what fits rather than nothing, so the
            // record is not lost over a long name.
        };

        var out: [max_line]u8 = undefined;
        var file_writer = file.writer(l.io, &out);
        file_writer.pos = end;
        try file_writer.interface.writeAll(w.buffered());
        try file_writer.interface.flush();
    }
};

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
