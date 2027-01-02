// SPDX-License-Identifier: MIT

//! Charts melocal can actually draw (#48).
//!
//! zui has a vector path draw command, so an arc is a real arc: a
//! donut is a stroked ring and a gauge is half of one, not a row of
//! little rectangles pretending.
//!
//! Every shape here takes its data as a slice of `Slice` and draws
//! nothing for an empty one. That is deliberate. A chart with no data
//! should be a sentence saying so, which the caller writes, not an
//! empty pair of axes: axes with nothing between them read as "zero"
//! to everyone who glances at them, and zero is a measurement.
//!
//! Nothing here invents a number. Where melocal has not measured
//! something yet, the caller passes no samples and writes the
//! sentence.
//!
//! Colours are the caller's, but `paletteFor` gives a set whose
//! members differ in lightness as well as hue, because a reader who
//! cannot tell red from green still has to tell a failure from a
//! success.

const std = @import("std");
const zui = @import("zui");

const Rect = zui.DrawList.Rect;
const Point = zui.DrawList.Point;
const Color = zui.Color;
const path = zui.path;

/// One labelled quantity: a slice of a donut, a bar, a tile.
pub const Slice = struct {
    label: []const u8,
    value: f64,
    color: Color,
};

/// One point of a series, `x` being any increasing measure (a time in
/// milliseconds, a sample number).
pub const Point2 = struct { x: f64, y: f64 };

/// A named series for `line`.
pub const Series = struct {
    label: []const u8,
    points: []const Point2,
    color: Color,
    /// Fill the area under it, faintly. For one series over a ground;
    /// switch it off when several overlap or they hide each other.
    fill: bool = false,
};

/// How thick a donut's ring is, as a fraction of its radius.
pub const ring = 0.34;
/// The arc a gauge sweeps, in radians: half a turn.
pub const gauge_sweep = std.math.pi;
/// How faint the area under a filled line is.
pub const area_alpha = 0.16;

/// The sum of a set's values, which several shapes need and none
/// should trust a caller to have got right.
pub fn total(data: []const Slice) f64 {
    var sum: f64 = 0;
    for (data) |d| sum += @max(0, d.value);
    return sum;
}

/// A ring of slices with a hole, the hole left for the caller's own
/// label.
///
/// Nothing is drawn for an empty set, for one that sums to zero, or
/// for a box too small to hold a readable ring: a ring under a few
/// pixels across is a smudge that says less than the number would.
pub fn donut(f: *zui.Ui.Frame, box: Rect, data: []const Slice) void {
    const sum = total(data);
    if (data.len == 0 or sum <= 0) return;

    const size = @min(box.w, box.h);
    if (size < 24 * f.scale) return;

    const r_out = size / 2;
    const width = @max(2 * f.scale, r_out * ring);
    const r = r_out - width / 2;
    const center: Point = .{ .x = box.x + box.w / 2, .y = box.y + box.h / 2 };

    // The ground, so a set that does not reach all the way round
    // reads as a part of a whole rather than as the whole.
    arc(f, center, r, 0, std.math.tau, width, f.theme.colors.surface, .butt);

    var at: f32 = -std.math.pi / 2.0; // twelve o'clock
    for (data) |d| {
        const share = @max(0, d.value) / sum;
        if (share <= 0) continue;
        const sweep: f32 = @floatCast(share * std.math.tau);
        arc(f, center, r, at, sweep, width, d.color, .butt);
        at += sweep;
    }
}

/// Half a ring, filled to `fraction` of its sweep: one measure
/// against its limit.
///
/// `fraction` outside 0..1 is clamped rather than refused, because a
/// machine reporting 101% of something is a machine to draw, not a
/// crash.
pub fn gauge(f: *zui.Ui.Frame, box: Rect, fraction: f64, color: Color) void {
    const size = @min(box.w, box.h * 2);
    if (size < 24 * f.scale) return;

    const r_out = size / 2;
    const width = @max(3 * f.scale, r_out * ring);
    const r = r_out - width / 2;
    // The arc's ends sit on the bottom edge, so its middle is the top
    // of the box and the figure goes under it.
    const center: Point = .{ .x = box.x + box.w / 2, .y = box.y + box.h - width / 2 };

    arc(f, center, r, std.math.pi, gauge_sweep, width, f.theme.colors.surface, .round);
    const part = std.math.clamp(fraction, 0, 1);
    if (part <= 0) return;
    arc(f, center, r, std.math.pi, @floatCast(gauge_sweep * part), width, color, .round);
}

