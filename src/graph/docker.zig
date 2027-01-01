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

const testing = std.testing;

/// Recorded from a real engine: one container on two networks with two
/// named volumes, a read-only bind mount, two published ports and Compose
/// labels, plus one container with none of that. Captured from a
/// throwaway daemon rather than the machine's own, so the fixture has no
/// private project names in it.
const fixtures = struct {
    const containers = @embedFile("../docker/testdata/rich-containers-1.51.json");
    const networks = @embedFile("../docker/testdata/rich-networks-1.51.json");
    const volumes = @embedFile("../docker/testdata/rich-volumes-1.51.json");
    const images = @embedFile("../docker/testdata/rich-images-1.51.json");
};

const parse_options: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always };

/// The recorded replies, parsed. No engine is touched, which is what this
/// story asks for: the graph rules have to run in CI.
fn recorded(arena: std.mem.Allocator) !Listing {
    return .{
        .containers = try std.json.parseFromSliceLeaky([]const dockermodel.Container, arena, fixtures.containers, parse_options),
        .images = try std.json.parseFromSliceLeaky([]const dockermodel.Image, arena, fixtures.images, parse_options),
        .volumes = (try std.json.parseFromSliceLeaky(dockermodel.VolumeList, arena, fixtures.volumes, parse_options)).Volumes,
        .networks = try std.json.parseFromSliceLeaky([]const dockermodel.Network, arena, fixtures.networks, parse_options),
    };
}

/// The evidence on the edge from `from` to `to`, or null.
fn evidenceOf(g: *const Graph, from: []const u8, to: []const u8) ?[]const u8 {
    for (g.edges.items) |edge| {
        if (std.mem.eql(u8, edge.from, from) and std.mem.eql(u8, edge.to, to)) return edge.evidence;
    }
    return null;
}

fn nodeNamed(g: *const Graph, kind: []const u8, name: []const u8) ?*Graph.Node {
    for (g.nodes.items) |*node| {
        if (node.id.len == 0) continue;
        if (std.mem.eql(u8, node.kind, kind) and std.mem.eql(u8, node.name, name)) return node;
    }
    return null;
}

test "a recorded engine becomes nodes, with every kind present" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();

    try build(&g, "local", try recorded(arena_state.allocator()));

    // The containers, the things they are attached to, and the host ports
    // that reach them.
    try testing.expect(nodeNamed(&g, "container", "rich") != null);
    try testing.expect(nodeNamed(&g, "container", "bare") != null);
    try testing.expect(nodeNamed(&g, "volume", "shopdata") != null);
    try testing.expect(nodeNamed(&g, "volume", "shoplogs") != null);
    try testing.expect(nodeNamed(&g, "network", "front") != null);
    try testing.expect(nodeNamed(&g, "network", "back") != null);
    try testing.expect(nodeNamed(&g, "compose_project", "shop") != null);
    try testing.expect(nodeNamed(&g, "host_port", "18080/tcp") != null);
    try testing.expect(nodeNamed(&g, "host_port", "18443/tcp") != null);

    // A bind mount is its own kind, not a volume: see `linkMounts`.
    try testing.expect(nodeNamed(&g, "bind", "/srv/app/hostdir") != null);
    try testing.expect(nodeNamed(&g, "volume", "/srv/app/hostdir") == null);

    // The graph survives its source being freed.
    arena_state.deinit();
    arena_state = .init(gpa);
    try testing.expectEqualStrings("rich", nodeNamed(&g, "container", "rich").?.name);
}

test "a container on several networks joins each of them" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    try build(&g, "local", try recorded(arena_state.allocator()));

    const rich = nodeNamed(&g, "container", "rich").?;
    const front = nodeNamed(&g, "network", "front").?;
    const back = nodeNamed(&g, "network", "back").?;

    // Both, not whichever came first.
    const on_front = evidenceOf(&g, rich.id, front.id).?;
    const on_back = evidenceOf(&g, rich.id, back.id).?;
    try testing.expect(std.mem.startsWith(u8, on_front, "on front"));
    try testing.expect(std.mem.startsWith(u8, on_back, "on back"));

    // Exactly two, and no third invented from somewhere.
    var joins: usize = 0;
    for (g.edges.items) |edge| {
        if (std.mem.eql(u8, edge.from, rich.id) and edge.kind == .joins) joins += 1;
    }
    try testing.expectEqual(@as(usize, 2), joins);
}

