// SPDX-License-Identifier: MIT

//! The surface the map is drawn on: pan, zoom and knowing what is under
//! the pointer (#21).
//!
//! This is the surface and the interaction. Where nodes go is #22 and
//! what they look like is #23, so the placement here is a plain grid and
//! the drawing is plain boxes: enough to pan over, hit-test and select,
//! and not a layout or a visual design pretending to be one.
//!
//! ## Damage
//!
//! zui works out damage by diffing one frame's draw commands against the
//! last, so there is no dirty flag to set and none to set wrongly. What a
//! canvas must not do is ask for a frame it does not need: nothing here
//! calls `redrawIn`, so a still map costs nothing and a pan damages the
//! canvas rather than the window.
//!
//! ## Hit-testing
//!
//! A uniform grid over the placed boxes, so finding what is under the
//! pointer looks at one cell's worth of nodes instead of all of them.
//! Built with the placement, which is built once per snapshot.

const std = @import("std");
const zui = @import("zui");

const App = @import("../App.zig");
const Graph = @import("../../graph/Graph.zig");
const links = @import("links.zig");

const Ui = zui.builder.Ui(App);
const Rect = zui.DrawList.Rect;
const Point = zui.Event.Point;
/// A widget id. zui keeps the type unexported, so it is named here by
/// what its own function returns rather than by its path.
const Id = @typeInfo(@TypeOf(zui.Ui.Frame.id)).@"fn".return_type.?;

/// How much of the graph must stay in view, as a fraction of the graph
/// or the view, whichever is smaller.
///
/// This is what "cannot be lost off-screen" means here: the graph may be
/// pushed until only this much of it is left, and no further, so there is
/// always something to grab and drag back.
pub const keep_visible = 0.25;
/// Low enough that fit-to-view really does fit: a few hundred nodes on
/// a laptop window needs about 0.14, and a floor of 0.2 would quietly
/// leave part of the map off-screen while claiming to have framed it.
/// Zoomed out this far a node is a smudge, but that is the honest
/// picture of a machine running that much, and `f` is how you get back.
pub const min_zoom = 0.05;
pub const max_zoom = 4.0;

/// A placed node, in document units.
pub const Box = struct {
    /// Its index in the graph's `nodes`.
    node: usize,
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    pub fn holds(b: Box, x: f32, y: f32) bool {
        return x >= b.x and x < b.x + b.w and y >= b.y and y < b.y + b.h;
    }
};

pub const node_w = 150;
pub const node_h = 48;
pub const gap_x = 40;
pub const gap_y = 36;

/// Where everything is, and what is where.
///
/// Rebuilt when the snapshot changes, not every frame: panning over a
/// still map must not recompute it.
pub const Placement = struct {
    /// Which snapshot this was built for, so a stale one is noticed.
    seq: u64 = 0,
    boxes: std.ArrayList(Box) = .empty,
    /// The grid, as a list of box indices per cell.
    cells: std.ArrayList(std.ArrayList(u32)) = .empty,
    cols: usize = 0,
    rows: usize = 0,
    bounds: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },

    pub fn deinit(p: *Placement, gpa: std.mem.Allocator) void {
        for (p.cells.items) |*cell| cell.deinit(gpa);
        p.cells.deinit(gpa);
        p.boxes.deinit(gpa);
        p.* = .{};
    }

    /// The cell size: one node box plus its gap, so a box touches at most
    /// four cells and a lookup reads a handful of them.
    pub const cell_w = node_w + gap_x;
    pub const cell_h = node_h + gap_y;

    /// The boxes in the cell a point falls in, or nothing.
    ///
    /// This is the point of the grid: a machine with four hundred nodes
    /// is as cheap to hit-test as one with four.
    pub fn at(p: *const Placement, x: f32, y: f32) []const u32 {
        if (p.cols == 0 or p.rows == 0) return &.{};
        if (x < p.bounds.x or y < p.bounds.y) return &.{};
        const cx: usize = @intFromFloat(@max(0, (x - p.bounds.x) / cell_w));
        const cy: usize = @intFromFloat(@max(0, (y - p.bounds.y) / cell_h));
        if (cx >= p.cols or cy >= p.rows) return &.{};
        return p.cells.items[cy * p.cols + cx].items;
    }

    /// What is under a point, or null.
    pub fn hit(p: *const Placement, x: f32, y: f32) ?usize {
        // A box can overlap the cell beside or above it, so the
        // neighbours are looked at too — still a constant number of
        // cells, never the whole graph.
        var dy: i32 = -1;
        while (dy <= 0) : (dy += 1) {
            var dx: i32 = -1;
            while (dx <= 0) : (dx += 1) {
                const nx = x + @as(f32, @floatFromInt(dx)) * cell_w;
                const ny = y + @as(f32, @floatFromInt(dy)) * cell_h;
                for (p.at(nx, ny)) |i| {
                    if (p.boxes.items[i].holds(x, y)) return i;
                }
            }
        }
        return null;
    }
};

