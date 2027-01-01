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
