// SPDX-License-Identifier: MIT

//! Tests for `src/graph/infer.zig`.

const std = @import("std");
const melocal = @import("melocal");
const Graph = melocal.graph.Graph;
const dockermodel = melocal.docker.model;
const subject = melocal.graph.infer;

const Variable = subject.Variable;
const host = subject.host;
const screened = subject.screened;
const target = subject.target;

const max_name = subject.max_name;
const max_value = subject.max_value;

const testing = std.testing;

test "a name that says secret is never read" {
    // The obvious ones.
    try testing.expect(screened("PASSWORD"));
    try testing.expect(screened("DB_PASSWORD"));
    try testing.expect(screened("POSTGRES_PASSWORD"));
    try testing.expect(screened("STRIPE_SECRET_KEY"));
    try testing.expect(screened("JWT_TOKEN"));
    try testing.expect(screened("AWS_SECRET_ACCESS_KEY"));
    try testing.expect(screened("API_KEY"));
    try testing.expect(screened("PRIVATE_KEY"));
    try testing.expect(screened("SESSION_COOKIE"));
    try testing.expect(screened("OAUTH_CLIENT_SECRET"));

    // Case does not matter: Compose files are written every way.
    try testing.expect(screened("password"));
    try testing.expect(screened("Db_Passwd"));
    try testing.expect(screened("pwd"));

    // And what is allowed through.
    try testing.expect(!screened("DATABASE_URL"));
    try testing.expect(!screened("REDIS_HOST"));
    try testing.expect(!screened("POSTGRES_HOST"));
    try testing.expect(!screened("AMQP_URL"));
    try testing.expect(!screened("ELASTICSEARCH_URL"));
    try testing.expect(!screened("PATH"));
}

test "screening is generous, and that costs a guess rather than a leak" {
    // `MONKEY_URL` is skipped for the "key" in it. That is the trade made
    // on purpose: the map loses one inferred line, and a value that turned
    // out to be a credential cannot reach the window.
    try testing.expect(screened("MONKEY_URL"));
    try testing.expect(screened("KEYCLOAK_URL"));
    try testing.expect(screened("ACCESS_POINT_URL"));

    // A name too long to judge is skipped rather than read.
    var long: [max_name + 1]u8 = undefined;
    @memset(&long, 'A');
    try testing.expect(screened(&long));
}

test "the host of a connection string, with the password dropped first" {
    try testing.expectEqualStrings("db", host("postgres://user:pw@db:5432/shop").?);
    try testing.expectEqualStrings("cache", host("http://cache/healthz").?);
    try testing.expectEqualStrings("db", host("db:5432").?);
    try testing.expectEqualStrings("redis", host("redis").?);
    try testing.expectEqualStrings("rabbit", host("amqp://guest:guest@rabbit:5672/").?);
    try testing.expectEqualStrings("minio", host("https://minio:9000/bucket?x=1").?);
    try testing.expectEqualStrings("api.internal", host("https://api.internal").?);

    // A password with an @ in it: the last @ ends the userinfo, so the
    // host is still right and the password is still never looked at.
    try testing.expectEqualStrings("db", host("postgres://user:p@ss@db:5432/shop").?);

    // A bare hostname with a trailing slash, and a scheme with no host.
    try testing.expectEqualStrings("web", host("http://web/").?);
}

test "what is not a host" {
    try testing.expect(host("") == null);
    try testing.expect(host("/var/run/docker.sock") == null);
    try testing.expect(host("true") != null); // A word is a possible name.

    // Addresses are not names: a guess about a number that changes on
    // every restart is not worth drawing.
    try testing.expect(host("127.0.0.1") == null);
    try testing.expect(host("10.0.0.5:5432") == null);
    try testing.expect(host("[::1]:6379") == null);

    // Things that cannot be hostnames.
    try testing.expect(host("a value with spaces") == null);
    try testing.expect(host("-leading-dash") == null);
    try testing.expect(host("trailing-dash-") == null);

    // Absurdly long values are not parsed.
    var long: [max_value + 1]u8 = undefined;
    @memset(&long, 'a');
    try testing.expect(host(&long) == null);
}

