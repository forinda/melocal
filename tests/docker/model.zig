// SPDX-License-Identifier: MIT

//! Tests for `src/docker/model.zig`.

const std = @import("std");
const melocal = @import("melocal");
const Client = melocal.docker.Client;
const subject = melocal.docker.model;

const Container = subject.Container;
const Image = subject.Image;
const parse_options = subject.parse_options;

const DependsOn = subject.DependsOn;
const VolumeList = subject.VolumeList;

const Network = subject.Network;

const testing = std.testing;

/// Real replies from the engine this was written against, with project,
/// image and path names replaced: the tests want the shapes, not the
/// machine's private work.
const fixture = struct {
    const containers_new = @embedFile("testdata/containers-1.51.json");
    const containers_old = @embedFile("testdata/containers-1.40.json");
    const images = @embedFile("testdata/images-1.51.json");
    const volumes = @embedFile("testdata/volumes-1.51.json");
    const networks = @embedFile("testdata/networks-1.51.json");
};

fn decode(comptime T: type, arena: std.mem.Allocator, json: []const u8) !T {
    return std.json.parseFromSliceLeaky(T, arena, json, parse_options);
}

test "containers decode, and carry their Compose project" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cs = try decode([]const Container, arena, fixture.containers_new);
    try testing.expectEqual(@as(usize, 3), cs.len);

    // A container started on its own: no project, and running.
    try testing.expectEqualStrings("shop2-minio", cs[0].name());
    try testing.expectEqual(@as(?[]const u8, null), cs[0].project());
    try testing.expect(cs[0].isRunning());

    // One of a Compose project, stopped.
    try testing.expectEqualStrings("shop", cs[1].project().?);
    try testing.expectEqualStrings("seaweedfs", cs[1].service().?);
    try testing.expect(!cs[1].isRunning());
    try testing.expect(cs[1].composeFile() != null);
    try testing.expect(!cs[1].isOneOff());

    // Mounts keep volume and bind apart, which [E7]'s delete rules need.
    for (cs) |c| for (c.Mounts) |m| try testing.expect(m.isVolume() != m.isBind());
}

test "depends_on: Compose's service:condition:restart, and the ways it can be empty" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cs = try decode([]const Container, arena, fixture.containers_new);

    // From the real label: "jaeger:service_healthy:false".
    var it = cs[2].dependsOn();
    const first = it.next().?;
    try testing.expectEqualStrings("jaeger", first.service);
    try testing.expectEqualStrings("service_healthy", first.condition);
    try testing.expect(!first.restart);
    try testing.expectEqual(@as(?DependsOn.Entry, null), it.next());

    // A container with no such label depends on nothing.
    var none = cs[0].dependsOn();
    try testing.expectEqual(@as(?DependsOn.Entry, null), none.next());

    // Several, and the shapes that should not produce an entry.
    var many: DependsOn = .{ .rest = "db:service_healthy:true, cache:service_started:false,,redis" };
    const a = many.next().?;
    try testing.expectEqualStrings("db", a.service);
    try testing.expect(a.restart);
    const b = many.next().?;
    try testing.expectEqualStrings("cache", b.service);
    try testing.expect(!b.restart);
    // The empty field is skipped; a bare name still names a service.
    const c = many.next().?;
    try testing.expectEqualStrings("redis", c.service);
    try testing.expectEqualStrings("", c.condition);
    try testing.expectEqual(@as(?DependsOn.Entry, null), many.next());
}

test "images, volumes and networks decode, with the flags cleanup needs" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const is = try decode([]const Image, arena, fixture.images);
    try testing.expect(is.len > 0);
    for (is) |i| {
        try testing.expect(i.Id.len > 0);
        _ = i.isDangling();
    }

    const vs = try decode(VolumeList, arena, fixture.volumes);
    try testing.expect(vs.Volumes.len > 0);
    // The fixture was taken from a machine with 220 volumes, most of them
    // anonymous, so at least one must be recognised as such.
    var anonymous: usize = 0;
    for (vs.Volumes) |v| {
        try testing.expect(v.Name.len > 0);
        if (v.isAnonymous()) anonymous += 1;
    }
    try testing.expect(anonymous > 0);

    const ns = try decode([]const Network, arena, fixture.networks);
    try testing.expect(ns.len > 0);
    for (ns) |n| try testing.expect(n.Id.len > 0);
}

test "an older engine's reply decodes, and a newer one's extra fields are ignored" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1.40 sends fewer fields: no ImageManifestDescriptor, no GwPriority,
    // no EnableIPv4. The defaults have to carry it.
    const old = try decode([]const Container, arena, fixture.containers_old);
    try testing.expectEqual(@as(usize, 1), old.len);
    try testing.expectEqualStrings("old-engine-db", old[0].name());
    try testing.expectEqualStrings("legacy", old[0].project().?);
    try testing.expectEqual(@as(u16, 5432), old[0].Ports[0].PublicPort.?);
    // Not sent by 1.40, and not required by us.
    try testing.expectEqual(@as(?[]const u8, null), old[0].composeFile());

    // And the reverse: fields we have never heard of do not stop a decode.
    const invented =
        \\[{"Id":"abc","Names":["/x"],"State":"running","SomethingNew":{"deep":[1,2,3]},"AlsoNew":"yes"}]
    ;
    const new = try decode([]const Container, arena, invented);
    try testing.expectEqualStrings("x", new[0].name());
    try testing.expect(new[0].isRunning());
}

test "a reply missing a field we require is an error, not a zero" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Id is the one field with no default: a container without one
    // cannot be a node, so silently accepting "" would put a ghost on
    // the map.
    try testing.expectError(error.MissingField, decode(
        []const Container,
        arena,
        \\[{"Names":["/no-id"],"State":"running"}]
        ,
    ));

    // Wrong types are caught too.
    try testing.expectError(error.UnexpectedToken, decode(
        []const Container,
        arena,
        \\[{"Id":42}]
        ,
    ));
}
