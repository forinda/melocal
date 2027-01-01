// SPDX-License-Identifier: MIT

//! Tests for `src/graph/docker.zig`.

const std = @import("std");
const melocal = @import("melocal");
const dockermodel = melocal.docker.model;
const Graph = melocal.graph.Graph;
const model = melocal.graph.model;
const subject = melocal.graph.docker;

const Listing = subject.Listing;
const build = subject.build;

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