/// Lays the graph out and indexes it.
///
/// A plain grid, in the order the graph holds, grouped so a Compose
/// project's containers end up together. #22 owns a real layout and, more
/// importantly, keeping it still as things come and go.
pub fn place(gpa: std.mem.Allocator, g: *const Graph) !Placement {
    var p: Placement = .{ .seq = g.seq };
    errdefer p.deinit(gpa);

    // Widest row of a square-ish block, so a map of four hundred nodes is
    // not one long line.
    var live: usize = 0;
    for (g.nodes.items) |node| live += @intFromBool(node.id.len != 0);
    if (live == 0) return p;

    const across: usize = @max(1, std.math.sqrt(live));
    var col: usize = 0;
    var row: usize = 0;

    for (g.nodes.items, 0..) |node, i| {
        if (node.id.len == 0) continue;
        try p.boxes.append(gpa, .{
            .node = i,
            .x = @floatFromInt(col * Placement.cell_w),
            .y = @floatFromInt(row * Placement.cell_h),
            .w = node_w,
            .h = node_h,
        });
        col += 1;
        if (col == across) {
            col = 0;
            row += 1;
        }
    }

    p.bounds = .{
        .x = 0,
        .y = 0,
        .w = @floatFromInt(@min(live, across) * Placement.cell_w),
        .h = @floatFromInt((row + @intFromBool(col != 0)) * Placement.cell_h),
    };

    p.cols = @max(1, across);
    p.rows = @max(1, row + 1);
    try p.cells.ensureTotalCapacity(gpa, p.cols * p.rows);
    for (0..p.cols * p.rows) |_| p.cells.appendAssumeCapacity(.empty);

    for (p.boxes.items, 0..) |box, i| {
        const cx: usize = @min(p.cols - 1, @as(usize, @intFromFloat(box.x / Placement.cell_w)));
        const cy: usize = @min(p.rows - 1, @as(usize, @intFromFloat(box.y / Placement.cell_h)));
        try p.cells.items[cy * p.cols + cx].append(gpa, @intCast(i));
    }
    return p;
}

