// SPDX-License-Identifier: MIT

//! Every command melocal can run, in one table (#11).
//!
//! A `zui.Action` is plain data: a name, a label, a shortcut, and whether
//! it can be run right now. zui's own `action.dispatch` collects the
//! shortcuts pressed, the palette rows chosen and the desktop's
//! activations, drops the disabled ones, and hands back each trigger once
//! whichever way it arrived. So a command added here reaches the palette,
//! its shortcut and a menu without being wired to any of them, which is
//! what this story asked for.
//!
//! The table is rebuilt each frame because `enabled` depends on what is
//! true now: reconnecting is not offered while the engine is answering,
//! and nothing that talks to an engine is offered while it is not.

const std = @import("std");
const zui = @import("zui");

/// What the app knows each command by. The order is the table's order, so
/// `dispatch` indices map straight onto it.
pub const Name = enum {
    reconnect,
    refresh,
    toggle_panel,
    toggle_view,
    toggle_problems,
    toggle_trace,
    open_palette,
    quit,
};

pub const count = std.enums.values(Name).len;

/// What the table needs to know to say which commands can run.
pub const Context = struct {
    engine_up: bool,
    panel_open: bool,
    showing_table: bool = false,
    problems_only: bool = false,
    tracing: bool = false,
    /// Nothing to trace from without a selection.
    has_selection: bool = false,
};

/// Fills `out` and returns it. The actions borrow nothing that does not
/// outlive the frame.
pub fn table(c: Context, out: *[count]zui.Action) []const zui.Action {
    out.* = .{
        .{
            .name = "engine.reconnect",
            .label = "Reconnect to the engine",
            .shortcut = .{ .key = .r, .mods = .{ .ctrl = true } },
            // Pointless while it is answering, and the palette should not
            // offer what would do nothing.
            .enabled = !c.engine_up,
        },
        .{
            .name = "engine.refresh",
            .label = "Refresh everything",
            .shortcut = .{ .key = .f5 },
            .enabled = c.engine_up,
        },
        .{
            .name = "panel.toggle",
            .label = if (c.panel_open) "Hide the detail panel" else "Show the detail panel",
            .shortcut = .{ .key = .b, .mods = .{ .ctrl = true } },
        },
        .{
            .name = "view.toggle",
            .label = if (c.showing_table) "Show the map" else "Show the table",
            .shortcut = .{ .key = .m, .mods = .{ .ctrl = true } },
        },
        .{
            .name = "view.problems",
            .label = if (c.problems_only) "Show everything again" else "Problems only",
            .shortcut = .{ .key = .e, .mods = .{ .ctrl = true } },
        },
        .{
            .name = "view.trace",
            .label = if (c.tracing) "Stop tracing" else "Trace what this touches",
            .shortcut = .{ .key = .t, .mods = .{ .ctrl = true } },
            // Tracing from nothing is nothing, and the palette should
            // not offer what would do nothing.
            .enabled = c.tracing or c.has_selection,
        },
        .{
            .name = "palette.open",
            .label = "Command palette",
            .shortcut = .{ .key = .p, .mods = .{ .ctrl = true } },
        },
        .{
            .name = "app.quit",
            .label = "Quit melocal",
            .shortcut = .{ .key = .q, .mods = .{ .ctrl = true } },
        },
    };
    return out;
}

/// The palette's rows, one per command, pointing at the table.
///
/// zui leaves a disabled action out of the palette entirely, rather than
/// greying it: with no engine, "Refresh everything" is not offered at
/// all. That is zui's call and a defensible one, but it means `enabled`
/// decides whether a command can be *found*, not just whether it can be
/// run, so it should turn on what is genuinely impossible now and not on
/// what merely looks untidy.
pub fn paletteItems(
    actions: []const zui.Action,
    out: *[count]zui.widgets.PaletteItem,
) []const zui.widgets.PaletteItem {
    for (actions, 0..) |*action, i| out[i] = .{ .action = action };
    return out[0..actions.len];
}