test "a variable is split but not judged" {
    const v: Variable = .parse("DATABASE_URL=postgres://db:5432/shop");
    try testing.expectEqualStrings("DATABASE_URL", v.name);
    try testing.expectEqualStrings("postgres://db:5432/shop", v.value);

    // A value with an = in it keeps it: only the first splits.
    const q: Variable = .parse("QUERY=a=b");
    try testing.expectEqualStrings("QUERY", q.name);
    try testing.expectEqualStrings("a=b", q.value);

    // Docker writes a variable with no value as the bare name.
    const bare: Variable = .parse("DEBUG");
    try testing.expectEqualStrings("DEBUG", bare.name);
    try testing.expectEqualStrings("", bare.value);
}

test "the only door to a value refuses a screened name" {
    const found = target("DATABASE_URL=postgres://user:pw@db:5432/shop").?;
    try testing.expectEqualStrings("DATABASE_URL", found.name);
    try testing.expectEqualStrings("db", found.host);

    // The value here names a host, and is still never parsed, because the
    // name said not to.
    try testing.expect(target("DB_PASSWORD=postgres://user:pw@db:5432/shop") == null);
    try testing.expect(target("PASSWORD=db") == null);

    // Nothing to point at.
    try testing.expect(target("PATH=/usr/local/bin:/usr/bin") == null);
    try testing.expect(target("DEBUG=true") != null); // "true" is a possible name; the match decides.
    try testing.expect(target("=orphan") == null);
}

// ---------------------------------------------------------------------
// Matching, and what must not match.

const graph_docker = melocal.graph.docker;
const graph_model = melocal.graph.model;

/// A container as the engine would report it in both calls: the listing
/// that becomes a node, and the inspect that carries its names and
/// environment.
const Fake = struct {
    id: []const u8,
    name: []const u8,
    project: ?[]const u8 = null,
    service: ?[]const u8 = null,
    networks: []const []const u8 = &.{"net1"},
    aliases: []const []const u8 = &.{},
    env: []const []const u8 = &.{},

    fn listed(f: Fake, a: std.mem.Allocator) !dockermodel.Container {
        var labels: dockermodel.Labels = .{};
        if (f.project) |p| try labels.map.put(a, dockermodel.compose.project, p);
        if (f.service) |s| try labels.map.put(a, dockermodel.compose.service, s);

        var names: std.ArrayList([]const u8) = .empty;
        try names.append(a, try std.fmt.allocPrint(a, "/{s}", .{f.name}));

        return .{
            .Id = f.id,
            .Names = names.items,
            .Image = "img",
            .ImageID = "sha256:img",
            .Command = "",
            .Created = 0,
            .Ports = &.{},
            .State = "running",
            .Status = "Up 1 minute",
            .Mounts = &.{},
            .Labels = if (f.project != null or f.service != null) labels else null,
            .NetworkSettings = try f.settings(a),
        };
    }

    fn inspected(f: Fake, a: std.mem.Allocator) !dockermodel.Inspect {
        return .{
            .Id = f.id,
            .Name = try std.fmt.allocPrint(a, "/{s}", .{f.name}),
            .Config = .{ .Env = f.env },
            .NetworkSettings = try f.settings(a),
        };
    }

    fn settings(f: Fake, a: std.mem.Allocator) !dockermodel.NetworkSettings {
        var nets: std.json.ArrayHashMap(dockermodel.Endpoint) = .{};
        for (f.networks) |net| {
            // The network's id is its name here, which is all the
            // matching needs: two containers share a network when the
            // ids match.
            try nets.map.put(a, net, .{
                .NetworkID = net,
                .Aliases = f.aliases,
                .DNSNames = f.aliases,
            });
        }
        return .{ .Networks = nets };
    }
};

