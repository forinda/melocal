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
