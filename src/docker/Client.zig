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

const testing = std.testing;

test "DOCKER_HOST: unix sockets are taken, other transports are named" {
    try testing.expectEqualStrings(default_socket, try socketFromEnv(null));
    try testing.expectEqualStrings(default_socket, try socketFromEnv(""));
    try testing.expectEqualStrings("/run/user/1000/docker.sock", try socketFromEnv("unix:///run/user/1000/docker.sock"));
    try testing.expectEqualStrings("/var/run/docker.sock", try socketFromEnv("/var/run/docker.sock"));

    // Real values people have, each refused by name rather than ignored.
    for ([_][]const u8{
        "tcp://127.0.0.1:2375",
        "ssh://me@build-box",
        "npipe:////./pipe/docker_engine",
        "fd://",
    }) |host| {
        try testing.expectError(error.UnsupportedDockerHost, socketFromEnv(host));
    }
}

test "version: parsed, ordered, and printed back" {
    try testing.expectEqual(Version{ .major = 1, .minor = 57 }, try Version.parse("1.57"));
    try testing.expectEqual(Version{ .major = 1, .minor = 40 }, try Version.parse("1.40"));

    try testing.expectError(error.BadVersion, Version.parse("1"));
    try testing.expectError(error.BadVersion, Version.parse(""));
    try testing.expectError(error.BadVersion, Version.parse("x.y"));

    // 1.9 is older than 1.40: compared as numbers, not as text.
    const old: Version = .{ .major = 1, .minor = 9 };
    const new: Version = .{ .major = 1, .minor = 40 };
    try testing.expectEqual(.lt, old.order(new));
    try testing.expectEqual(.gt, new.order(old));
    try testing.expectEqual(.eq, new.order(new));

    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("1.57", try std.fmt.bufPrint(&buf, "{f}", .{Version{ .major = 1, .minor = 57 }}));
}

test "version negotiation: the highest both sides accept" {
    const pick = struct {
        fn pick(engine: []const u8, floor: []const u8) !Version {
            const theirs = try Version.parse(engine);
            const min = try Version.parse(floor);
            const pinned = if (theirs.order(api_max) == .lt) theirs else api_max;
            if (pinned.order(min) == .lt) return error.EngineTooOld;
            return pinned;
        }
    }.pick;

    // This machine: Docker 29.10.2 offers 1.57 and accepts down to 1.40,
    // so we pin our own ceiling.
    try testing.expectEqual(api_max, try pick("1.57", "1.40"));

    // An engine older than our ceiling: we come down to meet it.
    try testing.expectEqual(Version{ .major = 1, .minor = 44 }, try pick("1.44", "1.24"));

    // An engine whose floor is above our ceiling: no shared version.
    try testing.expectError(error.EngineTooOld, pick("1.80", "1.70"));
}

test "against the engine on this machine, if there is one" {
    // Skips where there is no engine, so CI stays green without Docker.
    std.Io.Dir.accessAbsolute(testing.io, default_socket, .{}) catch return error.SkipZigTest;

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();

    var c = try init(testing.allocator, testing.io, &env);
    defer c.deinit();

    const info = c.connect(arena) catch |err| switch (err) {
        // Present but not ours to open: the user is not in the docker group.
        error.EnginePermissionDenied, error.EngineNotRunning => return error.SkipZigTest,
        else => return err,
    };

    try testing.expect(info.Version.len > 0);
    try testing.expectEqualStrings("linux", info.Os);

    // The pinned version is one both sides accept.
    const theirs = try Version.parse(info.ApiVersion);
    try testing.expect(c.api.order(theirs) != .gt);
    try testing.expect(c.api.order(try Version.parse(info.MinAPIVersion)) != .lt);

    // And it is usable: the pinned version is in the path of every request.
    const containers = try c.request(arena, .GET, "/containers/json?all=true", null);
    try testing.expect(containers.len > 0);
    try testing.expectEqual(@as(u8, '['), containers[0]);
}
