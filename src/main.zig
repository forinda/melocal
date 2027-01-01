// SPDX-License-Identifier: MIT

//! melocal: everything running on this machine, Docker and Kubernetes
//! together, as one live map you can act on.
//!
//! This file is the entry point and nothing else. The screen lives in
//! `view/App.zig`; the layout the rest grows into is in
//! `docs/architecture.md`.
//!
//! `zig build run` (Linux, Wayland).

const std = @import("std");
const zui = @import("zui");
const App = @import("view/App.zig");

/// zui logs every Wayland message at `debug`; keep the terminal quiet.
pub const std_options: std.Options = .{ .log_level = .info };

pub fn main(init: std.process.Init) !void {
    var ui = zui.Ui.init(init.gpa);
    defer ui.deinit();

    var window = try zui.Window.openFromEnv(init.gpa, init.environ_map, "melocal", null);
    defer window.close();

    var app: App = .init(init.gpa, init.io, init.environ_map);
    defer app.deinit();
    app.attachStore(&ui);

    try ui.run(init.io, &window, &app, App.build);
}

test {
    std.testing.refAllDecls(@This());
    _ = App;
    _ = @import("view/commands.zig");
    _ = @import("store/settings.zig");
    _ = @import("store/metrics.zig");
    _ = @import("store/activity.zig");
    _ = @import("graph/model.zig");
    _ = @import("graph/Graph.zig");
    _ = @import("graph/docker.zig");
    _ = @import("docker/Client.zig");
    _ = @import("docker/model.zig");
    _ = @import("docker/ports.zig");
    _ = @import("docker/chunks.zig");
    _ = @import("docker/stream.zig");
    _ = @import("docker/events.zig");
    _ = @import("docker/stats.zig");
    _ = @import("docker/logs.zig");
}
