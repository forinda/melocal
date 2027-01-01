// SPDX-License-Identifier: MIT

//! The app's state and its screen.
//!
//! zui is immediate mode: `screen` is built from this state every frame,
//! and events come back as `Msg` values for `update`. The only state so
//! far is whether the Docker engine answered (#13); the graph is #17.

const std = @import("std");
const zui = @import("zui");
const Docker = @import("../docker/Client.zig");

const App = @This();

/// How long to wait before trying an engine that did not answer again.
const retry_ms = 3_000;

/// What the engine said, flattened to one line so that nothing here
/// borrows a request's arena.
pub const Engine = struct {
    up: bool = false,
    /// "Docker 29.10.2 · API 1.51 · linux/amd64", or why it is not there.
    buf: [192]u8 = undefined,
    len: usize = 0,

    pub fn text(e: *const Engine) []const u8 {
        return e.buf[0..e.len];
    }

    fn say(e: *Engine, up: bool, comptime fmt: []const u8, args: anytype) void {
        e.up = up;
        const written = std.fmt.bufPrint(&e.buf, fmt, args) catch e.buf[0..];
        e.len = written.len;
    }
};

gpa: std.mem.Allocator,
io: std.Io,
docker: Docker,
engine: Engine = .{},
/// Set while the engine is down, so the retry is armed only once.
retry: ?zui.Sources.Timer = null,

pub const Msg = enum { retry_now };

/// The builder bound to this app.
pub const Ui = zui.builder.Ui(App);

pub fn init(gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) App {
    var app: App = .{
        .gpa = gpa,
        .io = io,
        .docker = Docker.init(gpa, io, environ) catch |err| {
            var a: App = .{ .gpa = gpa, .io = io, .docker = undefined };
            a.engine.say(false, "{s}", .{reason(err)});
            return a;
        },
    };
    app.connect();
    return app;
}

pub fn deinit(app: *App) void {
    if (app.engine.len != 0 or app.engine.up) app.docker.deinit();
    app.* = undefined;
}

/// Asks the engine who it is, and records the answer either way. Called
/// at startup and on every retry; safe to call repeatedly.
pub fn connect(app: *App) void {
    var arena_state: std.heap.ArenaAllocator = .init(app.gpa);
    defer arena_state.deinit();

    const info = app.docker.connect(arena_state.allocator()) catch |err| {
        app.engine.say(false, "{s}", .{reason(err)});
        return;
    };

    app.engine.say(true, "Docker {s} · API {f} · {s}/{s}", .{
        info.Version, app.docker.api, info.Os, info.Arch,
    });
}

/// What to tell the user, rather than the error's name. Each of these is
/// something they can act on.
fn reason(err: anyerror) []const u8 {
    return switch (err) {
        error.EngineNotRunning => "Docker is not running, or its socket is somewhere else.",
        error.EnginePermissionDenied => "The Docker socket is there, but this user may not open it. Being in the 'docker' group is what that usually means.",
        error.UnsupportedDockerHost => "DOCKER_HOST names a transport melocal does not speak yet. Only unix sockets for now.",
        error.EngineTooOld => "This Docker engine and melocal share no API version.",
        else => "Docker did not answer.",
    };
}

pub fn update(app: *App, msg: Msg) void {
    switch (msg) {
        .retry_now => app.connect(),
    }
}

fn screen(app: *const App, ui: *Ui) void {
    const root = ui.root().set(.padding, .all(.xl)).set(.gap, .md);
    const title = ui.label("melocal").set(.role, .title);
    const status = ui.label(app.engine.text());

    // Two mounts rather than one, because a label and a button are
    // different types and zui has no conditional child. Retrying by hand
    // sits beside the automatic retry, because someone who has just
    // started their engine should not have to wait out the timer.
    if (app.engine.up) {
        _ = root.mount(.{
            title,
            status,
            ui.label("Docker and Kubernetes as one live map. Nothing is drawn yet."),
        });
    } else {
        _ = root.mount(.{
            title,
            status,
            ui.button("Try again").set(.kind, .primary).on(.click, .retry_now),
        });
    }
}