/// Where the view is looking.
pub const View = struct {
    pan: [2]f32 = .{ 0, 0 },
    zoom: f32 = 1,
    /// Which box the pointer is over, and which is picked.
    hover: ?usize = null,
    selected: ?usize = null,
    /// A press being held, for panning by drag.
    panning: bool = false,
    last: Point = .{ .x = 0, .y = 0 },
    /// Set once, so a map is framed the first time it is drawn rather
    /// than starting at an arbitrary corner.
    framed: bool = false,

    /// Puts the whole graph in view, with a margin.
    pub fn fit(v: *View, p: *const Placement, rect: Rect, scale: f32) void {
        if (p.bounds.w <= 0 or p.bounds.h <= 0) {
            v.* = .{ .framed = true, .selected = v.selected };
            return;
        }
        const w = rect.w / scale;
        const h = rect.h / scale;
        const margin = 24;
        const fit_x = (w - 2 * margin) / p.bounds.w;
        const fit_y = (h - 2 * margin) / p.bounds.h;
        v.zoom = std.math.clamp(@min(fit_x, fit_y), min_zoom, max_zoom);
        // Centred: the graph's middle at the view's middle.
        v.pan[0] = w / 2 - (p.bounds.x + p.bounds.w / 2) * v.zoom;
        v.pan[1] = h / 2 - (p.bounds.y + p.bounds.h / 2) * v.zoom;
        v.framed = true;
    }

    /// Zooms about a point on screen, so what is under the pointer stays
    /// under it.
    pub fn zoomAbout(v: *View, at: [2]f32, factor: f32) void {
        const before = v.zoom;
        v.zoom = std.math.clamp(v.zoom * factor, min_zoom, max_zoom);
        if (v.zoom == before) return;
        // The document point under `at` must not move: solve for the pan
        // that keeps it there.
        v.pan[0] = at[0] - (at[0] - v.pan[0]) * (v.zoom / before);
        v.pan[1] = at[1] - (at[1] - v.pan[1]) * (v.zoom / before);
    }

    /// Keeps the graph reachable: it may be pushed until only
    /// `keep_visible` of it is left in view, and no further.
    ///
    /// The graph sits at `[pan, pan + size]` in view space, and the view
    /// is `[0, w]`. Requiring `keep` pixels of overlap at each end gives
    /// the two bounds directly, which is easier to be sure of than
    /// reasoning about edges.
    pub fn clamp(v: *View, p: *const Placement, rect: Rect, scale: f32) void {
        v.zoom = std.math.clamp(v.zoom, min_zoom, max_zoom);
        if (p.bounds.w <= 0 or p.bounds.h <= 0) return;

        v.pan[0] = clampAxis(v.pan[0], p.bounds.w * v.zoom, rect.w / scale);
        v.pan[1] = clampAxis(v.pan[1], p.bounds.h * v.zoom, rect.h / scale);
    }

    fn clampAxis(pan: f32, size: f32, view: f32) f32 {
        const keep = @min(size, view) * keep_visible;
        // Its far edge at least `keep` past the view's near edge, and its
        // near edge at least `keep` before the view's far edge.
        return std.math.clamp(pan, keep - size, view - keep);
    }
};

/// Where a document point is, in pixels.
pub fn toScreen(v: *const View, rect: Rect, scale: f32, box: Box) Rect {
    const k = v.zoom * scale;
    return .{
        .x = @round(rect.x + v.pan[0] * scale + box.x * k),
        .y = @round(rect.y + v.pan[1] * scale + box.y * k),
        .w = @round(box.w * k),
        .h = @round(box.h * k),
    };
}

/// The document point under a pixel.
pub fn toDoc(v: *const View, rect: Rect, scale: f32, p: Point) [2]f32 {
    return .{
        ((p.x - rect.x) / scale - v.pan[0]) / v.zoom,
        ((p.y - rect.y) / scale - v.pan[1]) / v.zoom,
    };
}

/// The centre of a box, in pixels: where an edge is drawn from.
///
/// A draw command takes its own kind of point, not the pointer's.
fn centre(v: *const View, rect: Rect, scale: f32, box: Box) zui.DrawList.Point {
    const r = toScreen(v, rect, scale, box);
    return .{ .x = r.x + r.w / 2, .y = r.y + r.h / 2 };
}

/// How far an arrow key pans, in document units.
pub const key_pan = 80;
/// What one wheel notch does to the zoom.
pub const zoom_step = 1.1;

/// The node nearest `from` in a direction, or null.
///
/// Geometric rather than by index: arrow keys on a map should go where
/// the arrow points, not along the order the engine happened to list
/// things in.
pub fn nearestIn(p: *const Placement, from: usize, dir: Dir) ?usize {
    if (from >= p.boxes.items.len) return null;
    const here = p.boxes.items[from];
    const cx = here.x + here.w / 2;
    const cy = here.y + here.h / 2;

    var best: ?usize = null;
    var best_cost: f32 = std.math.floatMax(f32);
    for (p.boxes.items, 0..) |box, i| {
        if (i == from) continue;
        const dx = (box.x + box.w / 2) - cx;
        const dy = (box.y + box.h / 2) - cy;
        // Must actually lie that way.
        const along: f32 = switch (dir) {
            .left => -dx,
            .right => dx,
            .up => -dy,
            .down => dy,
        };
        if (along <= 0) continue;
        // Across the direction of travel counts double, so the arrow
        // prefers what is in line with it over what is merely nearer.
        const across: f32 = switch (dir) {
            .left, .right => @abs(dy),
            .up, .down => @abs(dx),
        };
        const cost = along + 2 * across;
        if (cost < best_cost) {
            best_cost = cost;
            best = i;
        }
    }
    return best;
}

