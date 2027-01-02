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

pub fn panel(app: *const App, ui: *Ui) Ui.Of(.panel) {
    const area = ui.panel("")
        .set(.height, .grow)
        .set(.padding, .all(.lg))
        .set(.gap, .sm)
        .set(.style, .{
        .background = .{ .solid = app.panel_fill },
        .border = .{ .sides = .{ 0, 0, 0, 1 }, .paint = .{ .solid = app.panel_line } },
    });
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

    // With something selected the panel is about that thing, split
    // into what it needs and what needs it.
    //
    // Every link on the machine in one flat list is a list nobody
    // reads: the answer to "what is this attached to" is in there
    // somewhere among four hundred others, and which way round each
    // one goes is not said at all. A service map says "calls" and
    // "called by" for the thing you picked, and that is the question.
    if (app.selectedName()) |name| {
        return area.mount(.{
            ui.label(name).set(.role, .heading),
            ui.label(app.sidesNote(ui)).set(.role, .caption),
            evidence(app, ui, g),
            ui.separator(),
            ui.label("Needs").set(.weight, .bold),
            ui.list(app.needs.items.len, .pick_need, needRow)
                .set(.label, "What this needs")
                .set(.height, .grow),
            ui.label("Needed by").set(.weight, .bold),
            ui.list(app.needed_by.items.len, .pick_needed_by, neededByRow)
                .set(.label, "What needs this")
                .set(.height, .grow),
        });
    }

    // Nothing picked: every link, so the panel is never empty and
    // somebody can get at a link without finding its ends first.
    //
    // The list keeps the selection itself and builds only the rows in
    // view, so a machine with thousands of links costs the same as one
    // with ten. It is also one Tab stop with the arrow keys working,
    // which a column of buttons would not be.
    return area.mount(.{
        heading,
        evidence(app, ui, g),
        ui.separator(),
        // Last, with nothing under it.
        //
        // zui's list draws its last partial row past its own bottom
        // edge (forinda/z-ui#1124), so whatever sat below it was
        // drawn on. Wrapping it in a container that cuts does not
        // help: the row is built inside the list, not as the
        // container's child. Putting the list last is also the better
        // shape, and the one a service map uses: what is selected is
        // summarised at the top and its links follow.
        ui.list(g.edgeCount(), .selected_link, row)
            .set(.label, "Links between what is running")
            .set(.height, .grow),
    });
}

/// One thing the selected node needs, named and pointed at.
pub fn needRow(app: *const App, ui: *Ui, index: usize) Ui.Node {
    return sideRow(app, ui, app.needs.items, index, "-> ");
}

/// One thing that needs the selected node.
pub fn neededByRow(app: *const App, ui: *Ui, index: usize) Ui.Node {
    return sideRow(app, ui, app.needed_by.items, index, "<- ");
}

fn sideRow(app: *const App, ui: *Ui, list: []const App.Side, index: usize, arrow: []const u8) Ui.Node {
    const g = app.snapshot() orelse return ui.label("").node();
    if (index >= list.len) return ui.label("").node();
    const at = list[index];
    if (at.node >= g.nodes.items.len) return ui.label("").node();
    const node = g.nodes.items[at.node];

    // The arrow is words as well as a shape: a screen reader saying
    // "arrow postgres" says nothing, and which way a link goes is the
    // whole point of splitting the list in two.
    const text = ui.fmt("{s}{s}{s} {t}", .{
        arrow,
        if (at.guess) "? " else "",
        node.name,
        at.kind,
    });
    if (at.guess) return ui.label(text).set(.color, guess_color).node();
    return ui.label(text).node();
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
