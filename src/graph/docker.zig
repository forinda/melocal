// SPDX-License-Identifier: MIT

//! Turns what the Docker client read into nodes and links (#18).
//!
//! Every link here is **declared**: the engine states it outright, in a
//! published port, a mount, a network attachment or a Compose label. None
//! of it is a guess, so all of it is drawn solid. Inferring links from
//! environment variables is #19, and those are marked `.inferred` so a
//! guess never looks like a fact.
//!
//! ## Why ids are prefixed
//!
//! A volume's id is its name and a host port's id is a number, so without
//! a prefix a volume called `80` and the host port 80 would collide. Every
//! node id here is `kind:thing`, which also makes an edge readable on its
//! own: `port:18080/tcp -> container:9f2b44`.

const std = @import("std");

const dockermodel = @import("../docker/model.zig");
const Graph = @import("Graph.zig");
const model = @import("model.zig");

pub const Error = Graph.Error || error{NoSuchNode};

/// Everything one relist read.
pub const Listing = struct {
    containers: []const dockermodel.Container,
    images: []const dockermodel.Image = &.{},
    volumes: []const dockermodel.Volume = &.{},
    networks: []const dockermodel.Network = &.{},
};

/// Builds a snapshot. The graph owns every string afterwards, so the
/// replies may be thrown away.
pub fn build(g: *Graph, context: []const u8, listing: Listing) Error!void {
    const a = g.arena();

    // Volumes and networks first: a container links to them, and an edge
    // needs both its ends before it can be drawn.
    for (listing.volumes) |volume| try addVolume(g, a, context, volume);
    for (listing.networks) |network| try addNetwork(g, a, context, network);
    for (listing.images) |image| try addImage(g, a, context, image);

    for (listing.containers) |container| try addContainer(g, a, context, container);

    // Then what joins them, once every node exists.
    for (listing.containers) |container| try linkContainer(g, a, context, container);
}

fn addVolume(g: *Graph, a: std.mem.Allocator, context: []const u8, volume: dockermodel.Volume) Error!void {
    const owner: model.Owner = .{ .context = context, .kind = "volume", .name = volume.Name };
    try g.add(.{
        .id = try std.fmt.allocPrint(a, "volume:{s}", .{volume.Name}),
        .layout_key = try owner.key(a),
        .engine = .docker,
        .context = context,
        .kind = "volume",
        .name = volume.Name,
        .status = .ok,
        .labels = volume.Labels,
    });
}

fn addNetwork(g: *Graph, a: std.mem.Allocator, context: []const u8, network: dockermodel.Network) Error!void {
    const owner: model.Owner = .{ .context = context, .kind = "network", .name = network.Name };
    try g.add(.{
        .id = try std.fmt.allocPrint(a, "network:{s}", .{network.Id}),
        .layout_key = try owner.key(a),
        .engine = .docker,
        .context = context,
        .kind = "network",
        .name = network.Name,
        .status = .ok,
        .labels = network.Labels,
    });
}

fn addImage(g: *Graph, a: std.mem.Allocator, context: []const u8, image: dockermodel.Image) Error!void {
    const name = imageName(image);
    const owner: model.Owner = .{ .context = context, .kind = "image", .name = name };
    try g.add(.{
        .id = try std.fmt.allocPrint(a, "image:{s}", .{image.Id}),
        .layout_key = try owner.key(a),
        .engine = .docker,
        .context = context,
        .kind = "image",
        .name = name,
        // A dangling image is not broken, only unreferenced: it is what
        // `docker image prune` is for, and drawing it as a fault would
        // make most machines look on fire.
        .status = .ok,
        .labels = image.Labels,
    });
}

fn imageName(image: dockermodel.Image) []const u8 {
    if (image.RepoTags) |tags| {
        for (tags) |tag| {
            if (!std.mem.eql(u8, tag, "<none>:<none>")) return tag;
        }
    }
    return image.Id;
}

