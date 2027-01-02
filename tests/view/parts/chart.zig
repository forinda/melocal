// SPDX-License-Identifier: MIT

//! Charts melocal can actually draw (#48).
//!
//! Drawn into a real headless frame and the draw list read back,
//! because a chart that compiles and draws nothing looks exactly like
//! a chart of no data, and the difference is the whole point of the
//! file.

const std = @import("std");
const testing = std.testing;
const zui = @import("zui");
const melocal = @import("melocal");

const subject = melocal.view.chart;
const Rect = zui.DrawList.Rect;

const red: zui.Color = .hex(0xef8098);
const blue: zui.Color = .hex(0x8b9bff);
const green: zui.Color = .hex(0x78c49a);

/// Runs one shape inside a frame and hands its draw list to `each`.
///
/// No window and no screen: these shapes draw straight onto a frame,
/// which is also how a `ui.custom` hands one over, so this is the
/// real path rather than a stand-in for it.
fn drawn(
    box: Rect,
    data: anytype,
    comptime paint: fn (*zui.Ui.Frame, Rect, @TypeOf(data)) void,
    comptime each: fn (*const zui.DrawList) anyerror!void,
) !void {
    var ui = zui.Ui.init(testing.allocator);
    defer ui.deinit();
    var f = try ui.begin(400, 300, 1);
    paint(&f, box, data);
    try each(&f.list);
}

test "a donut draws one arc for each slice, over a ground" {
    const Check = struct {
        fn go(list: *const zui.DrawList) !void {
            var paths: usize = 0;
            for (list.commands.items) |c| if (c == .path) {
                paths += 1;
            };
            // Three slices and the ground behind them.
            try testing.expectEqual(@as(usize, 4), paths);
        }
    };
    try drawn(
        .{ .x = 0, .y = 0, .w = 120, .h = 120 },
        @as([]const subject.Slice, &.{
            .{ .label = "running", .value = 2, .color = green },
            .{ .label = "stopped", .value = 35, .color = blue },
            .{ .label = "failed", .value = 9, .color = red },
        }),
        subject.donut,
        Check.go,
    );
}

test "a donut of nothing draws nothing at all" {
    const Check = struct {
        fn go(list: *const zui.DrawList) !void {
            for (list.commands.items) |c| try testing.expect(c != .path);
        }
    };
    // An empty set: a caller with no data writes a sentence instead,
    // because empty axes read as a measured zero.
    try drawn(.{ .x = 0, .y = 0, .w = 120, .h = 120 }, @as([]const subject.Slice, &.{}), subject.donut, Check.go);
    // And a set that is all zeroes, which is not the same thing as
    // no set but is just as undrawable.
    try drawn(
        .{ .x = 0, .y = 0, .w = 120, .h = 120 },
        @as([]const subject.Slice, &.{.{ .label = "none", .value = 0, .color = red }}),
        subject.donut,
        Check.go,
    );
}

test "a donut too small to read is not drawn as a smudge" {
    const Check = struct {
        fn go(list: *const zui.DrawList) !void {
            for (list.commands.items) |c| try testing.expect(c != .path);
        }
    };
    try drawn(
        .{ .x = 0, .y = 0, .w = 14, .h = 14 },
        @as([]const subject.Slice, &.{.{ .label = "one", .value = 1, .color = red }}),
        subject.donut,
        Check.go,
    );
}