/// Builds a graph from these containers and then infers links over it.
fn inferOver(g: *Graph, a: std.mem.Allocator, fakes: []const Fake, dismissed: subject.Dismissed) !void {
    var listed: std.ArrayList(dockermodel.Container) = .empty;
    var inspects: std.ArrayList(dockermodel.Inspect) = .empty;
    for (fakes) |f| {
        try listed.append(a, try f.listed(a));
        try inspects.append(a, try f.inspected(a));
    }
    var networks: std.ArrayList(dockermodel.Network) = .empty;
    for (fakes) |f| for (f.networks) |net| {
        for (networks.items) |had| {
            if (std.mem.eql(u8, had.Id, net)) break;
        } else try networks.append(a, .{ .Id = net, .Name = net });
    };

    try graph_docker.build(g, "local", .{ .containers = listed.items, .networks = networks.items });
    try subject.link(g, a, inspects.items, dismissed);
}

fn inferredBetween(g: *const Graph, from_name: []const u8, to_name: []const u8) ?[]const u8 {
    var from_id: []const u8 = "";
    var to_id: []const u8 = "";
    for (g.nodes.items) |node| {
        if (node.id.len == 0) continue;
        if (!std.mem.eql(u8, node.kind, "container")) continue;
        if (std.mem.eql(u8, node.name, from_name)) from_id = node.id;
        if (std.mem.eql(u8, node.name, to_name)) to_id = node.id;
    }
    for (g.edges.items) |edge| {
        if (edge.confidence != .inferred) continue;
        if (std.mem.eql(u8, edge.from, from_id) and std.mem.eql(u8, edge.to, to_id)) return edge.evidence;
    }
    return null;
}

fn countInferred(g: *const Graph) usize {
    var n: usize = 0;
    for (g.edges.items) |edge| n += @intFromBool(edge.confidence == .inferred);
    return n;
}

test "a variable naming another container draws a dashed link" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();

    // The link the story exists for: nothing in Docker says web needs db.
    try inferOver(&g, scratch.allocator(), &.{
        .{ .id = "aa", .name = "web", .env = &.{"DATABASE_URL=postgres://user:pw@db:5432/shop"} },
        .{ .id = "bb", .name = "db" },
    }, .none);

    const evidence = inferredBetween(&g, "web", "db").?;
    // The variable's name and the host it named. Never the value, which
    // here holds a password.
    try testing.expectEqualStrings("env DATABASE_URL names db", evidence);
    try testing.expect(std.mem.indexOf(u8, evidence, "pw") == null);
    try testing.expect(std.mem.indexOf(u8, evidence, "postgres://") == null);

    // Inferred, so the map draws it dashed and says it is a guess.
    for (g.edges.items) |edge| {
        if (std.mem.eql(u8, edge.evidence, evidence)) {
            try testing.expectEqual(graph_model.Confidence.inferred, edge.confidence);
        }
    }
}

test "a host with a port, a scheme or a URL around it is still matched" {
    const gpa = testing.allocator;
    const cases = [_][]const u8{
        "DATABASE_URL=postgres://user:pw@db:5432/shop",
        "DB_HOST=db",
        "DB_ADDR=db:5432",
        "CHECK_URL=http://db/healthz",
        "AMQP_URL=amqp://guest:guest@db:5672/",
        "ES_URL=https://db:9200/_cluster/health?pretty",
    };

    for (cases) |line| {
        var g: Graph = .init(gpa);
        defer g.deinit();
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();

        try inferOver(&g, scratch.allocator(), &.{
            .{ .id = "aa", .name = "web", .env = &.{line} },
            .{ .id = "bb", .name = "db" },
        }, .none);
        try testing.expect(inferredBetween(&g, "web", "db") != null);
    }
}

