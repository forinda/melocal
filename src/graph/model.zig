// SPDX-License-Identifier: MIT

//! The nodes and links the map is drawn from (#17).
//!
//! Docker and Kubernetes both feed one set of these, so search, filters
//! and actions work the same way on both and nothing downstream has to
//! ask which engine a thing came from.
//!
//! ## Why `id` and `layout_key` are separate
//!
//! `id` is the engine's own, and it changes when a resource is replaced:
//! `docker compose up` on a changed service destroys a container and
//! makes another, and a Deployment rolling forward replaces every pod.
//! Position on the map belongs to the *workload*, not to the instance, so
//! a node keyed by `id` would jump across the screen every time something
//! was redeployed — exactly when somebody is watching it most closely.
//!
//! `layout_key` is built from what owns the thing, so the replacement
//! lands where the original was.
//!
//! ## Who owns the strings
//!
//! Every `[]const u8` in a `Node` or an `Edge` is owned by the arena of
//! the snapshot it belongs to, and is valid exactly as long as that
//! snapshot. Nothing here points into a Docker reply, a JSON buffer or a
//! label map: a snapshot is built by copying into its arena, and dropped
//! whole. See `Graph`.

const std = @import("std");

pub const Engine = enum { docker, kubernetes, host };

/// What a thing is doing. `missing` is for something another resource
/// refers to that is not there, such as a named volume no container
/// mounts or a Service with no endpoints.
pub const Status = enum {
    ok,
    pending,
    warning,
    failed,
    stopped,
    missing,
    unknown,

    /// Whether this is worth drawing attention to.
    pub fn isBad(s: Status) bool {
        return switch (s) {
            .failed, .missing => true,
            .warning => true,
            .ok, .pending, .stopped, .unknown => false,
        };
    }
};

/// How much melocal actually knows about a link.
///
/// This is shown, not hidden: an inferred link is a guess from an
/// environment variable's name and may be wrong, and a map that draws it
/// the same as a declared one teaches people to trust a guess.
pub const Confidence = enum {
    /// The engine says so: a Compose `depends_on`, a mount, a network.
    declared,
    /// melocal worked it out, and could be wrong.
    inferred,
    /// Seen happening.
    observed,
};

pub const EdgeKind = enum {
    exposes,
    routes,
    owns,
    mounts,
    uses,
    joins,
    runs_on,
    calls,
};

pub const StringMap = std.json.ArrayHashMap([]const u8);

/// What a `layout_key` is built from.
///
/// Every field is about the *owner*, never the instance. A container's
/// own name or id must not reach this, or the key stops being stable
/// across replacement, which is the whole point of it.
pub const Owner = struct {
    context: []const u8,
    /// Kubernetes namespaces; empty for Docker, which has none.
    namespace: []const u8 = "",
    /// "deployment", "compose_service", "container"...
    kind: []const u8,
    name: []const u8,

    /// Writes the key as `context/namespace/kind/name`.
    ///
    /// Slashes in the parts are replaced, so a name containing one cannot
    /// make two different owners share a key.
    pub fn format(o: Owner, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try writePart(w, o.context);
        try w.writeByte('/');
        try writePart(w, o.namespace);
        try w.writeByte('/');
        try writePart(w, o.kind);
        try w.writeByte('/');
        try writePart(w, o.name);
    }

    fn writePart(w: *std.Io.Writer, part: []const u8) std.Io.Writer.Error!void {
        for (part) |c| try w.writeByte(if (c == '/') '_' else c);
    }

    /// The key in `arena`, owned by it.
    pub fn key(o: Owner, arena: std.mem.Allocator) ![]const u8 {
        return std.fmt.allocPrint(arena, "{f}", .{o});
    }
};

pub const Node = struct {
    /// The engine's own id. Changes when the resource is replaced.
    id: []const u8,
    /// Stable across replacement: `context/namespace/owner kind/owner
    /// name`. Two containers of one Compose service, one replacing the
    /// other, share this and differ in `id`.
    layout_key: []const u8,
    engine: Engine,
    context: []const u8,
    /// container, volume, Pod, Service, port...
    kind: []const u8,
    name: []const u8,
    /// What it is drawn inside: a Compose project, a namespace.
    group: ?[]const u8 = null,
    status: Status = .unknown,
    /// A plain sentence when `status` is not ok. Never an error payload
    /// or anything read from the resource itself.
    reason: ?[]const u8 = null,
    labels: ?StringMap = null,
};

pub const Edge = struct {
    /// A node id, not a layout key: an edge is between the things that
    /// exist now.
    from: []const u8,
    to: []const u8,
    kind: EdgeKind,
    confidence: Confidence,
    /// Why melocal drew this, in a few words a person can check: "env
    /// DATABASE_URL", "depends_on", "mounts /var/lib/data".
    ///
    /// **The name of the evidence, never its value.** `DATABASE_URL`'s
    /// value is a connection string with a password in it, and this text
    /// is shown in the window and may be copied into an issue. #19 reads
    /// environment variables to infer links and must write only which
    /// variable it read.
    evidence: []const u8 = "",
};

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
