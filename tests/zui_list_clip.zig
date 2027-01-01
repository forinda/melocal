// SPDX-License-Identifier: MIT

//! A zui bug, kept here so it is not rediscovered: a list whose height
//! is not a whole number of rows draws its last row past its own
//! bottom edge, over whatever is laid out below it.
//!
//! Filed as forinda/z-ui#1124. It shows up in the links panel, where
//! the last row lands on top of the separator and the "Why this link"
//! heading under it. There is nothing to do about it from this side:
//! a list's height is whatever the column gives it, and rounding it
//! to a whole number of rows would need the row height, which the app
//! does not set.
//!
//! The test is written as it should pass and skipped, so it starts
//! failing the day zui fixes this and the skip can go.

const std = @import("std");
const zui = @import("zui");

const App = struct {
    gpa: std.mem.Allocator,
    picked: usize = 0,
};

const Ui = zui.builder.Ui(App);

fn rowOf(_: *const App, ui: *Ui, i: usize) Ui.Node {
    return ui.label(ui.fmt("row {d}", .{i})).node();
}

fn screen(app: *const App, ui: *Ui) void {
    _ = ui.root().set(.padding, .all(.md)).set(.gap, .sm).mount(.{
        ui.list(200, .picked, rowOf)
            .set(.label, "the list")
            .set(.height, .grow),
        ui.separator(),
        ui.label("under the list").set(.weight, .bold),
    });
    _ = app;
}

fn build(app: *App, f: *zui.Ui.Frame) !void {
    try zui.builder.render(f, app, screen);
}

test "a list does not draw its last row outside itself" {
    if (true) return error.SkipZigTest; // forinda/z-ui#1124
    const gpa = std.testing.allocator;
    // A height chosen so the list's area is not a whole number of
    // rows; any such height will do.
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var w: zui.headless.Window = try .open(gpa, 400, 413, 1);
    defer w.close();

    var app: App = .{ .gpa = gpa };
    try ui.run(std.testing.io, &w, &app, build);

    const list = try zui.testing.Finder.of(&ui).one(.{ .label = "the list" });
    const rows = try zui.testing.Finder.of(&ui).all(gpa, .{ .role = .list_item });
    defer gpa.free(rows);

    const bottom = list.bounds.y + list.bounds.h;
    for (rows) |r| {
        if (r.bounds.y + r.bounds.h > bottom + 1) {
            std.debug.print("the list ends at y={d:.0}; \"{s}\" is drawn to y={d:.0}\n", .{
                bottom, r.label, r.bounds.y + r.bounds.h,
            });
            return error.RowDrawnOutsideTheList;
        }
    }
}