/// Horizontal bars, longest first as the caller ordered them, each as
/// wide as its share of the largest.
///
/// Against the largest rather than the sum, because a ranking is read
/// for which is biggest, and against a sum of many small things every
/// bar is a sliver.
pub fn bars(f: *zui.Ui.Frame, box: Rect, data: []const Slice, gap: f32) void {
    if (data.len == 0 or box.h <= 0) return;
    var top: f64 = 0;
    for (data) |d| top = @max(top, @max(0, d.value));
    if (top <= 0) return;

    const n: f32 = @floatFromInt(data.len);
    const h = (box.h - gap * (n - 1)) / n;
    if (h < 2 * f.scale) return;

    for (data, 0..) |d, i| {
        const y = box.y + (@as(f32, @floatFromInt(i))) * (h + gap);
        const w: f32 = @floatCast(@as(f64, box.w) * (@max(0, d.value) / top));
        f.draw(.{ .rect = .{
            .bounds = .{ .x = box.x, .y = y, .w = box.w, .h = h },
            .color = f.theme.colors.surface,
            .radius = .all(h / 2),
        } }) catch return;
        if (w <= 0) continue;
        f.draw(.{ .rect = .{
            .bounds = .{ .x = box.x, .y = y, .w = @max(w, h), .h = h },
            .color = d.color,
            .radius = .all(h / 2),
        } }) catch return;
    }
}

/// One row split into its parts: the whole is the row, each part its
/// share.
pub fn stack(f: *zui.Ui.Frame, box: Rect, data: []const Slice) void {
    const sum = total(data);
    if (data.len == 0 or sum <= 0 or box.w <= 0) return;

    const r = box.h / 2;
    f.draw(.{ .rect = .{ .bounds = box, .color = f.theme.colors.surface, .radius = .all(r) } }) catch return;

    var x = box.x;
    for (data) |d| {
        const w: f32 = @floatCast(@as(f64, box.w) * (@max(0, d.value) / sum));
        if (w <= 0) continue;
        // Square ends inside the row; the rounding is the row's own,
        // and a rounded part in the middle would cut the row in two.
        f.draw(.{ .rect = .{
            .bounds = .{ .x = x, .y = box.y, .w = w, .h = box.h },
            .color = d.color,
        } }) catch return;
        x += w;
    }
}

/// One or more series over a shared x, each scaled to the highest y
/// of all of them so they can be read against each other.
///
/// A series of fewer than two points draws nothing: one sample is not
/// a line, and drawing it as a flat one says the measure has been
/// steady when nobody has looked twice.
pub fn line(f: *zui.Ui.Frame, box: Rect, series: []const Series) void {
    if (series.len == 0 or box.w <= 0 or box.h <= 0) return;

    var lo_x: f64 = std.math.floatMax(f64);
    var hi_x: f64 = -std.math.floatMax(f64);
    var hi_y: f64 = 0;
    var any = false;
    for (series) |s| {
        if (s.points.len < 2) continue;
        any = true;
        for (s.points) |p| {
            lo_x = @min(lo_x, p.x);
            hi_x = @max(hi_x, p.x);
            hi_y = @max(hi_y, p.y);
        }
    }
    if (!any or hi_x <= lo_x or hi_y <= 0) return;

    for (series) |s| {
        if (s.points.len < 2) continue;
        var b: path.Builder = .init(f.arena);
        for (s.points, 0..) |p, i| {
            const at = atOf(box, p, lo_x, hi_x, hi_y);
            if (i == 0) b.moveTo(at) catch return else b.lineTo(at) catch return;
        }
        if (s.fill) {
            var a: path.Builder = .init(f.arena);
            for (s.points, 0..) |p, i| {
                const at = atOf(box, p, lo_x, hi_x, hi_y);
                if (i == 0) a.moveTo(at) catch return else a.lineTo(at) catch return;
            }
            a.lineTo(.{ .x = box.x + box.w, .y = box.y + box.h }) catch return;
            a.lineTo(.{ .x = box.x, .y = box.y + box.h }) catch return;
            a.close() catch return;
            f.draw(.{ .path = .{
                .segments = a.segments.items,
                .paint = .{ .solid = s.color.fade(area_alpha) },
            } }) catch return;
        }
        f.draw(.{ .path = .{
            .segments = b.segments.items,
            .paint = .{ .solid = s.color },
            .stroke = .{ .width = 2 * f.scale, .join = .round, .cap = .round },
        } }) catch return;
    }
}