fn addContainer(g: *Graph, a: std.mem.Allocator, context: []const u8, container: dockermodel.Container) Error!void {
    // A Compose service's containers share a layout key, so one replacing
    // another lands in the same place. A container outside Compose is its
    // own owner, keyed by name: `docker run --name web` twice, with a
    // removal between, keeps its place too.
    const owner: model.Owner = if (container.project()) |project| .{
        .context = context,
        .kind = "compose_service",
        .name = try std.fmt.allocPrint(a, "{s}/{s}", .{ project, container.service() orelse container.name() }),
    } else .{
        .context = context,
        .kind = "container",
        .name = container.name(),
    };

    try g.add(.{
        .id = try std.fmt.allocPrint(a, "container:{s}", .{container.Id}),
        .layout_key = try owner.key(a),
        .engine = .docker,
        .context = context,
        .kind = "container",
        .name = container.name(),
        .group = container.project(),
        .status = status(container),
        .reason = reason(container),
        .labels = container.Labels,
    });

    // The project itself is a node, so a map can draw a box round its
    // services. Added once, when its first container is seen.
    if (container.project()) |project| {
        const project_id = try std.fmt.allocPrint(a, "project:{s}", .{project});
        if (g.byId(project_id) == null) {
            const project_owner: model.Owner = .{ .context = context, .kind = "compose_project", .name = project };
            try g.add(.{
                .id = project_id,
                .layout_key = try project_owner.key(a),
                .engine = .docker,
                .context = context,
                .kind = "compose_project",
                .name = project,
                .status = .ok,
            });
        }
    }
}

fn status(container: dockermodel.Container) model.Status {
    if (std.mem.eql(u8, container.State, "running")) return .ok;
    if (std.mem.eql(u8, container.State, "restarting")) return .pending;
    if (std.mem.eql(u8, container.State, "created")) return .pending;
    if (std.mem.eql(u8, container.State, "paused")) return .warning;
    if (std.mem.eql(u8, container.State, "removing")) return .pending;
    if (std.mem.eql(u8, container.State, "dead")) return .failed;
    if (std.mem.eql(u8, container.State, "exited")) {
        // An exit of 0 is a job that finished, which most one-off
        // containers are. Only a non-zero exit is a failure, and Docker
        // puts it in the status text.
        if (std.mem.indexOf(u8, container.Status, "(0)") != null) return .stopped;
        if (std.mem.indexOf(u8, container.Status, "Exited (") != null) return .failed;
        return .stopped;
    }
    return .unknown;
}

fn reason(container: dockermodel.Container) ?[]const u8 {
    return switch (status(container)) {
        .failed, .warning => container.Status,
        else => null,
    };
}

fn linkContainer(g: *Graph, a: std.mem.Allocator, context: []const u8, container: dockermodel.Container) Error!void {
    const from = try std.fmt.allocPrint(a, "container:{s}", .{container.Id});

    try linkPorts(g, a, context, container, from);
    try linkNetworks(g, a, container, from);
    try linkMounts(g, a, context, container, from);
    try linkImage(g, a, container, from);
    try linkProject(g, a, container, from);
    try linkDependsOn(g, a, context, container, from);
}

/// A host port is a node of its own, because a port is what somebody
/// types into a browser and the first thing they look for.
fn linkPorts(g: *Graph, a: std.mem.Allocator, context: []const u8, container: dockermodel.Container, from: []const u8) Error!void {
    for (container.Ports) |port| {
        const public = port.PublicPort orelse continue;

        // Docker lists one entry per host address, so 0.0.0.0 and :: give
        // the same published port twice. One node, one edge.
        const id = try std.fmt.allocPrint(a, "port:{d}/{s}", .{ public, port.Type });
        if (g.byId(id) == null) {
            const owner: model.Owner = .{
                .context = context,
                .kind = "host_port",
                .name = try std.fmt.allocPrint(a, "{d}/{s}", .{ public, port.Type }),
            };
            try g.add(.{
                .id = id,
                .layout_key = try owner.key(a),
                .engine = .host,
                .context = context,
                .kind = "host_port",
                .name = try std.fmt.allocPrint(a, "{d}/{s}", .{ public, port.Type }),
                .status = if (container.isRunning()) .ok else .stopped,
            });
        } else {
            continue;
        }

        try g.link(.{
            .from = id,
            .to = from,
            .kind = .exposes,
            .confidence = .declared,
            .evidence = try std.fmt.allocPrint(a, "published {d}->{d}/{s}", .{ public, port.PrivatePort, port.Type }),
        });
    }
}

fn linkNetworks(g: *Graph, a: std.mem.Allocator, container: dockermodel.Container, from: []const u8) Error!void {
    const settings = container.NetworkSettings orelse return;
    const networks = settings.Networks orelse return;

    var it = networks.map.iterator();
    while (it.next()) |entry| {
        const endpoint = entry.value_ptr.*;
        const to = try std.fmt.allocPrint(a, "network:{s}", .{endpoint.NetworkID});
        // A network the list did not mention is skipped rather than
        // invented: `link` would refuse it anyway.
        if (g.byId(to) == null) continue;

        try g.link(.{
            .from = from,
            .to = to,
            .kind = .joins,
            .confidence = .declared,
            .evidence = if (endpoint.IPAddress.len > 0)
                try std.fmt.allocPrint(a, "on {s} as {s}", .{ entry.key_ptr.*, endpoint.IPAddress })
            else
                try std.fmt.allocPrint(a, "on {s}", .{entry.key_ptr.*}),
        });
    }
}

