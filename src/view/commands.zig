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
    toggle_rail,
    fold_all,
    open_all,
    toggle_view,
    toggle_problems,
    toggle_trace,
    save_view,
    rename_view,
    pin_selected,
    put_back,
    open_palette,
    quit,
};

pub const count = std.enums.values(Name).len;

/// What the table needs to know to say which commands can run.
pub const Context = struct {
    engine_up: bool,
    panel_open: bool,
    /// Whether the rail of controls is shown.
    rail_open: bool = true,
    showing_table: bool = false,
    problems_only: bool = false,
    tracing: bool = false,
    /// Nothing to trace from without a selection.
    has_selection: bool = false,
    /// Whether the view box holds a name worth saving under.
    can_save_view: bool = false,
    /// Whether a saved view is open, so renaming means something.
    view_open: bool = false,
    /// Whether the selected node is already pinned.
    pinned: bool = false,
    /// Whether the selected node has been dragged off its slot.
    moved: bool = false,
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
            .name = "rail.toggle",
            .label = if (c.rail_open) "Hide the controls" else "Show the controls",
            .shortcut = .{ .key = .j, .mods = .{ .ctrl = true } },
        },
        .{
            .name = "groups.fold",
            .label = "Fold every project",
        },
        .{
            .name = "groups.open",
            .label = "Open every project",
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
            .name = "view.save",
            .label = "Save this view",
            .shortcut = .{ .key = .s, .mods = .{ .ctrl = true } },
            // Without a name there is nothing to call it, and a view
            // called "" is one nobody can pick out of a list.
            .enabled = c.can_save_view,
        },
        .{
            .name = "view.rename",
            .label = "Rename the open view to what is in the box",
            .enabled = c.view_open and c.can_save_view,
        },
        .{
            .name = "node.pin",
            .label = if (c.pinned) "Unpin this" else "Pin this, so a filter keeps it",
            .shortcut = .{ .key = .p, .mods = .{ .ctrl = true, .shift = true } },
            .enabled = c.has_selection,
        },
        .{
            .name = "node.put_back",
            .label = "Put this back where it was laid out",
            .enabled = c.moved,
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
/// Points each palette row at its action.
///
/// A slice, not a fixed array: the saved views add a row each and
/// there is no fixed number of those.
pub fn paletteItems(
    actions: []const zui.Action,
    out: []zui.widgets.PaletteItem,
) []const zui.widgets.PaletteItem {
    const n = @min(actions.len, out.len);
    for (actions[0..n], 0..) |*action, i| out[i] = .{ .action = action };
    return out[0..n];
}
