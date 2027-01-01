// SPDX-License-Identifier: MIT

//! What the Engine API returns, as typed structs (#14).
//!
//! Field names are Docker's, in its own capitalisation, so that
//! `std.json` maps them without a rename table. `ignore_unknown_fields`
//! is on everywhere: the engine sends plenty we do not model, and a
//! newer one will send more.
//!
//! Every list here is read once per snapshot. Nothing in this file
//! follows a stream; events and stats are #15 and #16.

const std = @import("std");
const Client = @import("Client.zig");

/// Docker's Compose labels, which are what group the map.
pub const compose = struct {
    pub const project = "com.docker.compose.project";
    pub const service = "com.docker.compose.service";
    pub const depends_on = "com.docker.compose.depends_on";
    pub const config_files = "com.docker.compose.project.config_files";
    pub const working_dir = "com.docker.compose.project.working_dir";
    pub const container_number = "com.docker.compose.container-number";
    pub const oneoff = "com.docker.compose.oneoff";
};

/// A string map as `std.json` decodes one. Docker sends `null` for an
/// object with no entries, so this is always optional where it appears.
pub const Labels = std.json.ArrayHashMap([]const u8);

fn label(labels: ?Labels, key: []const u8) ?[]const u8 {
    const l = labels orelse return null;
    return l.map.get(key);
}

/// A published port, as the container list reports it.
///
/// The same container port appears once per host address it is bound to,
/// so `0.0.0.0` and `::` give two entries with the same `PublicPort`.
/// `ports.published` folds those together.
pub const Port = struct {
    IP: []const u8 = "",
    PrivatePort: u16 = 0,
    PublicPort: ?u16 = null,
    Type: []const u8 = "tcp",
};

/// Where a container's filesystem comes from.
///
/// `Type` is "volume" for a named volume and "bind" for a path on the
/// host. [E7] must not treat them alike: removing a container may remove
/// its anonymous volumes, and must never touch a bind mount's directory.
pub const Mount = struct {
    Type: []const u8 = "",
    Name: []const u8 = "",
    Source: []const u8 = "",
    Destination: []const u8 = "",
    Driver: []const u8 = "",
    Mode: []const u8 = "",
    RW: bool = true,
    Propagation: []const u8 = "",

    pub fn isBind(m: Mount) bool {
        return std.mem.eql(u8, m.Type, "bind");
    }

    pub fn isVolume(m: Mount) bool {
        return std.mem.eql(u8, m.Type, "volume");
    }
};

/// One network a container is joined to.
pub const Endpoint = struct {
    NetworkID: []const u8 = "",
    EndpointID: []const u8 = "",
    Gateway: []const u8 = "",
    IPAddress: []const u8 = "",
    MacAddress: []const u8 = "",
    /// The extra names this container answers to on this network. Only
    /// `/containers/{id}/json` reports these; the listing leaves them out.
    Aliases: ?[]const []const u8 = null,
    /// What Docker's own resolver answers for, which is the aliases plus
    /// the container's name and short id.
    DNSNames: ?[]const []const u8 = null,
};

pub const NetworkSettings = struct {
    Networks: ?std.json.ArrayHashMap(Endpoint) = null,
};