test "a value that merely contains a service name is not a link" {
    const gpa = testing.allocator;
    const cases = [_][]const u8{
        // The name as a substring of a longer host. Docker would not
        // resolve any of these to `db`.
        "DATABASE_URL=postgres://mydbhost:5432/shop",
        "DB_HOST=db.example.com",
        "OTHER=dbx",
        "NOTE=the db is over there",
        // A path, not a host.
        "SOCKET=/var/run/db/socket",
        // An address, which is a number that changes on every restart.
        "DB_ADDR=10.0.0.5:5432",
    };

    for (cases) |line| {
        var g: Graph = .init(gpa);
        defer g.deinit();
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();

        try inferOver(&g, scratch.allocator(), &.{
            .{ .id = "aa", .name = "web", .env = &.{line} },
            .{ .id = "bb", .name = "db" },
        }, .none);
        try testing.expect(inferredBetween(&g, "web", "db") == null);
        try testing.expectEqual(@as(usize, 0), countInferred(&g));
    }
}

test "a secret's value is never read, even when it names a container" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();

    // Every one of these values names `db` and would match. None is
    // parsed, because the name says it may hold a secret.
    try inferOver(&g, scratch.allocator(), &.{
        .{ .id = "aa", .name = "web", .env = &.{
            "DB_PASSWORD=postgres://user:hunter2@db:5432/shop",
            "STRIPE_SECRET_KEY=db",
            "JWT_TOKEN=http://db/token",
            "SESSION_COOKIE=db:6379",
        } },
        .{ .id = "bb", .name = "db" },
    }, .none);

    try testing.expectEqual(@as(usize, 0), countInferred(&g));

    // And nothing anywhere in the graph carries one of those values.
    for (g.edges.items) |edge| {
        try testing.expect(std.mem.indexOf(u8, edge.evidence, "hunter2") == null);
    }
}

test "a name only resolves between containers sharing a network" {
    const gpa = testing.allocator;

    {
        var g: Graph = .init(gpa);
        defer g.deinit();
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();

        // Two projects, each with a service called db. Without the shared
        // network rule, web would be drawn calling both, and on a machine
        // with a dozen projects the map becomes a cobweb.
        try inferOver(&g, scratch.allocator(), &.{
            .{ .id = "aa", .name = "shop-web-1", .project = "shop", .service = "web", .networks = &.{"shop_default"}, .env = &.{"DATABASE_URL=postgres://db:5432/shop"} },
            .{ .id = "bb", .name = "shop-db-1", .project = "shop", .service = "db", .networks = &.{"shop_default"}, .aliases = &.{"db"} },
            .{ .id = "cc", .name = "blog-db-1", .project = "blog", .service = "db", .networks = &.{"blog_default"}, .aliases = &.{"db"} },
        }, .none);

        try testing.expect(inferredBetween(&g, "shop-web-1", "shop-db-1") != null);
        // The other project's db answers to the same name and is not
        // reachable, so no line.
        try testing.expect(inferredBetween(&g, "shop-web-1", "blog-db-1") == null);
        try testing.expectEqual(@as(usize, 1), countInferred(&g));
    }

    {
        // On a shared network too, both are drawn, because Docker really
        // would resolve either.
        var g: Graph = .init(gpa);
        defer g.deinit();
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();

        try inferOver(&g, scratch.allocator(), &.{
            .{ .id = "aa", .name = "web", .networks = &.{"shared"}, .env = &.{"DB_HOST=db"} },
            .{ .id = "bb", .name = "db-one", .networks = &.{"shared"}, .aliases = &.{"db"} },
            .{ .id = "cc", .name = "db-two", .networks = &.{"shared"}, .aliases = &.{"db"} },
        }, .none);
        try testing.expectEqual(@as(usize, 2), countInferred(&g));
    }
}

test "a container naming itself is not drawn calling itself" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();

    // A container's own hostname in its own environment is ordinary.
    try inferOver(&g, scratch.allocator(), &.{
        .{ .id = "aa", .name = "web", .aliases = &.{"web"}, .env = &.{ "SELF=web", "PUBLIC_URL=http://web/" } },
    }, .none);

    try testing.expectEqual(@as(usize, 0), countInferred(&g));
}

