// SPDX-License-Identifier: MIT

//! The links panel: every link, and why the selected one is drawn.
//!
//! A part of the screen, in its own file. It is the same thing `App.zig`
//! builds inline — a function taking `*const App` and a builder, mounted
//! by whatever wants it — so a part can move out here whenever it has
//! grown enough to be worth naming, with nothing to rewire.
//!
//! `*const App` is zui's rule, not this file's: a screen describes and
//! never mutates. Anything to work out first happens in `App.build`.

const std = @import("std");
const zui = @import("zui");

const App = @import("../App.zig");
const Graph = @import("../../graph/Graph.zig");

const Ui = zui.builder.Ui(App);

/// Amber: a guess is marked as one wherever it appears, which is what
/// dashed lines will do on the map.
pub const guess_color: zui.Color = .hex(0xb45309);

pub fn panel(app: *const App, ui: *Ui) Ui.Of(.column) {
    const area = ui.column().set(.height, .grow).set(.padding, .all(.lg)).set(.gap, .sm);
    const heading = ui.label("Links").set(.role, .heading);

    const g = app.snapshot() orelse return area.mount(.{
        heading,
        ui.label("Nothing read from the engine yet."),
    });

    if (g.edgeCount() == 0) {
        return area.mount(.{
            heading,
            ui.label("Nothing on this machine is linked to anything else."),
        });
    }

    // The list keeps the selection itself and builds only the rows in
    // view, so a machine with thousands of links costs the same as one
    // with ten. It is also one Tab stop with the arrow keys working,
    // which a column of buttons would not be.
    return area.mount(.{
        heading,
        ui.list(g.edgeCount(), .selected_link, row)
            .set(.label, "Links between what is running")
            .set(.height, .grow),
        ui.separator(),
        evidence(app, ui, g),
    });
}

/// One link, as `from kind to`.
pub fn row(app: *const App, ui: *Ui, index: usize) Ui.Node {
    const g = app.snapshot() orelse return ui.label("").node();
    if (index >= g.edges.items.len) return ui.label("").node();
    const edge = g.edges.items[index];

    const from = g.byId(edge.from);
    const to = g.byId(edge.to);
    const text = ui.fmt("{s}{s} {t} {s}", .{
        // A guess is marked in the list too, not only once it is picked.
        if (edge.confidence == .inferred) "? " else "",
        if (from) |node| node.name else edge.from,
        edge.kind,
        if (to) |node| node.name else edge.to,
    });

    if (edge.confidence == .inferred) {
        return ui.label(text).set(.color, guess_color).node();
    }
    return ui.label(text).node();
}

/// What the selected link says about itself: the engine's own words for
/// why melocal drew it, so somebody can check rather than trust.
pub fn evidence(app: *const App, ui: *Ui, g: *const Graph) Ui.Of(.column) {
    const area = ui.column().set(.gap, .xs);
    if (app.selected_link >= g.edges.items.len) return area.mount(.{});
    const edge = g.edges.items[app.selected_link];

    // Two mounts, because a guess gets a way to say it is wrong and a
    // declared link does not, and zui has no conditional child.
    if (edge.confidence == .inferred) {
        return area.mount(.{
            ui.label("Why this link").set(.weight, .bold),
            ui.label(edge.evidence),
            ui.label("melocal worked this out, and could be wrong.").set(.color, guess_color),
            // A guess that cannot be got rid of is worse than no guess.
            ui.button("This is wrong").on(.click, .dismiss_link),
            ui.label(app.dismissalNote()).set(.color, guess_color),
        });
    }

    return area.mount(.{
        ui.label("Why this link").set(.weight, .bold),
        ui.label(edge.evidence),
        // Said out loud, because a guess must never read as a fact.
        ui.label(switch (edge.confidence) {
            .declared => "The engine states this outright.",
            .observed => "Seen happening.",
            .inferred => unreachable,
        }),
    });
}
