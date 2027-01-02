// SPDX-License-Identifier: MIT

//! melocal's own modules, gathered so the tests can reach them.
//!
//! The tests live in `tests/`, outside `src/`, and a Zig module may only
//! import files under its own root. This file is that root: the tests
//! import it as `melocal` and reach everything through it, which also
//! means a test can only touch what is `pub`.

pub const docker = struct {
    pub const Client = @import("docker/Client.zig");
    pub const chunks = @import("docker/chunks.zig");
    pub const events = @import("docker/events.zig");
    pub const logs = @import("docker/logs.zig");
    pub const model = @import("docker/model.zig");
    pub const ports = @import("docker/ports.zig");
    pub const stats = @import("docker/stats.zig");
    pub const stream = @import("docker/stream.zig");
};

pub const graph = struct {
    pub const Graph = @import("graph/Graph.zig");
    pub const docker = @import("graph/docker.zig");
    pub const infer = @import("graph/infer.zig");
    pub const model = @import("graph/model.zig");
};

pub const store = struct {
    pub const activity = @import("store/activity.zig");
    pub const dismissed = @import("store/dismissed.zig");
    pub const metrics = @import("store/metrics.zig");
    pub const settings = @import("store/settings.zig");
};

pub const view = struct {
    pub const App = @import("view/App.zig");
    pub const commands = @import("view/commands.zig");
    pub const links = @import("view/parts/links.zig");
    pub const canvas = @import("view/parts/canvas.zig");
    pub const layout = @import("view/parts/layout.zig");
    pub const status = @import("view/parts/status.zig");
    pub const table = @import("view/parts/table.zig");
    pub const filter = @import("view/parts/filter.zig");
    pub const trace = @import("view/parts/trace.zig");
    pub const views = @import("view/parts/views.zig");
    pub const chart = @import("view/parts/chart.zig");
};