/// A container, as `/containers/json?all=true` lists it.
pub const Container = struct {
    Id: []const u8,
    Names: []const []const u8 = &.{},
    Image: []const u8 = "",
    ImageID: []const u8 = "",
    Command: []const u8 = "",
    Created: i64 = 0,
    Ports: []const Port = &.{},
    Labels: ?Labels = null,
    State: []const u8 = "",
    Status: []const u8 = "",
    Mounts: []const Mount = &.{},
    NetworkSettings: ?NetworkSettings = null,

    /// The name without Docker's leading slash. A container always has
    /// at least one name, but a reply that broke that rule would
    /// otherwise index out of bounds.
    pub fn name(c: Container) []const u8 {
        if (c.Names.len == 0) return c.Id;
        const n = c.Names[0];
        return if (std.mem.startsWith(u8, n, "/")) n[1..] else n;
    }

    /// The Compose project this belongs to, or null when it was started
    /// on its own. 19 of the 46 containers on the machine this was
    /// written on have no project, so this is the common case, not an
    /// edge one.
    pub fn project(c: Container) ?[]const u8 {
        return label(c.Labels, compose.project);
    }

    pub fn service(c: Container) ?[]const u8 {
        return label(c.Labels, compose.service);
    }

    /// The Compose file this project was started from. [E7] needs it to
    /// know whether Compose actions are possible at all: if the path is
    /// gone, only container-level actions are offered.
    pub fn composeFile(c: Container) ?[]const u8 {
        return label(c.Labels, compose.config_files);
    }

    /// A one-off container (`docker compose run`), which is in the
    /// project but is not one of its services.
    pub fn isOneOff(c: Container) bool {
        const v = label(c.Labels, compose.oneoff) orelse return false;
        return std.mem.eql(u8, v, "True") or std.mem.eql(u8, v, "true");
    }

    /// Whether the engine considers this running. "running" is the only
    /// state that counts; "restarting" is its own problem, and [E7] shows
    /// the last exit code rather than flickering.
    pub fn isRunning(c: Container) bool {
        return std.mem.eql(u8, c.State, "running");
    }

    /// The services this one waits for, as Compose wrote them.
    pub fn dependsOn(c: Container) DependsOn {
        return .{ .rest = label(c.Labels, compose.depends_on) orelse "" };
    }
};

/// Walks `com.docker.compose.depends_on`, which Compose writes as a
/// comma-separated list of `service:condition:restart`, for example
/// `jaeger:service_healthy:false`.
pub const DependsOn = struct {
    rest: []const u8,

    pub const Entry = struct {
        service: []const u8,
        /// "service_started", "service_healthy", "service_completed_successfully".
        condition: []const u8 = "",
        restart: bool = false,
    };

    pub fn next(it: *DependsOn) ?Entry {
        while (it.rest.len > 0) {
            const comma = std.mem.indexOfScalar(u8, it.rest, ',') orelse it.rest.len;
            const field = std.mem.trim(u8, it.rest[0..comma], " ");
            it.rest = if (comma == it.rest.len) "" else it.rest[comma + 1 ..];
            if (field.len == 0) continue;

            var parts = std.mem.splitScalar(u8, field, ':');
            const name = parts.next() orelse continue;
            if (name.len == 0) continue;
            const condition = parts.next() orelse "";
            const restart = parts.next() orelse "";
            return .{
                .service = name,
                .condition = condition,
                .restart = std.mem.eql(u8, restart, "true"),
            };
        }
        return null;
    }
};

/// An image, as `/images/json` lists it.
pub const Image = struct {
    Id: []const u8,
    ParentId: []const u8 = "",
    RepoTags: ?[]const []const u8 = null,
    RepoDigests: ?[]const []const u8 = null,
    Created: i64 = 0,
    Size: i64 = 0,
    SharedSize: i64 = -1,
    /// How many containers use it; -1 when the engine did not count.
    Containers: i64 = -1,
    Labels: ?Labels = null,

    /// An image with no tag left, usually because a newer one took its
    /// name. [E7]'s cleanup offers these first.
    pub fn isDangling(i: Image) bool {
        const tags = i.RepoTags orelse return true;
        if (tags.len == 0) return true;
        return tags.len == 1 and std.mem.eql(u8, tags[0], "<none>:<none>");
    }
};

/// A volume, as `/volumes` lists it.
///
/// Sizes are not here: the engine only counts them for `/system/df`,
/// which is the disk-cleanup story, not this one.
pub const Volume = struct {
    Name: []const u8,
    Driver: []const u8 = "",
    Mountpoint: []const u8 = "",
    CreatedAt: []const u8 = "",
    Scope: []const u8 = "",
    Labels: ?Labels = null,

    /// Created by Docker rather than named by a person: its name is a
    /// hash, and nothing refers to it by that name.
    pub fn isAnonymous(v: Volume) bool {
        return label(v.Labels, "com.docker.volume.anonymous") != null;
    }
};

