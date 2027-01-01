// SPDX-License-Identifier: MIT

//! Tests for `src/graph/model.zig`.

const std = @import("std");
const melocal = @import("melocal");
const subject = melocal.graph.model;

const Owner = subject.Owner;
const Status = subject.Status;

const Node = subject.Node;

const testing = std.testing;

test "a layout key is built from the owner, so a replacement keeps its place" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A Deployment rolling forward: two pods, one replacing the other.
    // Different ids, because Kubernetes made two different pods.
    const owner: Owner = .{
        .context = "minikube",
        .namespace = "shop",
        .kind = "deployment",
        .name = "api",
    };
    const old: Node = .{
        .id = "pod-7c9f4d",
        .layout_key = try owner.key(arena),
        .engine = .kubernetes,
        .context = "minikube",
        .kind = "Pod",
        .name = "api-7c9f4d-xk2mn",
        .status = .stopped,
    };
    const new: Node = .{
        .id = "pod-8d1a22",
        .layout_key = try owner.key(arena),
        .engine = .kubernetes,
        .context = "minikube",
        .kind = "Pod",
        .name = "api-8d1a22-p4wzq",
        .status = .ok,
    };

    // The thing this story exists for: the node does not move.
    try testing.expectEqualStrings(old.layout_key, new.layout_key);
    try testing.expect(!std.mem.eql(u8, old.id, new.id));
    try testing.expectEqualStrings("minikube/shop/deployment/api", new.layout_key);
}

test "a recreated Compose container keeps its place too" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // This is the case melocal meets today: `docker compose up` on a
    // changed service destroys the container and makes another, with a
    // new id and a new name.
    const owner: Owner = .{
        .context = "local",
        .kind = "compose_service",
        .name = "shop/db",
    };
    const key = try owner.key(arena);

    // Docker has no namespaces, so that part is empty and the key still
    // has its four fields: a key with a variable number of parts would
    // be ambiguous to read or split.
    try testing.expectEqualStrings("local//compose_service/shop_db", key);

    const before: Node = .{ .id = "26ed251dd36a", .layout_key = key, .engine = .docker, .context = "local", .kind = "container", .name = "shop-db-1", .status = .ok };
    const after: Node = .{ .id = "9f2b44aa0c17", .layout_key = key, .engine = .docker, .context = "local", .kind = "container", .name = "shop-db-1", .status = .ok };
    try testing.expectEqualStrings(before.layout_key, after.layout_key);
}

test "a name with a slash cannot collide with another owner" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Without escaping, these two would both be "local//a/b/c": a
    // namespace named "a" owning "b/c" would share a key with no
    // namespace owning... something else. Two unrelated things sharing a
    // layout key means they are drawn in one place.
    const one: Owner = .{ .context = "local", .namespace = "", .kind = "a", .name = "b/c" };
    const two: Owner = .{ .context = "local", .namespace = "a", .kind = "b", .name = "c" };
    try testing.expect(!std.mem.eql(u8, try one.key(arena), try two.key(arena)));
    try testing.expectEqualStrings("local//a/b_c", try one.key(arena));
    try testing.expectEqualStrings("local/a/b/c", try two.key(arena));
}

test "what counts as bad is what the map should draw attention to" {
    try testing.expect(Status.failed.isBad());
    try testing.expect(Status.missing.isBad());
    try testing.expect(Status.warning.isBad());
    // A stopped container is not a problem: most machines have dozens,
    // and colouring them all as faults makes the colour useless.
    try testing.expect(!Status.stopped.isBad());
    try testing.expect(!Status.ok.isBad());
    try testing.expect(!Status.pending.isBad());
    try testing.expect(!Status.unknown.isBad());
}