pub const Dir = enum { left, right, up, down };

/// The next node linked to this one, going round.
///
/// This is "along edges": following what something is connected to is a
/// different move from stepping to whatever is next to it on screen, and
/// on a map of links it is usually the one that is wanted.
pub fn alongEdge(p: *const Placement, g: *const Graph, from: usize, after: ?usize) ?usize {
    if (from >= p.boxes.items.len) return null;
    const id = g.nodes.items[p.boxes.items[from].node].id;

    // Collect the nodes this one links to, either way round: a link is a
    // link whichever end was listed first.
    var first: ?usize = null;
    var take_next = after == null;
    for (g.edges.items) |edge| {
        const other: []const u8 = if (std.mem.eql(u8, edge.from, id))
            edge.to
        else if (std.mem.eql(u8, edge.to, id))
            edge.from
        else
            continue;

        const box = boxOfId(p, g, other) orelse continue;
        if (first == null) first = box;
        if (take_next) return box;
        if (after != null and box == after.?) take_next = true;
    }
    // Past the last one, back to the first: going round beats stopping.
    return first;
}

fn boxOfId(p: *const Placement, g: *const Graph, id: []const u8) ?usize {
    for (p.boxes.items, 0..) |box, i| {
        if (std.mem.eql(u8, g.nodes.items[box.node].id, id)) return i;
    }
    return null;
}

/// Takes the canvas's input and draws it.
///
/// `app` is mutable here, unlike a screen function: this is called from
/// `ui.custom`, which runs during the frame rather than while describing
/// it, and input has to go somewhere.
pub fn draw(app: *App, f: *zui.Ui.Frame, rect: Rect) !void {
    const id = f.id(@src(), 0);
    const i = try f.interact(id, rect, .{ .click = true, .focus = true, .scroll = true });

    const g = app.snapshot();
    const p: ?*const Placement = if (app.placement) |*it| it else null;

    if (g != null and p != null) {
        try input(app, f, rect, id, i, g.?, p.?);
    }
    try paint(app, f, rect, id, i, g, p);
}

