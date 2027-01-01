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
const layout = @import("layout.zig");
const status_look = @import("status.zig");

const Ui = zui.builder.Ui(App);
const Rect = zui.DrawList.Rect;

/// Laying out is its own job, in its own file; this one is the surface
/// that what it produces is drawn on.
pub const Box = layout.Box;
pub const Placement = layout.Placement;
pub const place = layout.place;
pub const Memory = layout.Memory;
pub const node_w = layout.node_w;
pub const node_h = layout.node_h;
pub const gap_x = layout.gap_x;
pub const gap_y = layout.gap_y;
pub const max_rows = layout.max_rows;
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

/// A box has to be at least this tall, in pixels, before its name is
/// drawn, and this much taller again before the line under it is.
pub const name_floor = 22;
pub const caption_floor = 40;
/// A glyph is a single character, so it fits where a name would not.
pub const glyph_floor = 12;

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

/// The box drawn for a node id, through the graph's own index.
///
/// Both lookups are a hash and an array read. Searching the boxes for
/// the ends of every edge instead was most of what a frame cost.
fn boxOfId(p: *const Placement, g: *const Graph, id: []const u8) ?usize {
    const node = g.by_id.get(id) orelse return null;
    return p.boxOfNode(node);
}

/// How long a dash is, and the gap after it, in pixels.
pub const dash_len = 6;
pub const dash_gap = 4;

/// A straight line, broken into dashes.
///
/// zui's draw list has no dashed line, so it is made of short ones. The
/// cost is one command per dash, which is why a dashed edge is only
/// drawn when it is long enough to tell apart from a solid one.
fn dashedLine(f: *zui.Ui.Frame, from: zui.DrawList.Point, to: zui.DrawList.Point, width: f32, color: zui.Color, scale: f32) !void {
    const dx = to.x - from.x;
    const dy = to.y - from.y;
    const len = @sqrt(dx * dx + dy * dy);
    const step = (dash_len + dash_gap) * scale;
    if (len < step or !std.math.isFinite(len)) {
        return f.draw(.{ .line = .{ .from = from, .to = to, .width = width, .color = color } });
    }
    const ux = dx / len;
    const uy = dy / len;
    var at: f32 = 0;
    while (at < len) : (at += step) {
        const end = @min(len, at + dash_len * scale);
        try f.draw(.{ .line = .{
            .from = .{ .x = from.x + ux * at, .y = from.y + uy * at },
            .to = .{ .x = from.x + ux * end, .y = from.y + uy * end },
            .width = width,
            .color = color,
        } });
    }
}