test "a gauge draws its ground and its fill, and nothing extra at zero" {
    const Full = struct {
        fn go(list: *const zui.DrawList) !void {
            var paths: usize = 0;
            for (list.commands.items) |c| if (c == .path) {
                paths += 1;
            };
            try testing.expectEqual(@as(usize, 2), paths);
        }
    };
    const Empty = struct {
        fn go(list: *const zui.DrawList) !void {
            var paths: usize = 0;
            for (list.commands.items) |c| if (c == .path) {
                paths += 1;
            };
            // The ground alone: a gauge at nothing is still a gauge.
            try testing.expectEqual(@as(usize, 1), paths);
        }
    };
    const box: Rect = .{ .x = 0, .y = 0, .w = 120, .h = 60 };
    const At = struct {
        fn half(f: *zui.Ui.Frame, b: Rect, _: void) void {
            subject.gauge(f, b, 0.31, blue);
        }
        fn none(f: *zui.Ui.Frame, b: Rect, _: void) void {
            subject.gauge(f, b, 0, blue);
        }
        fn over(f: *zui.Ui.Frame, b: Rect, _: void) void {
            // A machine reporting more than its own limit is a
            // machine to draw, not a reason to crash.
            subject.gauge(f, b, 1.4, blue);
        }
    };
    try drawn(box, {}, At.half, Full.go);
    try drawn(box, {}, At.none, Empty.go);
    try drawn(box, {}, At.over, Full.go);
}

test "bars are measured against the largest, not the sum" {
    const Check = struct {
        fn go(list: *const zui.DrawList) !void {
            var widths: [6]f32 = undefined;
            var n: usize = 0;
            for (list.commands.items) |c| if (c == .rect) {
                if (n < widths.len) widths[n] = c.rect.bounds.w;
                n += 1;
            };
            // A ground and a fill for each of three bars.
            try testing.expectEqual(@as(usize, 6), n);
            // The first bar is the biggest, so its fill is the full
            // width. Against the sum it would be a third of it, and
            // a ranking whose winner fills a third of the box is a
            // ranking nobody can read.
            try testing.expectApproxEqAbs(@as(f32, 200), widths[1], 0.5);
            try testing.expectApproxEqAbs(@as(f32, 100), widths[3], 0.5);
        }
    };
    try drawn(
        .{ .x = 0, .y = 0, .w = 200, .h = 90 },
        @as([]const subject.Slice, &.{
            .{ .label = "pichafiti", .value = 3, .color = red },
            .{ .label = "icd", .value = 1.5, .color = red },
            .{ .label = "dev", .value = 0.75, .color = red },
        }),
        struct {
            fn go(f: *zui.Ui.Frame, b: Rect, d: []const subject.Slice) void {
                subject.bars(f, b, d, 3);
            }
        }.go,
        Check.go,
    );
}

test "a stack's parts add up to its whole" {
    const Check = struct {
        fn go(list: *const zui.DrawList) !void {
            var sum: f32 = 0;
            var n: usize = 0;
            for (list.commands.items) |c| if (c == .rect) {
                n += 1;
                // The first rect is the row itself.
                if (n > 1) sum += c.rect.bounds.w;
            };
            try testing.expectEqual(@as(usize, 4), n);
            try testing.expectApproxEqAbs(@as(f32, 300), sum, 0.5);
        }
    };
    try drawn(
        .{ .x = 0, .y = 0, .w = 300, .h = 12 },
        @as([]const subject.Slice, &.{
            .{ .label = "running", .value = 2, .color = green },
            .{ .label = "stopped", .value = 35, .color = blue },
            .{ .label = "failed", .value = 9, .color = red },
        }),
        subject.stack,
        Check.go,
    );
}

test "one sample is not a line" {
    const Check = struct {
        fn go(list: *const zui.DrawList) !void {
            for (list.commands.items) |c| try testing.expect(c != .path);
        }
    };
    // Drawing it flat would say the measure has been steady, when
    // nobody has looked at it twice.
    try drawn(
        .{ .x = 0, .y = 0, .w = 200, .h = 100 },
        @as([]const subject.Series, &.{.{
            .label = "images",
            .points = &.{.{ .x = 0, .y = 41 }},
            .color = blue,
        }}),
        subject.line,
        Check.go,
    );
}