test "a network a container claims but the engine did not list is skipped" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    try build(&g, "local", try recorded(arena_state.allocator()));

    // The recorded daemon ran with --bridge=none, so it has no bridge
    // network — and yet the container outside Compose still reports being
    // on one called "bridge", with an empty NetworkID. That is a real
    // reply from a real engine, and melocal has to survive it.
    //
    // The network is skipped rather than invented: a node made up from an
    // endpoint would be a network that does not exist, drawn as though it
    // did. The container is still there, with no network round it.
    const bare = nodeNamed(&g, "container", "bare").?;
    var joins: usize = 0;
    for (g.edges.items) |edge| {
        if (std.mem.eql(u8, edge.from, bare.id) and edge.kind == .joins) joins += 1;
    }
    try testing.expectEqual(@as(usize, 0), joins);
    try testing.expect(nodeNamed(&g, "network", "bridge") == null);
}

test "a named volume and a bind mount are told apart, because deleting them differs" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    try build(&g, "local", try recorded(arena_state.allocator()));

    const rich = nodeNamed(&g, "container", "rich").?;

    // A named volume: Docker owns the data, and [E7] may offer to remove
    // it.
    const data = nodeNamed(&g, "volume", "shopdata").?;
    try testing.expectEqualStrings("volume", data.kind);
    try testing.expectEqualStrings("mounts shopdata at /var/lib/data", evidenceOf(&g, rich.id, data.id).?);

    // A bind mount: a directory on the machine, which melocal must never
    // remove. A rule written for volumes cannot reach it, because it is
    // not the same kind of node.
    const bind = nodeNamed(&g, "bind", "/srv/app/hostdir").?;
    try testing.expectEqualStrings("bind", bind.kind);
    try testing.expectEqual(model.Engine.host, bind.engine);

    // And read-only is said, because it changes what an action would mean.
    try testing.expectEqualStrings(
        "binds /srv/app/hostdir at /etc/app (read-only)",
        evidenceOf(&g, rich.id, bind.id).?,
    );

    // Three mounts on one container, all of them linked.
    var mounts: usize = 0;
    for (g.edges.items) |edge| {
        if (std.mem.eql(u8, edge.from, rich.id) and edge.kind == .mounts) mounts += 1;
    }
    try testing.expectEqual(@as(usize, 3), mounts);

    // The container with no mounts has no mount edges, rather than an
    // edge to nothing.
    const bare = nodeNamed(&g, "container", "bare").?;
    for (g.edges.items) |edge| {
        if (std.mem.eql(u8, edge.from, bare.id)) try testing.expect(edge.kind != .mounts);
    }
}

test "a published port is one node per port, whatever Docker lists" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    try build(&g, "local", try recorded(arena_state.allocator()));

    // Docker lists a published port once per host address, so 18080
    // appears twice in the reply: for 0.0.0.0 and for ::. One node, one
    // edge, or the map shows the same port twice.
    var ports: usize = 0;
    var exposes: usize = 0;
    for (g.nodes.items) |node| {
        if (node.id.len == 0) continue;
        if (std.mem.eql(u8, node.kind, "host_port")) ports += 1;
    }
    for (g.edges.items) |edge| {
        if (edge.kind == .exposes) exposes += 1;
    }
    try testing.expectEqual(@as(usize, 2), ports);
    try testing.expectEqual(@as(usize, 2), exposes);

    const rich = nodeNamed(&g, "container", "rich").?;
    const http = nodeNamed(&g, "host_port", "18080/tcp").?;
    // The edge points from the port to the container, which is the
    // direction somebody reads it: "18080 gets you this".
    try testing.expectEqualStrings("published 18080->80/tcp", evidenceOf(&g, http.id, rich.id).?);
    try testing.expect(evidenceOf(&g, rich.id, http.id) == null);
}

test "Compose labels make a project that owns its containers" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    try build(&g, "local", try recorded(arena_state.allocator()));

    const project = nodeNamed(&g, "compose_project", "shop").?;
    const rich = nodeNamed(&g, "container", "rich").?;

    try testing.expectEqualStrings(
        "com.docker.compose.project=shop",
        evidenceOf(&g, project.id, rich.id).?,
    );
    // The container is in the project's group, so a map can box them.
    try testing.expectEqualStrings("shop", rich.group.?);

    var found: [8]*Graph.Node = undefined;
    try testing.expectEqual(@as(usize, 1), g.byGroup("shop", &found).len);

    // And the container outside Compose is in no project.
    try testing.expect(nodeNamed(&g, "container", "bare").?.group == null);
}

