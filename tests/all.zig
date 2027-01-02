// SPDX-License-Identifier: MIT

//! Every test, in one root.
//!
//! The tests live here rather than beside the code they cover. A test
//! file mirrors its source: `tests/graph/Graph.zig` covers
//! `src/graph/Graph.zig`.
//!
//! A test reaches its subject through `subject`, and through the same
//! imports the source file uses, so what a test can see is what the rest
//! of the program can see. Anything a test drives has to be `pub`, which
//! is the cost of this layout and also a useful check: a test that needs
//! a private function is usually testing the wrong thing.

test {
    _ = @import("zui_list_clip.zig");
    _ = @import("docker/Client.zig");
    _ = @import("docker/chunks.zig");
    _ = @import("docker/events.zig");
    _ = @import("docker/logs.zig");
    _ = @import("docker/model.zig");
    _ = @import("docker/ports.zig");
    _ = @import("docker/stats.zig");

    _ = @import("graph/Graph.zig");
    _ = @import("graph/docker.zig");
    _ = @import("graph/infer.zig");
    _ = @import("graph/model.zig");

    _ = @import("store/activity.zig");
    _ = @import("store/dismissed.zig");
    _ = @import("store/metrics.zig");
    _ = @import("store/settings.zig");

    _ = @import("view/App.zig");
    _ = @import("view/commands.zig");
    _ = @import("view/parts/canvas.zig");
    _ = @import("view/parts/layout.zig");
    _ = @import("view/parts/status.zig");
    _ = @import("view/parts/table.zig");
    _ = @import("view/parts/filter.zig");
    _ = @import("view/parts/trace.zig");
    _ = @import("view/parts/views.zig");
    _ = @import("view/parts/chart.zig");
}
