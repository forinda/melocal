// SPDX-License-Identifier: MIT

//! Tests for `src/docker/Client.zig`.

const std = @import("std");
const melocal = @import("melocal");
const subject = melocal.docker.Client;

const Version = subject.Version;
const api_max = subject.api_max;
const default_socket = subject.default_socket;

const init = subject.init;
const socketFromEnv = subject.socketFromEnv;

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