test "a filled line draws its area under its stroke" {
    const Check = struct {
        fn go(list: *const zui.DrawList) !void {
            var area_first = false;
            var seen_area = false;
            for (list.commands.items) |c| if (c == .path) {
                if (c.path.stroke == null) {
                    seen_area = true;
                    area_first = true;
                } else if (!seen_area) {
                    area_first = false;
                }
            };
            try testing.expect(seen_area);
            try testing.expect(area_first);
        }
    };
    try drawn(
        .{ .x = 0, .y = 0, .w = 200, .h = 100 },
        @as([]const subject.Series, &.{.{
            .label = "images",
            .points = &.{ .{ .x = 0, .y = 33 }, .{ .x = 1, .y = 37 }, .{ .x = 2, .y = 41 } },
            .color = blue,
            .fill = true,
        }}),
        subject.line,
        Check.go,
    );
}

test "two series are scaled against each other, not each to itself" {
    var ui = zui.Ui.init(testing.allocator);
    defer ui.deinit();
    var f = try ui.begin(400, 300, 1);

    const box: Rect = .{ .x = 0, .y = 0, .w = 200, .h = 100 };
    subject.line(&f, box, &.{
        .{ .label = "images", .points = &.{ .{ .x = 0, .y = 40 }, .{ .x = 1, .y = 40 } }, .color = blue },
        .{ .label = "volumes", .points = &.{ .{ .x = 0, .y = 10 }, .{ .x = 1, .y = 10 } }, .color = green },
    });
    const list = &f.list;

    var ys: [2]f32 = .{ 0, 0 };
    var n: usize = 0;
    for (list.commands.items) |c| if (c == .path) {
        if (c.path.segments.len > 0 and c.path.segments[0] == .move and n < 2) {
            ys[n] = c.path.segments[0].move.y;
            n += 1;
        }
    };
    try testing.expectEqual(@as(usize, 2), n);
    // 40 of a 40 high scale is the top; 10 of it is three quarters
    // down. Scaled each to itself they would both be the top line,
    // and the whole point of two series is reading one against the
    // other.
    try testing.expectApproxEqAbs(@as(f32, 0), ys[0], 0.5);
    try testing.expectApproxEqAbs(@as(f32, 75), ys[1], 0.5);
}

test "a treemap fills its box and keeps the order it was given" {
    var ui = zui.Ui.init(testing.allocator);
    defer ui.deinit();
    var f = try ui.begin(400, 300, 1);

    const data: []const subject.Slice = &.{
        .{ .label = "dockurr/windows", .value = 6.8, .color = blue },
        .{ .label = "pgvector", .value = 4.1, .color = blue },
        .{ .label = "ollama", .value = 3.9, .color = blue },
        .{ .label = "seaweedfs", .value = 2.6, .color = blue },
        .{ .label = "clamav", .value = 1.9, .color = blue },
    };
    var out: [5]Rect = undefined;
    subject.treemap(&f, .{ .x = 0, .y = 0, .w = 300, .h = 200 }, data, 0, &out);

    // Every tile has room, and the biggest value got the biggest
    // tile: the order is the caller's, and a treemap whose first
    // tile is not its largest is a treemap nobody can scan.
    var area: f32 = 0;
    for (out) |r| {
        try testing.expect(r.w > 0 and r.h > 0);
        area += r.w * r.h;
    }
    try testing.expectApproxEqAbs(@as(f32, 300 * 200), area, 1);
    try testing.expect(out[0].w * out[0].h > out[4].w * out[4].h);
}

test "a treemap of one thing is that thing, less the gap" {
    var ui = zui.Ui.init(testing.allocator);
    defer ui.deinit();
    var f = try ui.begin(400, 300, 1);

    var out: [1]Rect = undefined;
    subject.treemap(&f, .{ .x = 10, .y = 20, .w = 100, .h = 50 }, &.{
        .{ .label = "only", .value = 1, .color = blue },
    }, 4, &out);

    try testing.expectEqual(@as(f32, 10), out[0].x);
    try testing.expectEqual(@as(f32, 96), out[0].w);
    try testing.expectEqual(@as(f32, 46), out[0].h);
}
