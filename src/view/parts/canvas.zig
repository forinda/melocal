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
const filter_part = @import("filter.zig");
const trace_part = @import("trace.zig");
const model = @import("../../graph/model.zig");

const Ui = zui.builder.Ui(App);
const Rect = zui.DrawList.Rect;

/// Laying out is its own job, in its own file; this one is the surface
/// that what it produces is drawn on.
pub const Box = layout.Box;
pub const Placement = layout.Placement;
pub const place = layout.place;
pub const placeSome = layout.placeSome;
pub const placeShown = layout.placeShown;
pub const Shown = layout.Shown;
pub const Collapsed = layout.Collapsed;
pub const Memory = layout.Memory;
pub const By = layout.By;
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
    /// Which link the pointer is over, for its explanation (#23).
    hovered_link: ?usize = null,
    /// A group whose title was pressed, for the app to fold or open.
    ///
    /// Left for the next frame rather than done on the spot, because
    /// laying the map out again frees the very placement this frame is
    /// reading from.
    ///
    /// Copied into a buffer of its own, not borrowed: a group's name
    /// lives in the graph's arena, and a relist between the press and
    /// the next frame would free it under us.
    toggle: ?[]const u8 = null,
    toggle_buf: [max_group_name]u8 = undefined,
    selected: ?usize = null,
    /// A press being held, for panning by drag.
    panning: bool = false,
    /// The box being dragged, while one is, and how far it has come so
    /// far in document units.
    ///
    /// Held here rather than written straight into the layout because
    /// laying the map out again frees the placement this frame is still
    /// reading from. The move is committed when the pointer is let go.
    dragging: ?usize = null,
    /// When and on what the last press landed, for spotting a double
    /// click. zui's interaction reports a press, not a count of them.
    last_press_ms: i64 = 0,
    last_press_box: ?usize = null,
    /// A box double clicked this frame, for the app to drill into, or
    /// `drill_out` when the double click landed on empty space.
    drill: ?usize = null,
    drill_out: bool = false,
    /// Zoom steps the buttons asked for, applied at the next paint.
    zoom_by: f32 = 0,
    drag: [2]f32 = .{ 0, 0 },
    /// Set when a drag ended, for the app to lay the map out again at
    /// the start of the next frame.
    dropped: bool = false,
    /// Set when the filter changed, so the next frame frames what is
    /// left. The app cannot do it itself: framing needs the map's own
    /// rectangle, which only exists once the screen is laid out.
    refit: bool = false,
    last: Point = .{ .x = 0, .y = 0 },
    /// Set once, so a map is framed the first time it is drawn rather
    /// than starting at an arbitrary corner.
    framed: bool = false,

    /// Remembers a group to fold, copying its name.
    pub fn askToggle(v: *View, name: []const u8) void {
        if (name.len == 0 or name.len > v.toggle_buf.len) return;
        @memcpy(v.toggle_buf[0..name.len], name);
        v.toggle = v.toggle_buf[0..name.len];
    }

    /// Puts the whole graph in view, with a margin.
    /// Frames what a filter has left, rather than the whole machine.
    ///
    /// Narrowing 421 nodes to 17 and leaving the view where it was
    /// shows 17 nodes the size they were in a crowd, which is to say
    /// too small to read. What somebody has asked to see is what the
    /// window should be full of.
    pub fn fitTo(v: *View, p: *const Placement, shown: Rect, rect: Rect, scale: f32) void {
        if (shown.w <= 0 or shown.h <= 0) return v.fit(p, rect, scale);
        const w = rect.w / scale;
        const h = rect.h / scale;
        const margin = 24;
        const fit_x = (w - 2 * margin) / shown.w;
        const fit_y = (h - 2 * margin) / shown.h;
        v.zoom = std.math.clamp(@min(fit_x, fit_y), min_zoom, max_zoom);
        v.pan[0] = w / 2 - (shown.x + shown.w / 2) * v.zoom;
        v.pan[1] = h / 2 - (shown.y + shown.h / 2) * v.zoom;
        v.framed = true;
    }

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

    /// Frames one box, the way Figma's Shift+2 frames a selection.
    ///
    /// Zoomed in further than `fit` would, because the point of
    /// asking for one thing is to see that one thing: capped so a
    /// single small node does not fill the window at twenty times
    /// its size.
    pub fn frame(v: *View, box: Box, rect: Rect, scale: f32) void {
        if (box.w <= 0 or box.h <= 0) return;
        const w = rect.w / scale;
        const h = rect.h / scale;
        const margin = 80;
        const fit_x = (w - 2 * margin) / box.w;
        const fit_y = (h - 2 * margin) / box.h;
        v.zoom = std.math.clamp(@min(@min(fit_x, fit_y), 1.6), min_zoom, max_zoom);
        v.pan[0] = w / 2 - (box.x + box.w / 2) * v.zoom;
        v.pan[1] = h / 2 - (box.y + box.h / 2) * v.zoom;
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

/// A box where it is being drawn right now: its own place, unless it
/// is the one under a drag, in which case it is where the pointer has
/// taken it. One box at a time, so this is a compare and not a lookup.
pub fn shifted(v: *const View, n: usize, box: Box) Box {
    if (v.dragging) |d| {
        if (d == n) {
            var out = box;
            out.x += v.drag[0];
            out.y += v.drag[1];
            return out;
        }
    }
    return box;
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
/// How far one wheel notch pans, in document pixels at zoom 1.
pub const wheel_pan = 60;
/// How close together two presses have to be to be a double click.
pub const double_ms = 400;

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

/// How an edge is drawn, and why.
const LineLook = struct {
    color: zui.Color,
    width: f32,
    dashed: bool,
};

fn lineLook(g: *const Graph, edge: anytype, f: *const zui.Ui.Frame) LineLook {
    // A link touching something that is not running is drawn in that
    // thing's colour, so a broken path is visible as a path rather than
    // as two unrelated red boxes.
    const broken = endIsBad(g, edge.from) or endIsBad(g, edge.to);
    const base = @max(1, f.scale);
    if (edge.confidence == .inferred) {
        return .{
            .color = if (broken) f.theme.colors.invalid else links.guess_color,
            .width = base,
            .dashed = true,
        };
    }
    return .{
        .color = if (broken) f.theme.colors.invalid else f.theme.colors.border,
        .width = if (broken) base * 2 else base,
        .dashed = false,
    };
}

fn endIsBad(g: *const Graph, id: []const u8) bool {
    const node = g.by_id.get(id) orelse return true;
    return g.nodes.items[node].status.isBad();
}

/// The points an edge is drawn through.
///
/// Centre-to-centre straight lines are what made the map a cobweb:
/// every line crossed every box at its own angle, so a hundred links
/// were a hundred diagonals over each other with nothing to follow. A
/// link leaves a box by its side now and curves into the side of the
/// other, the way a patch cable hangs between two sockets. Two links
/// going the same way curve the same way and read as a pair; a link
/// going somewhere else peels off visibly.
///
/// zui's draw list has no curve, so a curve is a run of short lines.
/// That costs more commands than one line did, and a map is worth
/// more than the commands.
pub const Route = struct {
    points: [max_points]zui.DrawList.Point,
    count: usize,

    pub const max_points = 16;

    pub fn segments(r: *const Route) usize {
        return r.count - 1;
    }
};

fn corner(x: f32, y: f32) zui.DrawList.Point {
    return .{ .x = x, .y = y };
}

/// How many straight pieces a curve is cut into.
///
/// By length, so a short hop is three lines and a long sweep is as
/// smooth as the draw list can make it. A curve drawn with as many
/// pieces as a long one would be wasted on a link between neighbours.
fn piecesFor(len: f32) usize {
    if (len < 40) return 2;
    if (len < 120) return 5;
    if (len < 320) return 9;
    return Route.max_points - 1;
}

/// Where an edge leaves a box and where it arrives, and the curve in
/// between.
pub fn route(v: *const View, rect: Rect, scale: f32, a: Box, b: Box) Route {
    const ra = toScreen(v, rect, scale, a);
    const rb = toScreen(v, rect, scale, b);
    const acy = @round(ra.y + ra.h / 2);
    const bcy = @round(rb.y + rb.h / 2);
    const acx = @round(ra.x + ra.w / 2);
    const bcx = @round(rb.x + rb.w / 2);

    // Where the two ends sit decides which sides the cable leaves by,
    // and a handle pushed straight out of that side is what makes the
    // curve leave the box square instead of at whatever angle the
    // other end happens to be at.
    var p0: zui.DrawList.Point = undefined;
    var p3: zui.DrawList.Point = undefined;
    var out: [2]f32 = undefined;
    var in: [2]f32 = undefined;

    if (rb.x >= ra.x + ra.w) {
        // Side by side, the usual case: the layout puts a port left of
        // its container and an image right of it.
        p0 = corner(ra.x + ra.w, acy);
        p3 = corner(rb.x, bcy);
        out = .{ 1, 0 };
        in = .{ -1, 0 };
    } else if (ra.x >= rb.x + rb.w) {
        p0 = corner(ra.x, acy);
        p3 = corner(rb.x + rb.w, bcy);
        out = .{ -1, 0 };
        in = .{ 1, 0 };
    } else if (rb.y >= ra.y + ra.h) {
        // One above the other, which happens inside a layer and
        // between two projects.
        p0 = corner(acx, ra.y + ra.h);
        p3 = corner(bcx, rb.y);
        out = .{ 0, 1 };
        in = .{ 0, -1 };
    } else if (ra.y >= rb.y + rb.h) {
        p0 = corner(acx, ra.y);
        p3 = corner(bcx, rb.y + rb.h);
        out = .{ 0, -1 };
        in = .{ 0, 1 };
    } else {
        // Overlapping, which only happens to a node dragged on top of
        // another: a straight line between the centres says so plainly.
        return .{ .count = 2, .points = blk: {
            var pts: [Route.max_points]zui.DrawList.Point = @splat(corner(bcx, bcy));
            pts[0] = corner(acx, acy);
            break :blk pts;
        } };
    }

    const dx = p3.x - p0.x;
    const dy = p3.y - p0.y;
    const len = @sqrt(dx * dx + dy * dy);
    // Two thirds of the way out, capped: an unbounded handle on a link
    // across the whole map swings the curve out past everything else,
    // which is a worse hairball than the one this replaced.
    const reach = @min(len * 0.6, 220 * scale * v.zoom + 20 * scale);
    const c1 = corner(p0.x + out[0] * reach, p0.y + out[1] * reach);
    const c2 = corner(p3.x + in[0] * reach, p3.y + in[1] * reach);

    const pieces = piecesFor(len);
    var r: Route = .{ .count = pieces + 1, .points = @splat(p3) };
    for (0..pieces + 1) |k| {
        const t = @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(pieces));
        r.points[k] = bezier(p0, c1, c2, p3, t);
    }
    return r;
}

/// One point on a cubic curve.
fn bezier(
    p0: zui.DrawList.Point,
    c1: zui.DrawList.Point,
    c2: zui.DrawList.Point,
    p3: zui.DrawList.Point,
    t: f32,
) zui.DrawList.Point {
    const u = 1 - t;
    const a = u * u * u;
    const b = 3 * u * u * t;
    const c = 3 * u * t * t;
    const d = t * t * t;
    return .{
        .x = a * p0.x + b * c1.x + c * c2.x + d * p3.x,
        .y = a * p0.y + b * c1.y + c * c2.y + d * p3.y,
    };
}

/// The furthest a pointer may be from a line and still be on it, in
/// pixels: a line one pixel wide is impossible to hit exactly.
pub const line_grab = 6;

/// The link under a point, or null.
///
/// Distance to each segment. Linear in the links, which is fine at the
/// few hundred a machine has, and unlike the nodes there is no grid:
/// a line is not in one cell.
pub fn linkAt(g: *const Graph, p: *const Placement, v: *const View, rect: Rect, scale: f32, at: Point) ?usize {
    var best: ?usize = null;
    var best_d: f32 = line_grab * scale;
    for (g.edges.items, 0..) |edge, n| {
        const a = g.by_id.get(edge.from) orelse continue;
        const b = g.by_id.get(edge.to) orelse continue;
        const ba = p.boxOfNode(a) orelse continue;
        const bb = p.boxOfNode(b) orelse continue;
        const r = route(v, rect, scale, shifted(v, ba, p.boxes.items[ba]), shifted(v, bb, p.boxes.items[bb]));
        var d: f32 = std.math.floatMax(f32);
        for (0..r.segments()) |k| {
            d = @min(d, distanceToSegment(at, r.points[k], r.points[k + 1]));
        }
        if (d < best_d) {
            best_d = d;
            best = n;
        }
    }
    return best;
}

/// How far a point is from a line segment.
fn distanceToSegment(at: Point, from: zui.DrawList.Point, to: zui.DrawList.Point) f32 {
    const dx = to.x - from.x;
    const dy = to.y - from.y;
    const len2 = dx * dx + dy * dy;
    if (len2 == 0) return @sqrt((at.x - from.x) * (at.x - from.x) + (at.y - from.y) * (at.y - from.y));
    // How far along the segment the nearest point is, kept on it.
    var t = ((at.x - from.x) * dx + (at.y - from.y) * dy) / len2;
    t = std.math.clamp(t, 0, 1);
    const px = from.x + t * dx;
    const py = from.y + t * dy;
    return @sqrt((at.x - px) * (at.x - px) + (at.y - py) * (at.y - py));
}

/// The longest group name that can be remembered for folding. A
/// Compose project name is far shorter; a longer one is simply not
/// foldable rather than a reason to allocate in the draw path.
pub const max_group_name = 128;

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

    // Framed once, so a map arrives in view instead of at a corner,
    // and again whenever a filter changes what there is to see.
    // A zoom that the app's own widgets report has to be redrawn,
    // or the percentage beside the zoom buttons keeps saying what
    // the zoom was before the map framed itself. The app draws
    // nothing while idle, so "next frame" can be minutes away.
    const zoom_was = v.zoom;
    defer if (v.zoom != zoom_was) f.redrawIn(0);

    if (!v.framed) {
        v.fit(p, rect, f.scale);
    } else if (v.refit) {
        v.refit = false;
        v.fitTo(p, shownBounds(app, g, p), rect, f.scale);
    }

    // What the zoom buttons asked for, about the middle of the view:
    // they have no pointer to zoom about.
    if (v.zoom_by != 0) {
        v.zoomAbout(
            .{ rect.w / f.scale / 2, rect.h / f.scale / 2 },
            std.math.pow(f32, zoom_step, v.zoom_by),
        );
        v.zoom_by = 0;
    }

    // The wheel pans; Ctrl and the wheel zooms.
    //
    // This is what every canvas does, from Figma and Miro to the
    // service maps this one is modelled on, and zui's own scroll
    // event carries the modifiers for exactly this reason. A wheel
    // that zooms instead is the one thing that makes a canvas feel
    // wrong immediately: somebody nudges the wheel to look a little
    // further down and the whole map leaps at them.
    //
    // Shift sends the same wheel sideways, which is how a mouse with
    // one wheel reaches the right-hand side of a wide map.
    for (try f.scrolled(id)) |e| {
        const notches = if (e.steps_y != 0) e.steps_y else e.y / 50;
        if (e.mods.ctrl) {
            if (f.pointer) |pt| {
                // What is under the pointer stays under it, which is
                // the difference between a canvas that feels attached
                // to the pointer and one that does not.
                if (notches != 0) v.zoomAbout(.{
                    (pt.x - rect.x) / f.scale,
                    (pt.y - rect.y) / f.scale,
                }, std.math.pow(f32, zoom_step, -notches));
            }
            continue;
        }
        const by_y = if (e.steps_y != 0) e.steps_y * wheel_pan else e.y;
        const by_x = if (e.steps_x != 0) e.steps_x * wheel_pan else e.x;
        if (e.mods.shift) {
            v.pan[0] -= (by_y + by_x) / v.zoom;
        } else {
            v.pan[0] -= by_x / v.zoom;
            v.pan[1] -= by_y / v.zoom;
        }
    }

    // A press picks what is under it, and starts a pan. On a group's
    // own title bar it folds the group instead: that strip is the one
    // part of a group box that is not a node, so it is the one place a
    // click can mean something about the group as a whole.
    if (i.pressed) {
        const at = toDoc(v, rect, f.scale, i.pressed_at);
        const hit = p.hit(at[0], at[1]);
        // A second press on the same thing within `double_ms` is a
        // double click: on a node it drills in, on empty space it
        // comes back out. Every canvas tool uses that pair, and a
        // drill that can only be reached through a dropdown is one
        // nobody finds.
        const quick = f.time_ms - v.last_press_ms < double_ms;
        if (quick and std.meta.eql(hit, v.last_press_box)) {
            if (hit) |box| v.drill = box else v.drill_out = true;
        }
        v.last_press_ms = f.time_ms;
        v.last_press_box = hit;
        if (hit) |box| {
            v.selected = box;
            // A press on a node moves that node. Panning from a node
            // as well would mean a map where nothing can be put where
            // somebody wants it, and there is empty space everywhere
            // to pan from.
            v.dragging = box;
            v.drag = .{ 0, 0 };
            v.last = i.pressed_at;
        } else if (titleAt(p, v, rect, f.scale, i.pressed_at)) |name| {
            v.askToggle(name);
        } else {
            v.selected = null;
            v.panning = true;
            v.last = i.pressed_at;
        }
    }
    if (v.panning) {
        if (f.pointer) |pt| {
            v.pan[0] += (pt.x - v.last.x) / f.scale;
            v.pan[1] += (pt.y - v.last.y) / f.scale;
            v.last = pt;
        }
        if (!i.active) v.panning = false;
    }

    // Dragging a node. The pointer moves in pixels and the map is in
    // document units, so the zoom divides: a node has to stay under
    // the pointer at every zoom or the drag feels broken.
    if (v.dragging) |box| {
        if (f.pointer) |pt| {
            v.drag[0] += (pt.x - v.last.x) / f.scale / v.zoom;
            v.drag[1] += (pt.y - v.last.y) / f.scale / v.zoom;
            v.last = pt;
        }
        if (!i.active) {
            if (box < p.boxes.items.len and (v.drag[0] != 0 or v.drag[1] != 0)) {
                const node = p.boxes.items[box].node;
                if (node < g.nodes.items.len) {
                    if (app.layout_memory) |*m| {
                        _ = m.nudge(g.nodes.items[node].layout_key, v.drag) catch {};
                        v.dropped = true;
                    }
                }
            }
            v.dragging = null;
            v.drag = .{ 0, 0 };
        }
    }

    // What the pointer is over, for the hover outline.
    v.hover = if (f.pointer) |pt| hover: {
        if (pt.x < rect.x or pt.y < rect.y or pt.x >= rect.x + rect.w or pt.y >= rect.y + rect.h) break :hover null;
        const at = toDoc(v, rect, f.scale, pt);
        break :hover p.hit(at[0], at[1]);
    } else null;

    // And which link, but only where there is no node under the
    // pointer: a box is the thing somebody means to point at, and a
    // line passing behind it is not.
    v.hovered_link = if (v.hover == null and f.pointer != null)
        linkAt(g, p, v, rect, f.scale, f.pointer.?)
    else
        null;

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
            // Folds the project the selection is in, so this is not a
            // thing only a pointer can do.
            .c => if (v.selected) |sel| {
                if (sel < p.boxes.items.len) {
                    const box = p.boxes.items[sel];
                    const name = box.group orelse g.nodes.items[box.node].group;
                    if (name) |it| v.askToggle(it);
                }
            },
            // Figma's: Shift+1 frames everything, Shift+2 frames
            // what is selected. The bare f and 0 stay, because they
            // were here first and somebody may have learned them.
            .f => v.fit(p, rect, f.scale),
            .@"1" => if (mods.shift) v.fit(p, rect, f.scale),
            .@"2" => if (mods.shift) {
                if (v.selected) |sel| if (sel < p.boxes.items.len) {
                    v.frame(p.boxes.items[sel], rect, f.scale);
                };
            },
            .@"0" => v.fit(p, rect, f.scale),
            // Ctrl with plus and minus, about the middle of the view:
            // zooming without a pointer, which is what a keyboard has.
            .equal, .kp_add => if (mods.ctrl) v.zoomAbout(
                .{ rect.w / f.scale / 2, rect.h / f.scale / 2 },
                zoom_step,
            ),
            .minus, .kp_subtract => if (mods.ctrl) v.zoomAbout(
                .{ rect.w / f.scale / 2, rect.h / f.scale / 2 },
                1.0 / zoom_step,
            ),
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

/// How much of its colour a node keeps when it does not match the
/// filter. Low enough to recede, high enough that the shape of the map
/// is still readable: the reason a non-match fades rather than
/// vanishing is so somebody does not lose their place.
pub const faded = 0.22;

/// `color` mixed towards the background by `amount`.
fn dim(f: *zui.Ui.Frame, color: zui.Color, amount: f32) zui.Color {
    const bg = f.theme.colors.background;
    const mix = struct {
        fn at(a: u8, b: u8, t: f32) u8 {
            const x = @as(f32, @floatFromInt(a)) * t + @as(f32, @floatFromInt(b)) * (1 - t);
            return @intFromFloat(std.math.clamp(@round(x), 0, 255));
        }
    }.at;
    return .{
        .r = mix(color.r, bg.r, amount),
        .g = mix(color.g, bg.g, amount),
        .b = mix(color.b, bg.b, amount),
        .a = color.a,
    };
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
    // Its own surface, a shade off the window, with a line round it.
    // Without the line the map and the rail beside it are one flat
    // field and nothing says where the canvas begins, which matters
    // more now that the canvas is most of the window.
    const ground: zui.Color = if (f.theme.scheme == .dark) .hex(0x17171a) else .hex(0xf2f2f4);
    try f.draw(.{ .rect = .{ .bounds = rect, .color = ground } });

    // A grid of dots, the way a canvas anybody has used says "this is
    // a canvas you can move things on". It also does the work a plain
    // dark rectangle cannot: while panning or dragging, the dots are
    // the only thing that shows the map is moving under the pointer
    // rather than the nodes moving on a still background.
    try dots(f, v, rect);
    try f.draw(.{ .border = .{
        .bounds = rect,
        .color = f.theme.colors.border,
        .width = @max(1, @round(f.scale)),
        .radius = .all(0),
    } });

    // Everything after this is clipped to the map's own rectangle.
    //
    // The boxes were culled one by one, which skips a box that is
    // wholly outside and draws a straddling one over whatever is
    // beside the map; the links were never culled at all. That was
    // invisible only because the view was always framed round the
    // whole graph, so nothing reached the edge. Framing on a filter
    // put half a project across the Links panel immediately.
    try f.draw(.{ .push_clip = rect });
    defer f.draw(.pop_clip) catch {};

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

    // Each project is described as well as drawn: a box somebody can
    // fold has to be findable without seeing it, and `expanded` is
    // what says which way round it currently is.
    for (p.groups.items) |group| {
        const r = toScreen(v, rect, f.scale, .{ .node = 0, .x = group.x, .y = group.y, .w = group.w, .h = group.h });
        try f.describe(.{
            .role = .group,
            .label = group.name,
            .expandable = true,
            .expanded = true,
            .bounds = r,
        });
    }

    // Links next, so a box is drawn over them rather than under.
    for (g.edges.items, 0..) |edge, n| {
        const a = boxOfId(p, g, edge.from) orelse continue;
        const b = boxOfId(p, g, edge.to) orelse continue;
        const box_a = shifted(v, a, p.boxes.items[a]);
        const box_b = shifted(v, b, p.boxes.items[b]);
        const line = lineLook(g, edge, f);
        // An edge of the selected node is drawn bold; every other
        // edge thins to a hairline and fades back.
        //
        // This is how a service map answers "what is this attached
        // to" without hiding the rest of the machine: the picture
        // stays whole and one thread through it is picked out. It is
        // the gentler half of the same idea as narrowing, and it is
        // what "Everything" leaves somebody with when they have not
        // narrowed at all.
        const touches_pick = if (v.selected) |pick|
            pick == a or pick == b
        else
            false;
        const dulled = v.selected != null and !touches_pick;

        const hot = v.hovered_link == n;
        var width = if (hot) line.width * 2 else line.width;
        if (touches_pick) width *= 2;
        // A link fades with the things it joins: a bright line between
        // two faded boxes reads as a link to somewhere that matters,
        // which is the opposite of what it means here.
        // Both ends, not either. A node that is not on the map has no
        // links on the map: drawn with one end hidden, a link runs off
        // to a box that is not there, which says a container is
        // attached to something and refuses to say what.
        const both_shown = app.filter_mask.holds(p.boxes.items[a].node) and
            app.filter_mask.holds(p.boxes.items[b].node);
        if (app.filter_mask.filtering and !both_shown) continue;
        const line_color = if (dulled) dim(f, line.color, faded) else line.color;

        // Solid when the engine says so, dashed when melocal worked it
        // out. The difference has to be visible without reading the
        // colour, because a guess being mistaken for a fact is the
        // worst thing this map can do.
        const r = route(v, rect, f.scale, box_a, box_b);
        for (0..r.segments()) |k| {
            const from = r.points[k];
            const to = r.points[k + 1];
            if (from.x == to.x and from.y == to.y) continue;
            if (line.dashed) {
                try dashedLine(f, from, to, width, line_color, f.scale);
            } else {
                try f.draw(.{ .line = .{ .from = from, .to = to, .width = width, .color = line_color } });
            }
        }
    }

    const t = @max(1, @round(2 * f.scale));
    for (p.boxes.items, 0..) |raw_box, n| {
        const box = shifted(v, n, raw_box);
        const r = toScreen(v, rect, f.scale, box);
        // Off-screen boxes are skipped: a software renderer should not
        // be asked to clip a thousand rectangles it cannot show.
        if (r.x + r.w < rect.x or r.y + r.h < rect.y or r.x > rect.x + rect.w or r.y > rect.y + rect.h) continue;

        const node = g.nodes.items[box.node];
        // A folded box reports the worst of what it stands for, not the
        // state of whichever member happened to be first: a project
        // with one failed container in it is not a healthy project.
        const look = status_look.look(if (box.stands_for > 1) worstIn(g, p, n) else node.status);
        // A node that does not match the filter fades: it keeps its
        // place, its size and its shape, and loses its colour. The
        // layout does not hear about the filter at all, which is what
        // keeps the map still while somebody types.
        // Not drawn at all while a filter is on, rather than faded.
        //
        // Fading kept the shape of the machine behind what somebody
        // asked for, which sounded like context and was in fact three
        // hundred and seventy-five more boxes on the screen. Nobody
        // reads a faded box; everybody has to look past it.
        const lit = app.filter_mask.holds(box.node);
        if (app.filter_mask.filtering and !lit) continue;
        const tone: f32 = if (lit) 1 else faded;
        const look_color = if (lit) look.color(f.theme) else dim(f, look.color(f.theme), tone);
        const radius = @max(2, 4 * f.scale);

        try f.draw(.{ .rect = .{
            .bounds = r,
            .color = if (lit) f.theme.colors.surface else dim(f, f.theme.colors.surface, tone),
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

        // The kind, as a picture, on the left of the box.
        //
        // What something *is* reads faster as a shape than as a word,
        // and the words are long: "compose_service" and "volume" take
        // the same room as the name beside them. The name stays; this
        // only has to say which of five things somebody is looking at
        // before they read it.
        var text_left = r.x + 6 * f.scale;
        if (r.h > name_floor * f.scale and r.w > 52 * f.scale) {
            const side = @min(r.h - 8 * f.scale, 16 * f.scale);
            try zui.widgets.icon(f, .{
                .x = r.x + 6 * f.scale,
                .y = r.y + (r.h - side) / 2,
                .w = side,
                .h = side,
            }, iconFor(node.kind), .{ .color = look_color, .weight = 1.6 });
            text_left += side + 5 * f.scale;
        }

        // Text is most of what a frame costs here, so none of it is
        // drawn at a size it could not be read at: a name needs room
        // for a line, and the second line needs room for two. Zoomed
        // out the map is shapes and links, which is what it is for at
        // that distance anyway.
        const text_w = text_right - text_left;
        if (r.h > name_floor * f.scale and text_w > 0) {
            try zui.widgets.labelDraw(f, .{
                .x = text_left,
                .y = r.y + 4 * f.scale,
                .w = text_w,
                .h = @min(r.h, name_floor * f.scale),
            }, if (box.group) |name| name else node.name, .{
                .color = if (lit) f.theme.colors.text else dim(f, f.theme.colors.text, tone),
            });
        }
        if (r.h > caption_floor * f.scale and text_w > 0) {
            // What it is when nothing is wrong, and what is wrong when
            // something is: a reason belongs on the map, not only in
            // the panel, because the map is where somebody is looking.
            // A number on every node, the way a service map puts an
            // error rate on one.
            //
            // A node that says only what kind of thing it is gives a
            // reader nothing to compare it against, and comparing is
            // what a map is read for. The count of what a thing is
            // attached to is the number melocal actually has: what it
            // needs plus what needs it. Rates and latencies wait on
            // the stats stream (#16).
            //
            // A reason beats a number, because something being wrong
            // is the thing somebody came to find out.
            const under: []const u8 = if (box.stands_for > 1)
                foldedLine(f, g, p, n, box)
            else if (node.status.isBad())
                if (node.reason) |why| why else look.word
            else
                kindAndLinks(f, g, p, n, node.kind);
            try zui.widgets.labelDraw(f, .{
                .x = r.x + 6 * f.scale,
                .y = r.y + r.h / 2,
                .w = text_w,
                .h = r.h / 2,
            }, under, .{
                .role = .caption,
                .color = if (node.status.isBad())
                    look_color
                else if (lit)
                    f.theme.colors.text_muted
                else
                    dim(f, f.theme.colors.text_muted, tone),
            });
        }

        // A traced node gets a ring outside its box: solid for what
        // would break if this went, dashed for what this needs. The
        // difference is the shape, not the colour, for the same reason
        // a status is a shape first.
        if (app.reach) |reach| {
            const side = reach.sideOf(box.node);
            if (side != .none) {
                const pad = @round(3 * f.scale);
                const ring: Rect = .{ .x = r.x - pad, .y = r.y - pad, .w = r.w + 2 * pad, .h = r.h + 2 * pad };
                const ring_w = @max(1, @round(2 * f.scale));
                const ring_color: zui.Color = switch (side) {
                    .origin => f.theme.colors.accent,
                    .upstream, .both => f.theme.colors.invalid,
                    .downstream, .none => f.theme.colors.text,
                };
                switch (side) {
                    .downstream => try dashedRect(f, ring, ring_w, ring_color, f.scale),
                    else => try f.draw(.{ .border = .{
                        .bounds = ring,
                        .color = ring_color,
                        .width = if (side == .origin) ring_w * 2 else ring_w,
                        .radius = .all(radius + pad),
                    } }),
                }
            }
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

    // The hovered link's own words, by the pointer. A dashed line says
    // that melocal guessed; this says what it guessed from, which is
    // the thing somebody needs in order to disagree with it.
    if (v.hovered_link) |n| {
        if (n < g.edges.items.len and f.pointer != null) {
            try explain(f, rect, f.pointer.?, g, g.edges.items[n]);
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
        // Fading is nothing to a reader, so a filtered-out node is not
        // in the list at all. The filter is stated in words above the
        // map, which is how a reader knows anything is missing.
        if (!app.filter_mask.holds(box.node)) continue;
        const r = toScreen(v, rect, f.scale, box);
        if (r.x + r.w < rect.x or r.y + r.h < rect.y or r.x > rect.x + rect.w or r.y > rect.y + rect.h) continue;
        said += 1;

        const node = g.nodes.items[box.node];
        // A folded box reports the worst of what it stands for, not the
        // state of whichever member happened to be first: a project
        // with one failed container in it is not a healthy project.
        const look = status_look.look(if (box.stands_for > 1) worstIn(g, p, n) else node.status);
        const joined = linkCount(g, p, n);
        try f.describe(.{
            .role = .list_item,
            .label = if (box.group) |name|
                std.fmt.allocPrint(f.arena, "{s}, project, {s}", .{ name, foldedLine(f, g, p, n, box) }) catch name
            else
                traced(f, app, box.node, ui_text(f, node, look.word, joined)),
            .expandable = box.group != null,
            .expanded = false,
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
/// `text` with what the trace says about this node on the end.
///
/// The ring says it on screen; this says it to a reader, which is the
/// only way the two directions are distinguishable without sight.
fn traced(f: *zui.Ui.Frame, app: *const App, node: usize, text: []const u8) []const u8 {
    const reach = app.reach orelse return text;
    const side = reach.sideOf(node);
    if (side == .none) return text;
    return std.fmt.allocPrint(f.arena, "{s}, {s}", .{ text, trace_part.word(side) }) catch text;
}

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

/// A small panel by the pointer saying what a link is and why it is
/// drawn.
fn explain(f: *zui.Ui.Frame, rect: Rect, at: Point, g: *const Graph, edge: anytype) !void {
    const from = if (g.by_id.get(edge.from)) |n| g.nodes.items[n].name else edge.from;
    const to = if (g.by_id.get(edge.to)) |n| g.nodes.items[n].name else edge.to;
    const line1 = std.fmt.allocPrint(f.arena, "{s} {t} {s}", .{ from, edge.kind, to }) catch return;
    const line2 = switch (edge.confidence) {
        .declared => edge.evidence,
        .observed => edge.evidence,
        // Said in words, because a dashed line is only a convention and
        // nobody should have to know it to be warned.
        .inferred => std.fmt.allocPrint(f.arena, "a guess: {s}", .{edge.evidence}) catch edge.evidence,
    };

    const pad = 8 * f.scale;
    const row = zui.widgets.controlHeight(f);
    const w = @min(rect.w - 2 * pad, 360 * f.scale);
    const h = row * 2 + 2 * pad;

    // Kept inside the canvas, and below-right of the pointer unless
    // there is no room there.
    var x = at.x + 12 * f.scale;
    var y = at.y + 12 * f.scale;
    if (x + w > rect.x + rect.w) x = at.x - w - 12 * f.scale;
    if (y + h > rect.y + rect.h) y = at.y - h - 12 * f.scale;
    x = std.math.clamp(x, rect.x, rect.x + rect.w - w);
    y = std.math.clamp(y, rect.y, rect.y + rect.h - h);

    const panel: Rect = .{ .x = x, .y = y, .w = w, .h = h };
    try f.draw(.{ .rect = .{ .bounds = panel, .color = f.theme.colors.surface, .radius = .all(4 * f.scale) } });
    try f.draw(.{ .border = .{
        .bounds = panel,
        .color = f.theme.colors.border,
        .width = @max(1, f.scale),
        .radius = .all(4 * f.scale),
    } });
    try zui.widgets.labelDraw(f, .{ .x = x + pad, .y = y + pad, .w = w - 2 * pad, .h = row }, line1, .{
        .color = f.theme.colors.text,
    });
    try zui.widgets.labelDraw(f, .{ .x = x + pad, .y = y + pad + row, .w = w - 2 * pad, .h = row }, line2, .{
        .role = .caption,
        .color = if (edge.confidence == .inferred) links.guess_color else f.theme.colors.text_muted,
    });
}

/// The worst status among the nodes a box stands for.
fn worstIn(g: *const Graph, p: *const Placement, box: usize) model.Status {
    var out: model.Status = .ok;
    for (p.of_node.items, 0..) |b, node| {
        if (b != box) continue;
        out = status_look.worst(out, g.nodes.items[node].status);
    }
    return out;
}

/// What a folded box says under its name: a group's health, or how many
/// replicas were folded into it.
fn foldedLine(f: *zui.Ui.Frame, g: *const Graph, p: *const Placement, box: usize, b: Box) []const u8 {
    if (b.group != null) {
        var counts: status_look.Counts = .{};
        for (p.of_node.items, 0..) |at, node| {
            if (at != box) continue;
            counts.total += 1;
            counts.bad += @intFromBool(g.nodes.items[node].status.isBad());
        }
        const buf = f.arena.alloc(u8, 64) catch return "collapsed";
        return status_look.summary(buf, counts);
    }
    return std.fmt.allocPrint(f.arena, "{d} replicas", .{b.stands_for}) catch "replicas";
}

/// The height of a group's title strip, in document units: the part of
/// a group box that is not its contents.
pub const title_h = group_title;
const group_title = layout.group_pad;

/// The group whose title strip is under a pixel, if any.
pub fn titleAt(p: *const Placement, v: *const View, rect: Rect, scale: f32, at: Point) ?[]const u8 {
    for (p.groups.items) |group| {
        const r = toScreen(v, rect, scale, .{ .node = 0, .x = group.x, .y = group.y, .w = group.w, .h = group_title });
        if (at.x >= r.x and at.x < r.x + r.w and at.y >= r.y and at.y < r.y + r.h) return group.name;
    }
    return null;
}

/// A rectangle round everything the filter has left, and round what
/// those things are joined to.
///
/// The matches alone are the wrong frame. Narrowing to a project's
/// containers and framing only those puts every link it has pointing
/// off the edge of the window, which says a container is connected to
/// something without showing what. The far end of a drawn link is
/// part of the answer, so it is part of the picture.
fn shownBounds(app: *const App, g: *const Graph, p: *const Placement) Rect {
    if (!app.filter_mask.filtering or app.filter_mask.shown == 0) return .{ .x = 0, .y = 0, .w = 0, .h = 0 };

    var box_in: Bounds = .{};
    for (p.boxes.items) |box| {
        if (app.filter_mask.holds(box.node)) box_in.take(box);
    }
    // And the far end of every link that is drawn, which is every link
    // with one end in what matched.
    for (g.edges.items) |edge| {
        const a = boxOfId(p, g, edge.from) orelse continue;
        const b = boxOfId(p, g, edge.to) orelse continue;
        if (!app.filter_mask.holds(p.boxes.items[a].node)) continue;
        if (!app.filter_mask.holds(p.boxes.items[b].node)) continue;
        box_in.take(p.boxes.items[a]);
        box_in.take(p.boxes.items[b]);
    }
    return box_in.rect();
}

/// A rectangle grown to hold whatever is put in it.
const Bounds = struct {
    min_x: f32 = std.math.floatMax(f32),
    min_y: f32 = std.math.floatMax(f32),
    max_x: f32 = -std.math.floatMax(f32),
    max_y: f32 = -std.math.floatMax(f32),
    any: bool = false,

    fn take(b: *Bounds, box: Box) void {
        b.any = true;
        b.min_x = @min(b.min_x, box.x);
        b.min_y = @min(b.min_y, box.y);
        b.max_x = @max(b.max_x, box.x + box.w);
        b.max_y = @max(b.max_y, box.y + box.h);
    }

    fn rect(b: Bounds) Rect {
        if (!b.any) return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
        return .{ .x = b.min_x, .y = b.min_y, .w = b.max_x - b.min_x, .h = b.max_y - b.min_y };
    }
};

/// How far apart the dots are, in document units.
const dot_gap = 32;

/// The grid of dots under everything.
///
/// Drawn in document space so it moves and scales with the map, and
/// dropped entirely once the dots would be closer together than a few
/// pixels: at that point they are not a grid, they are a texture, and
/// a software renderer is being asked to fill the window one rectangle
/// at a time to make it.
fn dots(f: *zui.Ui.Frame, v: *const View, rect: Rect) !void {
    // The spacing doubles until the dots are far enough apart to be
    // dots. Zoomed out to fit four hundred nodes the grid is a tenth
    // of its size, and a fixed spacing would either vanish there or
    // be a solid fill. Doubling keeps the grid lined up with itself:
    // every coarser grid is a subset of the fine one, so the dots do
    // not shuffle sideways as somebody zooms.
    var gap: f32 = dot_gap;
    var step = gap * v.zoom * f.scale;
    while (step > 0 and step < 14 and gap < 1 << 14) {
        gap *= 2;
        step = gap * v.zoom * f.scale;
    }
    if (step < 14 or step > 4000) return;

    const colors = f.theme.colors;
    const ink = zui.Color.mix(colors.background, colors.text_muted, if (f.theme.scheme == .dark) 0.22 else 0.3);
    const size = @max(1, @round(f.scale));

    // The first dot at or after the left edge. The grid is pinned to
    // the document's origin, not the window's, so it does not crawl
    // when the map is panned.
    const origin_x = rect.x + v.pan[0] * f.scale;
    const origin_y = rect.y + v.pan[1] * f.scale;
    var x = origin_x + @floor((rect.x - origin_x) / step) * step;
    while (x < rect.x + rect.w) : (x += step) {
        if (x < rect.x) continue;
        var y = origin_y + @floor((rect.y - origin_y) / step) * step;
        while (y < rect.y + rect.h) : (y += step) {
            if (y < rect.y) continue;
            try f.draw(.{ .rect = .{
                .bounds = .{ .x = @round(x), .y = @round(y), .w = size, .h = size },
                .color = ink,
            } });
        }
    }
}

/// The picture for a kind of thing.
///
/// Lucide's own names, which happen to line up: a container is a
/// container, a volume is a drive, an image is the layers it is made
/// of. A kind with no picture of its own gets a plain box rather than
/// nothing, because a box missing its icon reads as a box that failed
/// to draw.
fn iconFor(kind: []const u8) zui.Icon {
    const lucide = zui.icons.lucide;
    const eql = std.mem.eql;
    if (eql(u8, kind, "container") or eql(u8, kind, "compose_service")) return lucide.container;
    if (eql(u8, kind, "volume") or eql(u8, kind, "bind")) return lucide.hard_drive;
    if (eql(u8, kind, "image")) return lucide.layers;
    if (eql(u8, kind, "network")) return lucide.network;
    if (eql(u8, kind, "port")) return lucide.plug;
    if (eql(u8, kind, "project") or eql(u8, kind, "compose_project")) return lucide.folder_git_2;
    return lucide.box;
}

/// A node's kind and how many things it is joined to.
///
/// Drawn into a buffer on the frame's arena, which lives until the
/// frame ends, so the slice is still good when the label is drawn.
fn kindAndLinks(
    f: *zui.Ui.Frame,
    g: *const Graph,
    p: *const Placement,
    box: usize,
    kind: []const u8,
) []const u8 {
    const joined = linkCount(g, p, box);
    if (joined == 0) return kind;
    const buf = f.arena.alloc(u8, kind.len + 24) catch return kind;
    return std.fmt.bufPrint(buf, "{s} · {d} linked", .{ kind, joined }) catch kind;
}
