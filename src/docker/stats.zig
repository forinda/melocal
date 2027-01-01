// SPDX-License-Identifier: MIT

//! Container resource use (#16): `/containers/{id}/stats`.
//!
//! The numbers the engine sends are cumulative counters, not rates, so
//! every figure worth showing is a difference between two samples. The
//! engine helps by sending the previous sample alongside the current one
//! as `precpu_stats`, but on the **first** sample of a stream that
//! previous reading is zero, and treating it as real draws a container
//! that has been up for a week as though it just burned every core. That
//! first sample is `null` here rather than 100%.

const std = @import("std");

const Client = @import("Client.zig");
const model = @import("model.zig");
const Body = @import("stream.zig").Body;

/// One reading, as the engine sends it.
pub const Sample = struct {
    read: []const u8 = "",
    preread: []const u8 = "",
    cpu_stats: Cpu = .{},
    precpu_stats: Cpu = .{},
    memory_stats: Memory = .{},
    networks: ?std.json.ArrayHashMap(Network) = null,
    blkio_stats: Blkio = .{},
    pids_stats: Pids = .{},

    pub const Cpu = struct {
        cpu_usage: Usage = .{},
        system_cpu_usage: u64 = 0,
        online_cpus: u32 = 0,

        pub const Usage = struct {
            total_usage: u64 = 0,
            usage_in_kernelmode: u64 = 0,
            usage_in_usermode: u64 = 0,
        };
    };

    pub const Memory = struct {
        usage: u64 = 0,
        limit: u64 = 0,
        /// cgroup v2 reports page cache as `file`, v1 as `cache`. Docker
        /// takes it off the usage it shows, because cache is reclaimable
        /// and counting it makes every container look near its limit.
        stats: ?std.json.ArrayHashMap(u64) = null,

        fn cache(m: Memory) u64 {
            const s = m.stats orelse return 0;
            return s.map.get("file") orelse s.map.get("cache") orelse 0;
        }
    };

    pub const Network = struct {
        rx_bytes: u64 = 0,
        tx_bytes: u64 = 0,
        rx_packets: u64 = 0,
        tx_packets: u64 = 0,
        rx_dropped: u64 = 0,
        tx_dropped: u64 = 0,
        rx_errors: u64 = 0,
        tx_errors: u64 = 0,
    };

    pub const Blkio = struct {
        io_service_bytes_recursive: ?[]const Entry = null,

        pub const Entry = struct {
            major: u32 = 0,
            minor: u32 = 0,
            op: []const u8 = "",
            value: u64 = 0,
        };
    };

    pub const Pids = struct {
        current: u64 = 0,
    };

    /// What share of the host's CPUs this container used between the two
    /// readings, as Docker's own client computes it: 100 means one core
    /// fully busy, so a 12-core machine tops out near 1200.
    ///
    /// Null when there is nothing to compare against, which is the first
    /// sample of a stream. The caller draws nothing rather than a spike.
    pub fn cpuPercent(s: Sample) ?f64 {
        const now = s.cpu_stats.cpu_usage.total_usage;
        const before = s.precpu_stats.cpu_usage.total_usage;
        const system_now = s.cpu_stats.system_cpu_usage;
        const system_before = s.precpu_stats.system_cpu_usage;

        // A zero previous reading is the engine saying "no previous
        // reading", not "it used nothing".
        if (before == 0 or system_before == 0) return null;
        if (now < before or system_now <= system_before) return null;

        const used: f64 = @floatFromInt(now - before);
        const elapsed: f64 = @floatFromInt(system_now - system_before);
        if (elapsed == 0) return null;

        const cpus: f64 = @floatFromInt(@max(s.cpu_stats.online_cpus, 1));
        return used / elapsed * cpus * 100.0;
    }

    /// Memory in use, with reclaimable page cache taken off.
    pub fn memoryBytes(s: Sample) u64 {
        const usage = s.memory_stats.usage;
        return usage -| s.memory_stats.cache();
    }

    /// The share of its limit this container is using.
    ///
    /// Null when it has no limit of its own: the engine then reports the
    /// host's whole memory as the limit, and "6% of the machine" is not
    /// what anyone means by a container's memory percentage. `hasLimit`
    /// is why the panel says "no limit" instead of drawing a percentage
    /// of nothing.
    pub fn memoryPercent(s: Sample, host_memory: u64) ?f64 {
        if (!s.hasLimit(host_memory)) return null;
        const limit: f64 = @floatFromInt(s.memory_stats.limit);
        if (limit == 0) return null;
        return @as(f64, @floatFromInt(s.memoryBytes())) / limit * 100.0;
    }

    /// Whether a limit was actually set on this container. The engine
    /// reports the host's memory when none was, so anything at or above
    /// what the host has is no limit at all.
    pub fn hasLimit(s: Sample, host_memory: u64) bool {
        const limit = s.memory_stats.limit;
        if (limit == 0) return false;
        if (host_memory == 0) return true;
        return limit < host_memory;
    }

    /// Bytes in and out across every interface.
    pub fn network(s: Sample) Network {
        var total: Network = .{};
        const nets = s.networks orelse return total;
        var it = nets.map.iterator();
        while (it.next()) |entry| {
            const n = entry.value_ptr.*;
            total.rx_bytes += n.rx_bytes;
            total.tx_bytes += n.tx_bytes;
            total.rx_packets += n.rx_packets;
            total.tx_packets += n.tx_packets;
            total.rx_dropped += n.rx_dropped;
            total.tx_dropped += n.tx_dropped;
            total.rx_errors += n.rx_errors;
            total.tx_errors += n.tx_errors;
        }
        return total;
    }

    /// Bytes read from and written to disk, summed over every device.
    ///
    /// Empty on some cgroup v2 setups, where the engine reports no
    /// per-device figures at all; zero then means "not reported", which
    /// the UI should not dress up as "no disk activity".
    pub fn disk(s: Sample) Disk {
        var out: Disk = .{};
        const entries = s.blkio_stats.io_service_bytes_recursive orelse return out;
        out.reported = entries.len > 0;
        for (entries) |e| {
            if (std.ascii.eqlIgnoreCase(e.op, "read")) out.read_bytes += e.value;
            if (std.ascii.eqlIgnoreCase(e.op, "write")) out.write_bytes += e.value;
        }
        return out;
    }

    pub const Disk = struct {
        read_bytes: u64 = 0,
        write_bytes: u64 = 0,
        /// Whether the engine gave any figures; see `disk`.
        reported: bool = false,
    };
};