/// `/volumes` answers with an object, not an array.
pub const VolumeList = struct {
    Volumes: []const Volume = &.{},
    Warnings: ?[]const []const u8 = null,
};

/// A network, as `/networks` lists it.
pub const Network = struct {
    Id: []const u8,
    Name: []const u8 = "",
    Driver: []const u8 = "",
    Scope: []const u8 = "",
    Created: []const u8 = "",
    Internal: bool = false,
    Attachable: bool = false,
    EnableIPv4: bool = true,
    EnableIPv6: bool = false,
    Labels: ?Labels = null,
};

/// A decoded list, kept beside the bytes it came from.
///
/// The raw JSON is what the side panel shows under "config": the engine
/// sends fields we do not model, and hiding them would make the panel
/// less useful than `docker inspect`, which is the thing it replaces.
pub fn Listing(comptime T: type) type {
    return struct {
        items: T,
        /// Borrowed from the arena the request was made with.
        raw: []const u8,
    };
}

pub const parse_options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };

fn list(comptime T: type, c: *Client, arena: std.mem.Allocator, path: []const u8) !Listing(T) {
    const raw = try c.request(arena, .GET, path, null);
    return .{
        .items = try std.json.parseFromSliceLeaky(T, arena, raw, parse_options),
        .raw = raw,
    };
}

/// Every container, stopped ones included: a stopped container is still
/// a node on the map, and its exit code is why someone opened the app.
pub fn containers(c: *Client, arena: std.mem.Allocator) !Listing([]const Container) {
    return list([]const Container, c, arena, "/containers/json?all=true");
}

pub fn images(c: *Client, arena: std.mem.Allocator) !Listing([]const Image) {
    return list([]const Image, c, arena, "/images/json");
}

pub fn volumes(c: *Client, arena: std.mem.Allocator) !Listing(VolumeList) {
    return list(VolumeList, c, arena, "/volumes");
}

pub fn networks(c: *Client, arena: std.mem.Allocator) !Listing([]const Network) {
    return list([]const Network, c, arena, "/networks");
}

/// What `/containers/{id}/json` says, cut down to the parts melocal
/// reads: the names a container answers to, and its environment.
///
/// The listing does not carry either, so inferring a link (#19) costs one
/// of these per container.
pub const Inspect = struct {
    Id: []const u8 = "",
    Name: []const u8 = "",
    Config: ContainerConfig = .{},
    NetworkSettings: ?NetworkSettings = null,

    pub const ContainerConfig = struct {
        /// Docker's own `NAME=value` lines.
        ///
        /// **A value here may be a password.** Nothing reads one without
        /// going through `graph/infer.zig`, which refuses a variable whose
        /// name says it holds a secret before the value is touched.
        Env: ?[]const []const u8 = null,
        Hostname: []const u8 = "",
    };

    /// The container's name without Docker's leading slash.
    pub fn name(i: Inspect) []const u8 {
        if (i.Name.len > 0 and i.Name[0] == '/') return i.Name[1..];
        return i.Name;
    }
};

/// Inspects one container. The id is written into the path, so it must be
/// an id the engine gave us, never anything a person typed.
pub fn inspect(c: *Client, arena: std.mem.Allocator, id: []const u8) !Inspect {
    if (!isHexId(id)) return error.BadContainerId;
    const path = try std.fmt.allocPrint(arena, "/containers/{s}/json", .{id});
    const raw = try c.request(arena, .GET, path, null);
    return std.json.parseFromSliceLeaky(Inspect, arena, raw, parse_options);
}

/// Whether this is a container id as the engine writes them.
///
/// The id goes into a request path, so anything else is refused rather
/// than sent: a name with a `../` or a `?` in it would reach another
/// endpoint entirely.
fn isHexId(id: []const u8) bool {
    if (id.len == 0 or id.len > 128) return false;
    for (id) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}