pub fn build(app: *App, f: *zui.Ui.Frame) !void {
    f.title = "melocal";

    // Retry while the engine is down, and stop once it answers. Frames
    // built by hand have no sources; then there is nothing to arm.
    if (f.sources) |sources| {
        if (app.engine.up) {
            if (app.retry) |t| {
                sources.removeTimer(t);
                app.retry = null;
            }
        } else if (app.retry == null) {
            app.retry = sources.addTimer(retry_ms, true) catch null;
        }
    }
    if (app.retry) |t| for (f.timers) |fired| {
        if (fired == t) app.connect();
    };

    try zui.builder.render(f, app, screen);
}

const testing = std.testing;

test "the window opens, names itself and is accessible" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();

    var w: zui.headless.Window = try .open(gpa, 800, 600, 1);
    defer w.close();

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();

    var app = init(gpa, testing.io, &env);
    defer app.deinit();

    try ui.run(testing.io, &w, &app, build);

    var audit = try zui.testing.audit(gpa, .fromUi(&ui, w.bitmap()));
    defer audit.deinit();
    try audit.expectAccessible(.{});
}

test "an engine that is not there is explained, not named" {
    const gpa = testing.allocator;

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("DOCKER_HOST", "unix:///definitely/not/a/socket");

    var app = init(gpa, testing.io, &env);
    defer app.deinit();

    try testing.expect(!app.engine.up);
    try testing.expect(app.engine.text().len > 0);
    // The message says what to do about it, not which Zig error it was.
    try testing.expect(std.mem.indexOf(u8, app.engine.text(), "Error") == null);
    try testing.expect(std.mem.indexOf(u8, app.engine.text(), "error.") == null);
}

test "a transport we do not speak is refused with a message" {
    const gpa = testing.allocator;

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("DOCKER_HOST", "tcp://127.0.0.1:2375");

    var app = init(gpa, testing.io, &env);
    defer app.deinit();

    try testing.expect(!app.engine.up);
    try testing.expect(std.mem.indexOf(u8, app.engine.text(), "unix sockets") != null);
}

test "with no engine the screen offers a retry, and it can be pressed" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();

    var w: zui.headless.Window = try .open(gpa, 800, 600, 1);
    defer w.close();

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("DOCKER_HOST", "unix:///definitely/not/a/socket");

    var app = init(gpa, testing.io, &env);
    defer app.deinit();
    try ui.run(testing.io, &w, &app, build);

    // The reason is on screen, not only in the state.
    _ = try zui.testing.Finder.of(&ui).one(.{ .label_contains = "not running" });

    const again = try zui.testing.Finder.of(&ui).one(.{ .role = .button, .label = "Try again" });
    zui.testing.click(&w, again);
    try ui.run(testing.io, &w, &app, build);

    // Still down, and still offering to try: the press changed nothing
    // but did not break anything either.
    try testing.expect(!app.engine.up);
    _ = try zui.testing.Finder.of(&ui).one(.{ .role = .button, .label = "Try again" });
}

test "against the engine on this machine, its version reaches the screen" {
    const gpa = testing.allocator;
    std.Io.Dir.accessAbsolute(testing.io, Docker.default_socket, .{}) catch return error.SkipZigTest;

    var ui = zui.Ui.init(gpa);
    defer ui.deinit();

    var w: zui.headless.Window = try .open(gpa, 800, 600, 1);
    defer w.close();

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();

    var app = init(gpa, testing.io, &env);
    defer app.deinit();
    if (!app.engine.up) return error.SkipZigTest; // not in the docker group

    try ui.run(testing.io, &w, &app, build);

    // "API " rather than "Docker ", which the placeholder line also has.
    const line = try zui.testing.Finder.of(&ui).one(.{ .label_contains = "API " });
    try testing.expect(std.mem.startsWith(u8, line.label, "Docker "));
    try testing.expect(std.mem.indexOf(u8, line.label, "linux") != null);

    // Up, so nothing is asking to be retried.
    try testing.expectError(error.NoNode, zui.testing.Finder.of(&ui).one(.{ .role = .button, .label = "Try again" }));
}