/// Everything a group of containers is using, for a Compose project's row.
pub const Total = struct {
    containers: usize = 0,
    /// Null when not one container in the group had a comparable sample.
    cpu_percent: ?f64 = null,
    memory_bytes: u64 = 0,
    /// Only the containers that actually have a limit, so a project of
    /// one limited and one unlimited container still shows a meaningful
    /// figure for the first.
    limit_bytes: u64 = 0,
    limited: usize = 0,
    rx_bytes: u64 = 0,
    tx_bytes: u64 = 0,

    pub fn add(t: *Total, s: Sample, host_memory: u64) void {
        t.containers += 1;
        if (s.cpuPercent()) |p| t.cpu_percent = (t.cpu_percent orelse 0) + p;
        t.memory_bytes += s.memoryBytes();
        if (s.hasLimit(host_memory)) {
            t.limit_bytes += s.memory_stats.limit;
            t.limited += 1;
        }
        const n = s.network();
        t.rx_bytes += n.rx_bytes;
        t.tx_bytes += n.tx_bytes;
    }
};

pub const parse_options: std.json.ParseOptions = .{
    .ignore_unknown_fields = true,
    .allocate = .alloc_always,
};

/// Reads one sample from a line of `/stats`.
pub fn parse(arena: std.mem.Allocator, line: []const u8) !Sample {
    return std.json.parseFromSliceLeaky(Sample, arena, line, parse_options);
}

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
