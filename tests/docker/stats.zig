// SPDX-License-Identifier: MIT

//! Tests for `src/docker/stats.zig`.

const std = @import("std");
const melocal = @import("melocal");
const Client = melocal.docker.Client;
const model = melocal.docker.model;
const subject = melocal.docker.stats;

const Body = melocal.docker.stream.Body;
const Sample = subject.Sample;
const parse = subject.parse;

const Total = subject.Total;

const testing = std.testing;

const fixture = struct {
    /// A real sample from a running container, names scrubbed. The
    /// machine it came from has 12 cores and 40281653248 bytes of memory,
    /// and the container had no memory limit of its own.
    const sample = @embedFile("testdata/stats-1.51.json");
    /// The same, with `precpu_stats` zeroed as the engine sends it on the
    /// first sample of a stream.
    const first = @embedFile("testdata/stats-first-1.51.json");
    const host_memory: u64 = 40281653248;
};

test "a real sample gives a CPU share, memory without cache, network and disk" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const s = try parse(arena, fixture.sample);

    // A share of the host's CPUs: one busy core is 100, and 12 cores cap
    // near 1200. It must at least be a number in that range.
    const cpu = s.cpuPercent().?;
    try testing.expect(cpu >= 0);
    try testing.expect(cpu <= 1200);

    // Page cache comes off the usage, so the figure shown is smaller than
    // the raw one by exactly the cache.
    try testing.expect(s.memoryBytes() < s.memory_stats.usage);
    try testing.expectEqual(s.memory_stats.usage - 97353728, s.memoryBytes());

    const n = s.network();
    try testing.expect(n.rx_bytes > 0 or n.tx_bytes > 0);

    const d = s.disk();
    try testing.expect(d.reported);
    try testing.expect(d.read_bytes > 0 or d.write_bytes > 0);
}

test "the first sample of a stream is not a spike" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The engine sends a zero previous reading on the first sample. Taken
    // at face value that is "used every cycle since boot", which draws a
    // container that has been idle for a week at full tilt.
    const s = try parse(arena, fixture.first);
    try testing.expectEqual(@as(?f64, null), s.cpuPercent());

    // Memory needs no previous reading, so it is there from the start.
    try testing.expect(s.memoryBytes() > 0);
}

test "a container with no limit of its own has no memory percentage" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var s = try parse(arena, fixture.sample);

    // The engine reports the host's whole memory when nothing was set.
    // "6% of the machine" is not a container's memory percentage, and a
    // bar drawn from it would never move.
    try testing.expect(!s.hasLimit(fixture.host_memory));
    try testing.expectEqual(@as(?f64, null), s.memoryPercent(fixture.host_memory));

    // With a real limit it is a real percentage.
    s.memory_stats.limit = s.memoryBytes() * 2;
    try testing.expect(s.hasLimit(fixture.host_memory));
    const pct = s.memoryPercent(fixture.host_memory).?;
    try testing.expect(pct > 49 and pct < 51);
}

test "counters that go backwards or do not move give no figure" {
    const cases = [_]Sample{
        // The engine's counters reset, which happens when a container is
        // replaced under the same stream.
        .{
            .cpu_stats = .{ .cpu_usage = .{ .total_usage = 10 }, .system_cpu_usage = 100, .online_cpus = 4 },
            .precpu_stats = .{ .cpu_usage = .{ .total_usage = 999 }, .system_cpu_usage = 50 },
        },
        // No time passed between readings: a division by zero waiting to
        // happen.
        .{
            .cpu_stats = .{ .cpu_usage = .{ .total_usage = 100 }, .system_cpu_usage = 500, .online_cpus = 4 },
            .precpu_stats = .{ .cpu_usage = .{ .total_usage = 50 }, .system_cpu_usage = 500 },
        },
    };
    for (cases) |s| try testing.expectEqual(@as(?f64, null), s.cpuPercent());

    // And the ordinary case still works: half the system's cycles across
    // 4 cores is 200%.
    const ok: Sample = .{
        .cpu_stats = .{ .cpu_usage = .{ .total_usage = 150 }, .system_cpu_usage = 200, .online_cpus = 4 },
        .precpu_stats = .{ .cpu_usage = .{ .total_usage = 100 }, .system_cpu_usage = 100 },
    };
    try testing.expectEqual(@as(f64, 200), ok.cpuPercent().?);
}

