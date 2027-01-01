// SPDX-License-Identifier: MIT

//! The app's state and its screen.
//!
//! zui is immediate mode: `screen` is built from this state every frame,
//! and events come back as `Msg` values for `update`. Right now there is
//! no state, because nothing is connected; the first real state is the
//! graph ([E3], #17).

const std = @import("std");
const zui = @import("zui");

const App = @This();

/// What the screen asks for.
///
/// `noop` is here because zui cannot build an app whose `Msg` is an empty
/// enum: the enum is uninstantiable, so `builder`'s queue of sent
/// messages is too, and it fails inside `std.sort` rather than saying so.
/// It goes when #11 adds the shell's real messages.
pub const Msg = enum { noop };

/// The builder bound to this app. Widgets are `ui.label(...)`,
/// `ui.button(...)`, and messages are sent with `.on(.click, .msg)`.
pub const Ui = zui.builder.Ui(App);

/// Changes the state for a message, after the frame's widgets.
pub fn update(_: *App, msg: Msg) void {
    switch (msg) {
        .noop => {},
    }
}

/// The window: a padded column with the name and what it will become.
/// [E4] replaces this with the map, [E5] the side panel beside it.
fn screen(_: *const App, ui: *Ui) void {
    _ = ui.root().set(.padding, .all(.xl)).set(.gap, .md).mount(.{
        ui.label("melocal").set(.role, .title),
        ui.label("Docker and Kubernetes as one live map. Nothing is drawn yet."),
    });
}

/// Builds one frame. Passed to `zui.Ui.run`.
pub fn build(app: *App, f: *zui.Ui.Frame) !void {
    f.title = "melocal";
    try zui.builder.render(f, app, screen);
}

test "the window opens, names itself and is accessible" {
    const gpa = std.testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();

    var w: zui.headless.Window = try .open(gpa, 800, 600, 1);
    defer w.close();

    var app: App = .{};
    try ui.run(std.testing.io, &w, &app, build);

    var audit = try zui.testing.audit(gpa, .fromUi(&ui, w.bitmap()));
    defer audit.deinit();
    try audit.expectAccessible(.{});
}