fn input(
    app: *App,
    f: *zui.Ui.Frame,
    rect: Rect,
    id: Id,
    i: anytype,
    g: *const Graph,
    p: *const Placement,
) !void {
    const v = &app.view;

    // Framed once, so a map arrives in view instead of at a corner.
    if (!v.framed) v.fit(p, rect, f.scale);

    // Zoom about the pointer: what is under it must stay under it, which
    // is the difference between a canvas that feels attached to the
    // pointer and one that does not.
    for (try f.scrolled(id)) |e| {
        if (f.pointer) |pt| {
            const notches = if (e.steps_y != 0) e.steps_y else e.y / 50;
            if (notches != 0) {
                v.zoomAbout(.{
                    (pt.x - rect.x) / f.scale,
                    (pt.y - rect.y) / f.scale,
                }, std.math.pow(f32, zoom_step, -notches));
            }
        }
    }

    // A press picks what is under it, and starts a pan.
    if (i.pressed) {
        const at = toDoc(v, rect, f.scale, i.pressed_at);
        v.selected = p.hit(at[0], at[1]);
        v.panning = true;
        v.last = i.pressed_at;
    }
    if (v.panning) {
        if (f.pointer) |pt| {
            v.pan[0] += (pt.x - v.last.x) / f.scale;
            v.pan[1] += (pt.y - v.last.y) / f.scale;
            v.last = pt;
        }
        if (!i.active) v.panning = false;
    }

    // What the pointer is over, for the hover outline.
    v.hover = if (f.pointer) |pt| hover: {
        if (pt.x < rect.x or pt.y < rect.y or pt.x >= rect.x + rect.w or pt.y >= rect.y + rect.h) break :hover null;
        const at = toDoc(v, rect, f.scale, pt);
        break :hover p.hit(at[0], at[1]);
    } else null;

    // Keys, for someone who is not using a pointer at all.
    //
    // Whether the keys moved the selection decides whether the view
    // follows it: a node brought into view every frame would drag the
    // view back each time somebody panned away from it, which is a map
    // that fights its user.
    var keys_moved = false;
    for (f.events, f.targets) |e, t| {
        if (t != id or e != .key or !e.key.pressed) continue;
        const mods = e.key.mods;
        switch (e.key.sym) {
            // Plain arrows move the selection, because moving between
            // things is what this surface is for; Ctrl pans, for looking
            // around without changing what is picked.
            .left, .right, .up, .down => {
                const dir: Dir = switch (e.key.sym) {
                    .left => .left,
                    .right => .right,
                    .up => .up,
                    else => .down,
                };
                if (mods.ctrl) {
                    switch (dir) {
                        .left => v.pan[0] += key_pan,
                        .right => v.pan[0] -= key_pan,
                        .up => v.pan[1] += key_pan,
                        .down => v.pan[1] -= key_pan,
                    }
                } else if (v.selected) |from| {
                    if (nearestIn(p, from, dir)) |next| {
                        v.selected = next;
                        keys_moved = true;
                    }
                } else if (p.boxes.items.len > 0) {
                    v.selected = 0;
                    keys_moved = true;
                }
            },
            // Along a link, rather than across the screen.
            .e => if (v.selected) |from| {
                if (alongEdge(p, g, from, null)) |next| {
                    v.selected = next;
                    keys_moved = true;
                }
            },
            .f, .@"0" => v.fit(p, rect, f.scale),
            .home => {
                v.fit(p, rect, f.scale);
                if (p.boxes.items.len > 0) v.selected = 0;
            },
            // Says what the map is showing, for anyone driving it
            // without sight of it.
            .escape => v.selected = null,
            else => {},
        }
    }

    // Only when the keys moved it: a click needs no revealing, since
    // whatever was clicked was visible to be clicked.
    if (keys_moved) {
        if (v.selected) |s| if (s < p.boxes.items.len) reveal(v, p.boxes.items[s], rect, f.scale);
    }
    v.clamp(p, rect, f.scale);
}

/// Brings a box into view, moving as little as possible.
fn reveal(v: *View, box: Box, rect: Rect, scale: f32) void {
    const r = toScreen(v, rect, scale, box);
    const margin = 16 * scale;
    if (r.x < rect.x + margin) v.pan[0] += (rect.x + margin - r.x) / scale;
    if (r.x + r.w > rect.x + rect.w - margin) v.pan[0] -= (r.x + r.w - (rect.x + rect.w - margin)) / scale;
    if (r.y < rect.y + margin) v.pan[1] += (rect.y + margin - r.y) / scale;
    if (r.y + r.h > rect.y + rect.h - margin) v.pan[1] -= (r.y + r.h - (rect.y + rect.h - margin)) / scale;
}

