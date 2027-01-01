// SPDX-License-Identifier: MIT

//! Tests for `src/view/commands.zig`.

const std = @import("std");
const melocal = @import("melocal");
const zui = @import("zui");
const subject = melocal.view.commands;

const count = subject.count;

const table = subject.table;

const Name = subject.Name;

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
