// SPDX-License-Identifier: MIT

//! The Docker Engine API over its unix socket (#13).
//!
//! `std.http.Client` looks like the answer and is not: its `connectUnix`
//! cannot be referenced in Zig 0.17.0, because `ConnectUnixError` names
//! `std.posix.SocketError` and `std.posix.ConnectError`, neither of which
//! exists any more, so the file fails to compile the moment you call it.
//! Upstream bug; nothing to do here but go around it.
//!
//! So the transport is `Io.net.UnixAddress.connect`, and the parsing is
//! still std's: `std.http.Reader` reads the head and the body, chunked
//! transfer encoding included, and `Response.Head.parse` reads the
//! status and headers. What is left for this file is what is Docker's
//! own: finding the socket, negotiating an API version, writing the
//! request line, and capping what a reply may cost us.
//!
//! Access to the Docker daemon is root access on the host
//! (https://docs.docker.com/engine/security/protect-access/). It stays in
//! this process, over the socket the user can already reach. Nothing
//! listens on a port.

const std = @import("std");
const Io = std.Io;

const Client = @This();

/// The socket Docker listens on when `DOCKER_HOST` says nothing.
pub const default_socket = "/var/run/docker.sock";

/// The newest API version this code is written against. The engine
/// usually offers a higher one; we ask for the highest both accept, so a
/// newer engine does not start returning fields we do not expect.
pub const api_max: Version = .{ .major = 1, .minor = 51 };

/// A reply larger than this is refused rather than allocated. A list of
/// containers on a busy machine is tens of kilobytes; 64 MiB is already
/// far past anything legitimate.
pub const body_max: Io.Limit = .limited(64 << 20);

/// Headers are read into this; Docker's are small.
const head_buffer_len = 16 << 10;

/// An API version, as Docker writes it: "1.57".
pub const Version = struct {
    major: u16,
    minor: u16,

    pub fn parse(text: []const u8) error{BadVersion}!Version {
        const dot = std.mem.indexOfScalar(u8, text, '.') orelse return error.BadVersion;
        return .{
            .major = std.fmt.parseInt(u16, text[0..dot], 10) catch return error.BadVersion,
            .minor = std.fmt.parseInt(u16, text[dot + 1 ..], 10) catch return error.BadVersion,
        };
    }

    pub fn order(a: Version, b: Version) std.math.Order {
        return if (a.major != b.major)
            std.math.order(a.major, b.major)
        else
            std.math.order(a.minor, b.minor);
    }

    pub fn format(v: Version, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{d}.{d}", .{ v.major, v.minor });
    }
};

/// What `/version` says, keeping only what the UI and the negotiation need.
pub const Info = struct {
    Version: []const u8 = "",
    ApiVersion: []const u8 = "",
    MinAPIVersion: []const u8 = "",
    Os: []const u8 = "",
    Arch: []const u8 = "",
};

/// Why a request could not be made, separated from why it failed, because
/// these are the ones the UI has something useful to say about.
pub const ConnectError = error{
    /// `DOCKER_HOST` names a transport we do not support yet (#45).
    UnsupportedDockerHost,
    /// No socket at that path: the engine is not running, or not here.
    EngineNotRunning,
    /// The socket is there but this user may not open it, which usually
    /// means they are not in the `docker` group.
    EnginePermissionDenied,
    /// The engine and this code share no API version.
    EngineTooOld,
};

gpa: std.mem.Allocator,
io: Io,
/// Owned by the caller of `init` through `environ`, or a literal.
socket_path: []const u8,
/// Pinned by `connect`, then used for every request.
api: Version = api_max,

/// `environ` is read for `DOCKER_HOST` only, and not retained.
pub fn init(gpa: std.mem.Allocator, io: Io, environ: *const std.process.Environ.Map) ConnectError!Client {
    return .{
        .gpa = gpa,
        .io = io,
        .socket_path = try socketFromEnv(environ.get("DOCKER_HOST")),
    };
}

pub fn deinit(c: *Client) void {
    c.* = undefined;
}