/// A named volume and a bind mount are different nodes, not one kind with
/// a flag.
///
/// [E7]'s delete rules differ between them and must not be able to
/// confuse the two: removing a named volume destroys data Docker owns,
/// while a bind mount is a directory on the host that melocal must never
/// touch. Making them different kinds means a rule written for one cannot
/// silently apply to the other.
fn linkMounts(g: *Graph, a: std.mem.Allocator, context: []const u8, container: dockermodel.Container, from: []const u8) Error!void {
    for (container.Mounts) |mount| {
        if (mount.isVolume()) {
            const to = try std.fmt.allocPrint(a, "volume:{s}", .{mount.Name});
            if (g.byId(to) == null) continue;
            try g.link(.{
                .from = from,
                .to = to,
                .kind = .mounts,
                .confidence = .declared,
                .evidence = try std.fmt.allocPrint(a, "mounts {s} at {s}{s}", .{
                    mount.Name, mount.Destination, if (mount.RW) "" else " (read-only)",
                }),
            });
            continue;
        }

        if (!mount.isBind()) continue;

        // A bind mount's node is the host path, which is what somebody
        // needs to see: "this container is serving that directory".
        const to = try std.fmt.allocPrint(a, "bind:{s}", .{mount.Source});
        if (g.byId(to) == null) {
            const owner: model.Owner = .{ .context = context, .kind = "bind", .name = mount.Source };
            try g.add(.{
                .id = to,
                .layout_key = try owner.key(a),
                .engine = .host,
                .context = context,
                .kind = "bind",
                .name = mount.Source,
                .status = .ok,
            });
        }

        try g.link(.{
            .from = from,
            .to = to,
            .kind = .mounts,
            .confidence = .declared,
            .evidence = try std.fmt.allocPrint(a, "binds {s} at {s}{s}", .{
                mount.Source, mount.Destination, if (mount.RW) "" else " (read-only)",
            }),
        });
    }
}

fn linkImage(g: *Graph, a: std.mem.Allocator, container: dockermodel.Container, from: []const u8) Error!void {
    const to = try std.fmt.allocPrint(a, "image:{s}", .{container.ImageID});
    if (g.byId(to) == null) return;
    try g.link(.{
        .from = from,
        .to = to,
        .kind = .uses,
        .confidence = .declared,
        .evidence = try std.fmt.allocPrint(a, "image {s}", .{container.Image}),
    });
}

fn linkProject(g: *Graph, a: std.mem.Allocator, container: dockermodel.Container, from: []const u8) Error!void {
    const project = container.project() orelse return;
    const project_id = try std.fmt.allocPrint(a, "project:{s}", .{project});
    if (g.byId(project_id) == null) return;
    try g.link(.{
        .from = project_id,
        .to = from,
        .kind = .owns,
        .confidence = .declared,
        .evidence = try std.fmt.allocPrint(a, "{s}={s}", .{ dockermodel.compose.project, project }),
    });
}

/// Compose's `depends_on`, which names services rather than containers:
/// the edge goes to whichever container is that service now.
fn linkDependsOn(g: *Graph, a: std.mem.Allocator, context: []const u8, container: dockermodel.Container, from: []const u8) Error!void {
    const project = container.project() orelse return;

    var it = container.dependsOn();
    while (it.next()) |entry| {
        // The service is found through its layout key, which is what a
        // layout key is for: the dependency is on the service, not on the
        // container that happens to be it this minute.
        const owner: model.Owner = .{
            .context = context,
            .kind = "compose_service",
            .name = try std.fmt.allocPrint(a, "{s}/{s}", .{ project, entry.service }),
        };
        const key = try owner.key(a);

        var found: [8]*Graph.Node = undefined;
        const nodes = g.byLayoutKey(key, &found);
        for (nodes) |node| {
            if (std.mem.eql(u8, node.id, from)) continue;
            try g.link(.{
                .from = from,
                .to = node.id,
                .kind = .uses,
                .confidence = .declared,
                .evidence = if (entry.condition.len > 0)
                    try std.fmt.allocPrint(a, "depends_on {s} ({s})", .{ entry.service, entry.condition })
                else
                    try std.fmt.allocPrint(a, "depends_on {s}", .{entry.service}),
            });
        }
    }
}