/// A rectangle's outline, broken into dashes.
fn dashedRect(f: *zui.Ui.Frame, r: Rect, width: f32, color: zui.Color, scale: f32) !void {
    const tl: zui.DrawList.Point = .{ .x = r.x, .y = r.y };
    const tr: zui.DrawList.Point = .{ .x = r.x + r.w, .y = r.y };
    const br: zui.DrawList.Point = .{ .x = r.x + r.w, .y = r.y + r.h };
    const bl: zui.DrawList.Point = .{ .x = r.x, .y = r.y + r.h };
    try dashedLine(f, tl, tr, width, color, scale);
    try dashedLine(f, tr, br, width, color, scale);
    try dashedLine(f, br, bl, width, color, scale);
    try dashedLine(f, bl, tl, width, color, scale);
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

    // The projects, under everything: a box round what belongs together,
    // with its name on it. Plain for now; #23 decides what a group
    // should actually look like.
    const name_h = zui.widgets.controlHeight(f);
    for (p.groups.items) |group| {
        const r = toScreen(v, rect, f.scale, .{
            .node = 0,
            .x = group.x,
            .y = group.y,
            .w = group.w,
            .h = group.h,
        });
        if (r.x + r.w < rect.x or r.y + r.h < rect.y or r.x > rect.x + rect.w or r.y > rect.y + rect.h) continue;
        try f.draw(.{ .border = .{
            .bounds = r,
            .color = f.theme.colors.border,
            .width = @max(1, f.scale),
            .radius = .all(@max(2, 6 * f.scale)),
        } });
        // The name only where there is room for it to be read; a label
        // drawn smaller than its own glyphs is noise, not information.
        if (r.w > 60 * f.scale and r.h > name_h) {
            try zui.widgets.labelDraw(f, .{
                .x = r.x + 8 * f.scale,
                .y = r.y + 4 * f.scale,
                .w = r.w - 16 * f.scale,
                .h = name_h,
            }, group.name, .{ .role = .caption, .color = f.theme.colors.text_muted });
        }
    }

    // Links next, so a box is drawn over them rather than under.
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
        const look = status_look.look(node.status);
        const look_color = look.color(f.theme);
        const radius = @max(2, 4 * f.scale);

        try f.draw(.{ .rect = .{
            .bounds = r,
            .color = f.theme.colors.surface,
            .radius = .all(radius),
        } });

        // The border carries the status by its shape before its colour:
        // how thick it is, and whether it is broken. This is what is
        // left when the map is zoomed too far out for a word or a
        // glyph, and it is why status is legible at any distance.
        const stroke = look.stroke.width(f.scale);
        if (look.stroke.dashes()) {
            try dashedRect(f, r, stroke, look_color, f.scale);
        } else {
            try f.draw(.{ .border = .{
                .bounds = r,
                .color = look_color,
                .width = stroke,
                .radius = .all(radius),
            } });
        }

        // Text is most of what a frame costs here, so none of it is
        // drawn at a size it could not be read at: a name needs room
        // for a line, and the second line needs room for two. Zoomed
        // out the map is shapes and links, which is what it is for at
        // that distance anyway.
        // The glyph goes in before the name, and is culled last of the
        // three: when a box is too small for words it is the only thing
        // besides the border still saying what state this is in.
        var text_right = r.x + r.w - 6 * f.scale;
        if (look.glyph.len > 0 and r.h > glyph_floor * f.scale) {
            const side = @min(r.h, glyph_floor * f.scale);
            try zui.widgets.labelDraw(f, .{
                .x = r.x + r.w - side - 2 * f.scale,
                .y = r.y + 2 * f.scale,
                .w = side,
                .h = side,
            }, look.glyph, .{ .color = look_color });
            text_right -= side;
        }

        // Text is most of what a frame costs here, so none of it is
        // drawn at a size it could not be read at: a name needs room
        // for a line, and the second line needs room for two. Zoomed
        // out the map is shapes and links, which is what it is for at
        // that distance anyway.
        const text_w = text_right - (r.x + 6 * f.scale);
        if (r.h > name_floor * f.scale and text_w > 0) {
            try zui.widgets.labelDraw(f, .{
                .x = r.x + 6 * f.scale,
                .y = r.y + 4 * f.scale,
                .w = text_w,
                .h = @min(r.h, name_floor * f.scale),
            }, node.name, .{ .color = f.theme.colors.text });
        }
        if (r.h > caption_floor * f.scale and text_w > 0) {
            // What it is when nothing is wrong, and what is wrong when
            // something is: a reason belongs on the map, not only in
            // the panel, because the map is where somebody is looking.
            const under: []const u8 = if (node.status.isBad())
                if (node.reason) |why| why else look.word
            else
                node.kind;
            try zui.widgets.labelDraw(f, .{
                .x = r.x + 6 * f.scale,
                .y = r.y + r.h / 2,
                .w = text_w,
                .h = r.h / 2,
            }, under, .{
                .role = .caption,
                .color = if (node.status.isBad()) look_color else f.theme.colors.text_muted,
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
        .role = .list,
        .label = "The map",
        .value = picked,
        .bounds = rect,
    });

    // A picture of a graph is nothing to a screen reader, so the map is
    // also a list: every node in view, what it is, how it is, and what
    // it is joined to. The list beside the map covers the links on
    // their own; this covers the nodes.
    //
    // Only what is on screen, and at most `described_at_most` of it: a
    // reader moves the selection with the keys and the view follows, so
    // this is the same thing the map itself shows rather than a
    // thousand items nobody can get through.
    var said: usize = 0;
    for (p.boxes.items, 0..) |box, n| {
        if (said >= described_at_most) break;
        const r = toScreen(v, rect, f.scale, box);
        if (r.x + r.w < rect.x or r.y + r.h < rect.y or r.x > rect.x + rect.w or r.y > rect.y + rect.h) continue;
        said += 1;

        const node = g.nodes.items[box.node];
        const look = status_look.look(node.status);
        const joined = linkCount(g, p, n);
        try f.describe(.{
            .role = .list_item,
            .label = ui_text(f, node, look.word, joined),
            .value = if (node.status.isBad()) (node.reason orelse "") else "",
            .selected = v.selected == n,
            .invalid = node.status.isBad(),
            .bounds = r,
        });
    }
}

/// The most nodes described to a screen reader in one frame.
pub const described_at_most = 200;

/// "web, container, running, 3 links" — what one node is, said once.
fn ui_text(f: *zui.Ui.Frame, node: anytype, word: []const u8, joined: usize) []const u8 {
    return std.fmt.allocPrint(f.arena, "{s}, {s}, {s}, {d} {s}", .{
        node.name,
        node.kind,
        word,
        joined,
        if (joined == 1) "link" else "links",
    }) catch node.name;
}

/// How many links touch a node.
fn linkCount(g: *const Graph, p: *const Placement, box: usize) usize {
    const id = g.nodes.items[p.boxes.items[box].node].id;
    var n: usize = 0;
    for (g.edges.items) |edge| {
        if (std.mem.eql(u8, edge.from, id) or std.mem.eql(u8, edge.to, id)) n += 1;
    }
    return n;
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