/// The socket path a `DOCKER_HOST` value names.
///
/// Only unix sockets are supported. A TCP or SSH engine is a real thing
/// people have, so it is named in the error rather than ignored: the
/// transport sits behind this one function, so adding it later is an
/// addition, not a rewrite.
pub fn socketFromEnv(docker_host: ?[]const u8) ConnectError![]const u8 {
    const host = docker_host orelse return default_socket;
    if (host.len == 0) return default_socket;
    if (std.mem.startsWith(u8, host, "unix://")) {
        const path = host["unix://".len..];
        return if (path.len == 0) default_socket else path;
    }
    // A bare path, which Docker also accepts.
    if (std.mem.startsWith(u8, host, "/")) return host;
    return error.UnsupportedDockerHost;
}

/// Reads `/version`, pins the API version both sides accept, and returns
/// what the engine said. The reply is allocated from `arena`.
pub fn connect(c: *Client, arena: std.mem.Allocator) !Info {
    const body = c.request(arena, .GET, "/version", null) catch |err| return switch (err) {
        error.FileNotFound, error.ConnectionRefused => error.EngineNotRunning,
        error.AccessDenied, error.PermissionDenied => error.EnginePermissionDenied,
        else => err,
    };

    const info = try std.json.parseFromSliceLeaky(Info, arena, body, .{ .ignore_unknown_fields = true });

    // The highest version both sides accept, never below the engine's floor.
    const theirs = try Version.parse(info.ApiVersion);
    const floor = Version.parse(info.MinAPIVersion) catch theirs;
    const pinned = if (theirs.order(api_max) == .lt) theirs else api_max;
    if (pinned.order(floor) == .lt) return error.EngineTooOld;
    c.api = pinned;

    return info;
}

/// One request against the pinned API version. The body is allocated from
/// `arena`; `body_max` caps it.
///
/// `payload` is sent as JSON when given. Long-lived streams (`/events`,
/// `/stats`, logs) do not belong here: they are #14 and #15, and they
/// hold the connection rather than reading it to the end.
pub fn request(
    c: *Client,
    arena: std.mem.Allocator,
    method: std.http.Method,
    path: []const u8,
    payload: ?[]const u8,
) ![]u8 {
    const address: Io.net.UnixAddress = try .init(c.socket_path);
    const stream = try address.connect(c.io);
    defer stream.close(c.io);

    // Send the request. Docker ignores Host, but HTTP/1.1 requires it.
    var out_buffer: [4 << 10]u8 = undefined;
    var stream_writer = stream.writer(c.io, &out_buffer);
    const w = &stream_writer.interface;
    try w.print("{t} /v{f}{s} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n", .{ method, c.api, path });
    if (payload) |p| {
        try w.print("Content-Type: application/json\r\nContent-Length: {d}\r\n\r\n", .{p.len});
        try w.writeAll(p);
    } else {
        try w.writeAll("\r\n");
    }
    try w.flush();

    // Read it back. std parses the head and the body; chunked included.
    var in_buffer: [head_buffer_len]u8 = undefined;
    var stream_reader = stream.reader(c.io, &in_buffer);
    var body_buffer: [16 << 10]u8 = undefined;
    var http_reader: std.http.Reader = .{
        .in = &stream_reader.interface,
        .interface = std.Io.Reader.fixed(&body_buffer),
        .state = .ready,
        .max_head_len = head_buffer_len,
    };

    const head_bytes = try http_reader.receiveHead();
    const head = try std.http.Client.Response.Head.parse(head_bytes);

    var transfer_buffer: [16 << 10]u8 = undefined;
    const body_reader = http_reader.bodyReader(&transfer_buffer, head.transfer_encoding, head.content_length);
    const body = try body_reader.allocRemaining(arena, body_max);

    if (head.status.class() != .success) {
        std.log.scoped(.docker).warn("{t} {s}: {d} {s}", .{
            method, path, @backingInt(head.status), body,
        });
        return error.EngineRefused;
    }
    return body;
}