test "a container answers to its aliases, not only its name" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();

    // Compose gives a container the service's name as an alias, which is
    // what anything else in the project writes in its environment.
    try inferOver(&g, scratch.allocator(), &.{
        .{ .id = "aa", .name = "shop-web-1", .project = "shop", .service = "web", .env = &.{"REDIS_URL=redis://cache:6379/0"} },
        .{ .id = "bb", .name = "shop-cache-1", .project = "shop", .service = "cache", .aliases = &.{ "cache", "redis" } },
    }, .none);

    try testing.expectEqualStrings(
        "env REDIS_URL names cache",
        inferredBetween(&g, "shop-web-1", "shop-cache-1").?,
    );
}

test "every name a container answers to is walked once" {
    const gpa = testing.allocator;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();

    const fake: Fake = .{ .id = "aa", .name = "shop-web-1", .networks = &.{ "front", "back" }, .aliases = &.{ "web", "www" } };
    var named = subject.namesOf(try fake.inspected(a));

    var seen: std.ArrayList([]const u8) = .empty;
    while (named.next()) |name| try seen.append(a, name);

    // Its own name, then per network the DNS names and the aliases. The
    // duplicates are left in: `link` keeps one candidate per container.
    try testing.expect(seen.items.len >= 3);
    var has_own = false;
    var has_alias = false;
    for (seen.items) |name| {
        if (std.mem.eql(u8, name, "shop-web-1")) has_own = true;
        if (std.mem.eql(u8, name, "www")) has_alias = true;
    }
    try testing.expect(has_own);
    try testing.expect(has_alias);
}

test "a dismissal outlives the container it was about" {
    const gpa = testing.allocator;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();

    // The same Compose service, before and after `compose up` replaced
    // it: a different container id, the same layout key.
    const key_before = try subject.dismissalKey(a, "local//compose_service/shop_web", "local//compose_service/shop_db", "DATABASE_URL");
    const key_after = try subject.dismissalKey(a, "local//compose_service/shop_web", "local//compose_service/shop_db", "DATABASE_URL");
    try testing.expectEqualStrings(key_before, key_after);

    // Keyed by id it would have forgotten here, which is the same as not
    // remembering at all: the guess would come back on the next deploy.
    try testing.expect(std.mem.indexOf(u8, key_before, "shop_db") != null);

    // A different variable between the same two is its own guess.
    const other = try subject.dismissalKey(a, "local//compose_service/shop_web", "local//compose_service/shop_db", "REDIS_URL");
    try testing.expect(!std.mem.eql(u8, key_before, other));

    // And the other direction is its own guess too.
    const reversed = try subject.dismissalKey(a, "local//compose_service/shop_db", "local//compose_service/shop_web", "DATABASE_URL");
    try testing.expect(!std.mem.eql(u8, key_before, reversed));
}

test "the window and the graph write the same dismissal key" {
    const gpa = testing.allocator;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();

    // Two callers, one format. If these ever drift, a dismissal stops
    // matching the guess it was for and silently does nothing.
    const from = "local//compose_service/shop_web";
    const to = "local//compose_service/shop_db";

    const allocated = try subject.dismissalKey(scratch.allocator(), from, to, "DATABASE_URL");
    var buf: [512]u8 = undefined;
    const written = try subject.writeDismissalKey(&buf, from, to, "DATABASE_URL");
    try testing.expectEqualStrings(allocated, written);

    // A buffer too small fails rather than writing half a key, which
    // would match the wrong link.
    var tiny: [8]u8 = undefined;
    try testing.expectError(error.WriteFailed, subject.writeDismissalKey(&tiny, from, to, "DATABASE_URL"));
}

test "the variable is read back out of the evidence the graph wrote" {
    // The window needs the variable's name to build a dismissal key, and
    // all it has is the evidence string.
    try testing.expectEqualStrings("DATABASE_URL", subject.variableOf("env DATABASE_URL names db"));
    try testing.expectEqualStrings("REDIS_URL", subject.variableOf("env REDIS_URL names cache"));

    // A declared link's evidence is not of that shape and comes back
    // whole rather than mangled.
    try testing.expectEqualStrings("depends_on db", subject.variableOf("depends_on db"));
    try testing.expectEqualStrings("published 80->80/tcp", subject.variableOf("published 80->80/tcp"));
}