test "every declared link carries evidence a person can check" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    try build(&g, "local", try recorded(arena_state.allocator()));

    try testing.expect(g.edgeCount() > 0);
    for (g.edges.items) |edge| {
        // Everything here comes from what the engine states outright, so
        // none of it is a guess and all of it is drawn solid.
        try testing.expectEqual(model.Confidence.declared, edge.confidence);
        // And every one says why, because the UI shows this when a link
        // is clicked.
        try testing.expect(edge.evidence.len > 0);
        // The evidence names what was read, never a value that could hold
        // a secret: no label values, no environment.
        try testing.expect(std.mem.indexOf(u8, edge.evidence, "=") == null or
            std.mem.startsWith(u8, edge.evidence, "com.docker.compose."));
    }
}

test "depends_on links to the service, found through its layout key" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    const a = g.arena();

    // The recorded container depends on a service called "db" that is not
    // in the fixture, so nothing is drawn for it: an edge to something
    // absent is refused. Here is the same project with the db present.
    const web: dockermodel.Container = .{
        .Id = "web1",
        .Names = &.{"/shop-web-1"},
        .Image = "nginx",
        .ImageID = "sha256:img",
        .Command = "",
        .Created = 0,
        .Ports = &.{},
        .State = "running",
        .Status = "Up 2 minutes",
        .Mounts = &.{},
        .Labels = try labelsOf(a, &.{
            .{ dockermodel.compose.project, "shop" },
            .{ dockermodel.compose.service, "web" },
            .{ dockermodel.compose.depends_on, "db:service_healthy:false" },
        }),
    };
    const db: dockermodel.Container = .{
        .Id = "db1",
        .Names = &.{"/shop-db-1"},
        .Image = "postgres",
        .ImageID = "sha256:img",
        .Command = "",
        .Created = 0,
        .Ports = &.{},
        .State = "running",
        .Status = "Up 2 minutes",
        .Mounts = &.{},
        .Labels = try labelsOf(a, &.{
            .{ dockermodel.compose.project, "shop" },
            .{ dockermodel.compose.service, "db" },
        }),
    };

    try build(&g, "local", .{ .containers = &.{ web, db } });

    const from = nodeNamed(&g, "container", "shop-web-1").?;
    const to = nodeNamed(&g, "container", "shop-db-1").?;
    try testing.expectEqualStrings(
        "depends_on db (service_healthy)",
        evidenceOf(&g, from.id, to.id).?,
    );

    // The dependency is on the service, not on that container: replacing
    // db with a new container of the same service keeps the link, which
    // is what finding it through the layout key buys.
    var found: [8]*Graph.Node = undefined;
    const service = g.byLayoutKey("local//compose_service/shop_db", &found);
    try testing.expectEqual(@as(usize, 1), service.len);
    try testing.expectEqualStrings(to.id, service[0].id);
}

fn labelsOf(a: std.mem.Allocator, pairs: []const [2][]const u8) !dockermodel.Labels {
    var labels: dockermodel.Labels = .{};
    for (pairs) |pair| try labels.map.put(a, pair[0], pair[1]);
    return labels;
}

test "a container's state becomes a status somebody would act on" {
    const gpa = testing.allocator;

    const cases = [_]struct { state: []const u8, text: []const u8, want: model.Status }{
        .{ .state = "running", .text = "Up 3 hours", .want = .ok },
        .{ .state = "created", .text = "Created", .want = .pending },
        .{ .state = "restarting", .text = "Restarting (1)", .want = .pending },
        .{ .state = "paused", .text = "Up 3 hours (Paused)", .want = .warning },
        .{ .state = "dead", .text = "Dead", .want = .failed },
        // A job that finished is not a fault. Most machines have dozens of
        // these and colouring them all red makes the colour useless.
        .{ .state = "exited", .text = "Exited (0) 2 days ago", .want = .stopped },
        // A non-zero exit is.
        .{ .state = "exited", .text = "Exited (137) 5 minutes ago", .want = .failed },
    };

    for (cases) |case| {
        var g: Graph = .init(gpa);
        defer g.deinit();

        const container: dockermodel.Container = .{
            .Id = "c1",
            .Names = &.{"/thing"},
            .Image = "x",
            .ImageID = "sha256:x",
            .Command = "",
            .Created = 0,
            .Ports = &.{},
            .State = case.state,
            .Status = case.text,
            .Mounts = &.{},
        };
        try build(&g, "local", .{ .containers = &.{container} });

        const node = nodeNamed(&g, "container", "thing").?;
        try testing.expectEqual(case.want, node.status);
        // A reason is given exactly when there is something wrong to
        // explain, and it is the engine's own words.
        if (case.want == .failed or case.want == .warning) {
            try testing.expectEqualStrings(case.text, node.reason.?);
        } else {
            try testing.expect(node.reason == null);
        }
    }
}