fn paint(
    app: *App,
    f: *zui.Ui.Frame,
    rect: Rect,
    id: Id,
    i: anytype,
    maybe_g: ?*const Graph,
    maybe_p: ?*const Placement,
) !void {
    const v = &app.view;
    const ground: zui.Color = if (f.theme.scheme == .dark) .hex(0x1b1b1b) else .hex(0xeeeeee);
    try f.draw(.{ .rect = .{ .bounds = rect, .color = ground } });

    const g = maybe_g orelse return try describe(f, id, rect, "Nothing read from the engine yet.");
    const p = maybe_p orelse return try describe(f, id, rect, "Nothing read from the engine yet.");
    if (p.boxes.items.len == 0) {
        return try describe(f, id, rect, "Nothing is running on this machine.");
    }

    // Links first, so a box is drawn over them rather than under.
    for (g.edges.items) |edge| {
        const a = boxOfId(p, g, edge.from) orelse continue;
        const b = boxOfId(p, g, edge.to) orelse continue;
        try f.draw(.{
            .line = .{
                .from = centre(v, rect, f.scale, p.boxes.items[a]),
                .to = centre(v, rect, f.scale, p.boxes.items[b]),
                .width = @max(1, f.scale),
                // A guess looks like a guess here too. #23 makes it a dashed
                // stroke; until there is one, amber has to carry it.
                .color = if (edge.confidence == .inferred) links.guess_color else f.theme.colors.border,
            },
        });
    }

    const t = @max(1, @round(2 * f.scale));
    for (p.boxes.items, 0..) |box, n| {
        const r = toScreen(v, rect, f.scale, box);
        // Off-screen boxes are skipped: a software renderer should not
        // be asked to clip a thousand rectangles it cannot show.
        if (r.x + r.w < rect.x or r.y + r.h < rect.y or r.x > rect.x + rect.w or r.y > rect.y + rect.h) continue;

        const node = g.nodes.items[box.node];
        try f.draw(.{ .rect = .{
            .bounds = r,
            .color = f.theme.colors.surface,
            .radius = .all(@max(2, 4 * f.scale)),
        } });
        // Status is never colour alone: the border says it and the label
        // spells it out, so it survives a colour-blind reader and a
        // greyscale screenshot. #23 adds the shape.
        if (node.status.isBad()) {
            try f.draw(.{ .border = .{
                .bounds = r,
                .color = f.theme.colors.invalid,
                .width = t,
                .radius = .all(@max(2, 4 * f.scale)),
            } });
        }

        if (r.h > 12 * f.scale) {
            try zui.widgets.labelDraw(f, .{
                .x = r.x + 6 * f.scale,
                .y = r.y + 4 * f.scale,
                .w = r.w - 12 * f.scale,
                .h = r.h / 2,
            }, node.name, .{ .color = f.theme.colors.text });
            try zui.widgets.labelDraw(f, .{
                .x = r.x + 6 * f.scale,
                .y = r.y + r.h / 2,
                .w = r.w - 12 * f.scale,
                .h = r.h / 2,
            }, if (node.status.isBad()) @tagName(node.status) else node.kind, .{
                .role = .caption,
                .color = f.theme.colors.text_muted,
            });
        }

        const outline: ?zui.Color = if (v.selected == n)
            f.theme.colors.accent
        else if (v.hover == n)
            f.theme.colors.text_muted
        else
            null;
        if (outline) |color| {
            try f.draw(.{ .border = .{
                .bounds = .{ .x = r.x - t, .y = r.y - t, .w = r.w + 2 * t, .h = r.h + 2 * t },
                .color = color,
                .width = t,
                .radius = .all(@max(2, 6 * f.scale)),
            } });
        }
    }

    if (i.focused and f.focusVisible()) {
        try f.draw(.{ .border = .{ .bounds = rect, .color = f.theme.colors.accent, .width = t } });
    }

    // What a screen reader is told: the map is one thing with a value,
    // since reading out every box would be worse than useless. The list
    // beside it is the part meant to be read item by item.
    const picked = if (v.selected) |s|
        g.nodes.items[p.boxes.items[s].node].name
    else
        "";
    try f.describe(.{
        .id = id,
        .role = .image,
        .label = "The map",
        .value = picked,
        .bounds = rect,
    });
}

fn describe(f: *zui.Ui.Frame, id: Id, rect: Rect, text: []const u8) !void {
    try zui.widgets.labelDraw(f, .{
        .x = rect.x + 24 * f.scale,
        .y = rect.y + 24 * f.scale,
        .w = rect.w - 48 * f.scale,
        .h = zui.widgets.controlHeight(f),
    }, text, .{ .color = f.theme.colors.text_muted });
    try f.describe(.{ .id = id, .role = .image, .label = "The map", .value = text, .bounds = rect });
}