/// Rectangles sized by value, laid out so each is about as wide as it
/// is tall.
///
/// The slice-and-dice split: take items off the front until they fill
/// about half what is left, give them half the box along its longer
/// side, and do the same with the rest. Not the squarest layout
/// anyone knows, but it keeps the caller's order, which matters when
/// the order is "biggest first" and somebody is looking for the
/// biggest.
pub fn treemap(f: *zui.Ui.Frame, box: Rect, data: []const Slice, gap: f32, out: ?[]Rect) void {
    if (data.len == 0) return;
    if (out) |o| std.debug.assert(o.len >= data.len);
    cut(f, box, data, total(data), gap, out, 0);
}

fn cut(f: *zui.Ui.Frame, box: Rect, data: []const Slice, sum: f64, gap: f32, out: ?[]Rect, first: usize) void {
    if (data.len == 0 or sum <= 0 or box.w <= 1 or box.h <= 1) return;
    if (data.len == 1) {
        const r: Rect = .{
            .x = box.x,
            .y = box.y,
            .w = @max(0, box.w - gap),
            .h = @max(0, box.h - gap),
        };
        if (out) |o| o[first] = r;
        f.draw(.{ .rect = .{ .bounds = r, .color = data[0].color, .radius = .all(3 * f.scale) } }) catch {};
        return;
    }

    // The front of the list, up to about half the value.
    var head: f64 = 0;
    var n: usize = 0;
    while (n < data.len - 1 and head + @max(0, data[n].value) <= sum / 2) : (n += 1) {
        head += @max(0, data[n].value);
    }
    if (n == 0) {
        n = 1;
        head = @max(0, data[0].value);
    }
    const share: f32 = @floatCast(head / sum);

    if (box.w >= box.h) {
        const w = box.w * share;
        cut(f, .{ .x = box.x, .y = box.y, .w = w, .h = box.h }, data[0..n], head, gap, out, first);
        cut(f, .{ .x = box.x + w, .y = box.y, .w = box.w - w, .h = box.h }, data[n..], sum - head, gap, out, first + n);
    } else {
        const h = box.h * share;
        cut(f, .{ .x = box.x, .y = box.y, .w = box.w, .h = h }, data[0..n], head, gap, out, first);
        cut(f, .{ .x = box.x, .y = box.y + h, .w = box.w, .h = box.h - h }, data[n..], sum - head, gap, out, first + n);
    }
}

/// Where a point sits in a box, y up.
fn atOf(box: Rect, p: Point2, lo_x: f64, hi_x: f64, hi_y: f64) Point {
    const fx: f32 = @floatCast((p.x - lo_x) / (hi_x - lo_x));
    const fy: f32 = @floatCast(@max(0, p.y) / hi_y);
    return .{ .x = box.x + box.w * fx, .y = box.y + box.h * (1 - fy) };
}

/// One stroked arc: `from` radians, sweeping `sweep` radians
/// clockwise, at radius `r`.
///
/// Drawn in pieces rather than with one `arcTo`, because an arc of
/// more than half a turn needs its large-arc flag set and an arc of
/// exactly a full turn has the same start and end point, which no
/// single arc segment can express. Quarter turns at most sidesteps
/// both and costs four segments for a whole ring.
fn arc(
    f: *zui.Ui.Frame,
    center: Point,
    r: f32,
    from: f32,
    sweep: f32,
    width: f32,
    color: Color,
    cap: path.Cap,
) void {
    if (r <= 0 or sweep <= 0) return;
    const quarter = std.math.pi / 2.0;
    const steps: usize = @intFromFloat(@ceil(sweep / quarter));
    const step = sweep / @as(f32, @floatFromInt(steps));

    var b: path.Builder = .init(f.arena);
    b.moveTo(on(center, r, from)) catch return;
    for (0..steps) |i| {
        const to = from + step * @as(f32, @floatFromInt(i + 1));
        b.arcTo(r, r, 0, false, true, on(center, r, to)) catch return;
    }
    f.draw(.{ .path = .{
        .segments = b.segments.items,
        .paint = .{ .solid = color },
        .stroke = .{ .width = width, .cap = cap, .join = .round },
    } }) catch return;
}

fn on(center: Point, r: f32, angle: f32) Point {
    return .{ .x = center.x + r * @cos(angle), .y = center.y + r * @sin(angle) };
}