test "a project's totals add up, and count only what is actually limited" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const one = try parse(arena, fixture.sample);
    var two = try parse(arena, fixture.sample);
    two.memory_stats.limit = 1 << 30; // this one was given a limit

    var total: Total = .{};
    total.add(one, fixture.host_memory);
    total.add(two, fixture.host_memory);

    try testing.expectEqual(@as(usize, 2), total.containers);
    try testing.expectEqual(one.memoryBytes() * 2, total.memory_bytes);
    // Only the limited one contributes a limit, so the row does not claim
    // the project is capped at the host's memory.
    try testing.expectEqual(@as(usize, 1), total.limited);
    try testing.expectEqual(@as(u64, 1 << 30), total.limit_bytes);
    try testing.expect(total.cpu_percent.? >= one.cpuPercent().?);

    // A group where nothing had a comparable sample reports no CPU at
    // all, rather than zero.
    var none: Total = .{};
    none.add(try parse(arena, fixture.first), fixture.host_memory);
    try testing.expectEqual(@as(usize, 1), none.containers);
    try testing.expectEqual(@as(?f64, null), none.cpu_percent);
}

/// A live `/stats` stream for one container, over the shared transport.
pub const Stream = struct {
    body: Body,

    /// `stream=true` makes the engine keep sending a sample a second.
    /// With `one-shot=false` the first sample carries a real previous
    /// reading, so `cpuPercent` is null only on that first one.
    pub fn open(
        gpa: std.mem.Allocator,
        io: std.Io,
        socket_path: []const u8,
        api: Client.Version,
        id: []const u8,
    ) !Stream {
        var path_buf: [128]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, "/containers/{s}/stats?stream=true", .{id});
        return .{ .body = try .open(gpa, io, socket_path, api, path) };
    }

    pub fn handle(s: *const Stream) std.posix.fd_t {
        return s.body.handle();
    }

    pub fn close(s: *Stream) void {
        s.body.close();
    }

    pub fn ended(s: *const Stream) bool {
        return s.body.ended;
    }

    /// Reads whatever has arrived and returns the newest sample, or null
    /// if no whole sample was in it. Older samples in the same read are
    /// skipped: a panel shows the current figure, and catching up on
    /// three-second-old CPU helps nobody.
    pub fn latest(s: *Stream, arena: std.mem.Allocator) !?Sample {
        _ = try s.body.fill();

        var newest: ?Sample = null;
        while (try s.body.next(s.body.gpa)) |payload| {
            const line = std.mem.trim(u8, payload, " \r\n");
            if (line.len == 0) continue;
            newest = parse(arena, line) catch continue;
        }
        if (s.body.chunks.done) s.body.ended = true;
        return newest;
    }
};

test "against a container on this machine, stats stream and the first is not a spike" {
    const gpa = testing.allocator;
    const io = testing.io;

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();

    var client = Client.init(gpa, io, &env) catch return error.SkipZigTest;
    defer client.deinit();
    _ = client.connect(arena) catch return error.SkipZigTest;

    // Any running container will do; there may be none, which is a
    // correct engine and the case CI runs in.
    const listing = model.containers(&client, arena) catch return error.SkipZigTest;
    var running_id: ?[]const u8 = null;
    for (listing.items) |c| {
        if (c.isRunning()) {
            running_id = c.Id;
            break;
        }
    }
    const id = running_id orelse return error.SkipZigTest;

    var stream = Stream.open(gpa, io, client.socket_path, client.api, id) catch return error.SkipZigTest;
    defer stream.close();

    // The engine sends a sample about every second, and the FIRST one
    // of a stream carries no previous reading even with stream=true, so
    // one sample is not enough to see a CPU figure at all. Read until a
    // comparable one arrives: a test that accepted the first sample
    // would pass with the CPU path entirely dead.
    //
    // `fill` blocks on a socket the engine writes to once a second, so
    // these reads pace themselves. The cap is there so a container that
    // stops mid-test fails the suite rather than hanging it.
    var sample: ?Sample = null;
    var cpu: ?f64 = null;
    var tries: usize = 0;
    while (cpu == null and tries < 8) : (tries += 1) {
        if (try stream.latest(arena)) |got| {
            sample = got;
            cpu = got.cpuPercent();
        }
        if (stream.ended()) break;
    }

    const s = sample orelse return error.SkipZigTest;
    try testing.expect(s.memoryBytes() > 0);
    try testing.expect(s.cpu_stats.online_cpus > 0);

    // The figure the panel draws, from a real pair of readings.
    const percent = cpu orelse {
        std.debug.print("no comparable sample after {d} reads\n", .{tries});
        return error.NoCpuFigure;
    };
    try testing.expect(percent >= 0);
    // A container cannot use more than the machine has.
    try testing.expect(percent <= @as(f64, @floatFromInt(s.cpu_stats.online_cpus)) * 100.0 + 1);
}
