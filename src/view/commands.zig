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
    open_palette,
    quit,
};

pub const count = std.enums.values(Name).len;

/// What the table needs to know to say which commands can run.
pub const Context = struct {
    engine_up: bool,
    panel_open: bool,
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

const testing = std.testing;

test "the table covers every command, once" {
    var buf: [count]zui.Action = undefined;
    const acts = table(.{ .engine_up = true, .panel_open = false }, &buf);
    try testing.expectEqual(count, acts.len);

    // Every name is distinct: two commands under one name would make
    // dispatch ambiguous about which ran.
    for (acts, 0..) |a, i| {
        try testing.expect(a.name.len > 0);
        try testing.expect(a.label.len > 0);
        for (acts[i + 1 ..]) |b| try testing.expect(!std.mem.eql(u8, a.name, b.name));
    }
}

test "no two commands share a shortcut" {
    var buf: [count]zui.Action = undefined;
    const acts = table(.{ .engine_up = true, .panel_open = false }, &buf);

    // Two commands on one key is the kind of thing that is found by a
    // person pressing it and getting the wrong one.
    for (acts, 0..) |a, i| {
        const sa = a.shortcut orelse continue;
        for (acts[i + 1 ..]) |b| {
            const sb = b.shortcut orelse continue;
            const same = sa.key == sb.key and
                sa.mods.ctrl == sb.mods.ctrl and
                sa.mods.alt == sb.mods.alt and
                sa.mods.shift == sb.mods.shift and
                sa.mods.super == sb.mods.super;
            try testing.expect(!same);
        }
    }
}

test "what can be run follows the engine, and the panel's label follows the panel" {
    var buf: [count]zui.Action = undefined;

    const up = table(.{ .engine_up = true, .panel_open = true }, &buf);
    try testing.expect(!up[@backingInt(Name.reconnect)].enabled);
    try testing.expect(up[@backingInt(Name.refresh)].enabled);
    // A toggle says what it will do, not what the thing currently is.
    try testing.expectEqualStrings("Hide the detail panel", up[@backingInt(Name.toggle_panel)].label);

    const down = table(.{ .engine_up = false, .panel_open = false }, &buf);
    try testing.expect(down[@backingInt(Name.reconnect)].enabled);
    // Refreshing a dead engine would only fail, so it is not offered.
    try testing.expect(!down[@backingInt(Name.refresh)].enabled);
    try testing.expectEqualStrings("Show the detail panel", down[@backingInt(Name.toggle_panel)].label);

    // The palette and quitting work whatever the engine is doing: being
    // unable to reach Docker is no reason to be unable to leave.
    try testing.expect(down[@backingInt(Name.open_palette)].enabled);
    try testing.expect(down[@backingInt(Name.quit)].enabled);
}
