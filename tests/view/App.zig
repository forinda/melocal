// SPDX-License-Identifier: MIT

//! Tests for `src/view/App.zig`.

const std = @import("std");
const melocal = @import("melocal");
const zui = @import("zui");
const Docker = melocal.docker.Client;
const model = melocal.docker.model;
const events = melocal.docker.events;
const commands = melocal.view.commands;
const settings = melocal.store.settings;
const activity = melocal.store.activity;
const Graph = melocal.graph.Graph;
const graph_docker = melocal.graph.docker;
const subject = melocal.view.App;

const init = subject.init;

const build = subject.build;

const testing = std.testing;

test "the window opens, names itself and is accessible" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();

    var w: zui.headless.Window = try .open(gpa, 800, 600, 1);
    defer w.close();

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();

    var app = init(gpa, testing.io, &env);
    defer app.deinit();

    try ui.run(testing.io, &w, &app, build);

    var audit = try zui.testing.audit(gpa, .fromUi(&ui, w.bitmap()));
    defer audit.deinit();
    try audit.expectAccessible(.{});
}

test "an engine that is not there is explained, not named" {
    const gpa = testing.allocator;

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("DOCKER_HOST", "unix:///definitely/not/a/socket");

    var app = init(gpa, testing.io, &env);
    defer app.deinit();

    try testing.expect(!app.engine.up);
    try testing.expect(app.engine.text().len > 0);
    // The message says what to do about it, not which Zig error it was.
    try testing.expect(std.mem.indexOf(u8, app.engine.text(), "Error") == null);
    try testing.expect(std.mem.indexOf(u8, app.engine.text(), "error.") == null);
}

test "a transport we do not speak is refused with a message" {
    const gpa = testing.allocator;

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("DOCKER_HOST", "tcp://127.0.0.1:2375");

    var app = init(gpa, testing.io, &env);
    defer app.deinit();

    try testing.expect(!app.engine.up);
    try testing.expect(std.mem.indexOf(u8, app.engine.text(), "unix sockets") != null);
}

test "with no engine the screen offers a retry, and it can be pressed" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();

    var w: zui.headless.Window = try .open(gpa, 800, 600, 1);
    defer w.close();

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("DOCKER_HOST", "unix:///definitely/not/a/socket");

    var app = init(gpa, testing.io, &env);
    defer app.deinit();
    try ui.run(testing.io, &w, &app, build);

    // The reason is on screen, not only in the state.
    _ = try zui.testing.Finder.of(&ui).one(.{ .label_contains = "not running" });

    const again = try zui.testing.Finder.of(&ui).one(.{ .role = .button, .label = "Try again" });
    zui.testing.click(&w, again);
    try ui.run(testing.io, &w, &app, build);

    // Still down, and still offering to try: the press changed nothing
    // but did not break anything either.
    try testing.expect(!app.engine.up);
    _ = try zui.testing.Finder.of(&ui).one(.{ .role = .button, .label = "Try again" });
}

test "against the engine on this machine, its version reaches the screen" {
    const gpa = testing.allocator;
    std.Io.Dir.accessAbsolute(testing.io, Docker.default_socket, .{}) catch return error.SkipZigTest;

    var ui = zui.Ui.init(gpa);
    defer ui.deinit();

    var w: zui.headless.Window = try .open(gpa, 800, 600, 1);
    defer w.close();

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();

    var app = init(gpa, testing.io, &env);
    defer app.deinit();
    if (!app.engine.up) return error.SkipZigTest; // not in the docker group

    try ui.run(testing.io, &w, &app, build);

    // "API " rather than "Docker ", which the placeholder line also has.
    const line = try zui.testing.Finder.of(&ui).one(.{ .label_contains = "API " });
    try testing.expect(std.mem.startsWith(u8, line.label, "Docker "));
    try testing.expect(std.mem.indexOf(u8, line.label, "linux") != null);

    // Up, so nothing is asking to be retried.
    try testing.expectError(error.NoNode, zui.testing.Finder.of(&ui).one(.{ .role = .button, .label = "Try again" }));
}

test "against the engine on this machine, the app counts it and watches the stream" {
    const gpa = testing.allocator;
    std.Io.Dir.accessAbsolute(testing.io, Docker.default_socket, .{}) catch return error.SkipZigTest;

    var ui = zui.Ui.init(gpa);
    defer ui.deinit();

    var w: zui.headless.Window = try .open(gpa, 900, 600, 1);
    defer w.close();

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();

    var app = init(gpa, testing.io, &env);
    defer app.deinit();
    if (!app.engine.up) return error.SkipZigTest; // not in the docker group

    // connect() relisted and opened the stream. Counts are not asserted
    // to be non-zero: CI's runners have Docker with nothing on it, which
    // is a correct engine and an empty one. What must hold is that the
    // relist finished and the numbers are consistent with each other.
    try testing.expect(app.counts.running <= app.counts.containers);
    try testing.expect(app.stream != null);
    try testing.expect(!app.resyncing);
    try testing.expect(app.engine.up);

    try ui.run(testing.io, &w, &app, build);

    // Not asserted here: arming the watch needs `Frame.sources`, which a
    // headless frame does not carry. The real window is where that path
    // runs, and `zig build run` against a container starting is how it
    // was checked.

    // And the counts reached the screen.
    _ = try zui.testing.Finder.of(&ui).one(.{ .label_contains = "containers," });

    // The status bar carries the context and what the engine is doing, on
    // every screen: #11 wants that always visible, because it is what
    // says which engine an action would land in.
    const bar = try zui.testing.Finder.of(&ui).one(.{ .role = .status });
    try testing.expect(std.mem.indexOf(u8, bar.label, "local docker") != null);
    try testing.expect(std.mem.indexOf(u8, bar.label, "Live") != null);
}

test "a dropped stream marks the map as not to be trusted, and backs off" {
    const gpa = testing.allocator;

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("DOCKER_HOST", "unix:///definitely/not/a/socket");

    var app = init(gpa, testing.io, &env);
    defer app.deinit();

    // Nothing to drop yet, and dropping is still safe to call.
    app.dropStream();
    try testing.expect(app.stream == null);
    try testing.expect(!app.watching);
    // The map is stale from here until a relist says otherwise, and the
    // screen says so rather than showing old counts as current.
    try testing.expect(app.resyncing);
    // And the next frame may try at once, rather than waiting out a
    // backoff that has not been earned yet.
    try testing.expectEqual(@as(i64, 0), app.retry_at_ms);

    // Each reopen waits longer, so a stopped engine is not hammered.
    const first = app.backoff.next();
    const second = app.backoff.next();
    try testing.expect(second > first);

    // A relist against a dead engine leaves the counts alone and keeps
    // saying it is resyncing: it must not claim an empty machine.
    app.counts = .{ .containers = 7, .running = 3 };
    app.relist();
    try testing.expectEqual(@as(usize, 7), app.counts.containers);
    try testing.expect(app.resyncing);
}

test "a dropped stream leaves the map standing, and relisting replaces it once" {
    const gpa = testing.allocator;
    std.Io.Dir.accessAbsolute(testing.io, Docker.default_socket, .{}) catch return error.SkipZigTest;

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();

    var app = init(gpa, testing.io, &env);
    defer app.deinit();
    if (!app.engine.up) return error.SkipZigTest;
    const before = (app.snapshot() orelse return error.SkipZigTest).liveNodes();

    // The engine going away must not blank the window: what is drawn is
    // the last thing melocal knew, marked stale, until a relist replaces
    // it. An earlier version freed the graph here and left the optional
    // holding freed memory, so the next relist freed it a second time.
    app.dropStream();
    try testing.expect(app.resyncing);
    try testing.expect(app.graph != null);
    try testing.expectEqual(before, app.snapshot().?.liveNodes());

    // And the relist that follows swaps in a new one, dropping the old
    // exactly once. Twice over, because the bug only showed on the
    // second.
    app.relist();
    app.relist();
    try testing.expect(app.graph != null);
    try testing.expect(!app.resyncing);
}

test "against the engine on this machine, a reopened stream clears resyncing" {
    const gpa = testing.allocator;
    std.Io.Dir.accessAbsolute(testing.io, Docker.default_socket, .{}) catch return error.SkipZigTest;

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();

    var app = init(gpa, testing.io, &env);
    defer app.deinit();
    if (!app.engine.up) return error.SkipZigTest;

    app.dropStream();
    try testing.expect(app.resyncing);
    try testing.expect(app.stream == null);

    // What the frame does once the backoff has elapsed: open it again and
    // list, because events were missed while it was gone.
    app.openStream();
    app.relist();

    try testing.expect(app.stream != null);
    try testing.expect(!app.resyncing);
    try testing.expect(app.counts.running <= app.counts.containers);
}

test "a down engine is retried on the frame clock, with the wait growing" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();

    var w: zui.headless.Window = try .open(gpa, 800, 600, 1);
    defer w.close();

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("DOCKER_HOST", "unix:///definitely/not/a/socket");

    var app = init(gpa, testing.io, &env);
    defer app.deinit();
    try testing.expect(!app.engine.up);

    // Half a minute of frame clock with nothing to connect to. Several
    // attempts fit, and each asks for the next frame itself.
    w.advance(30_000);
    try ui.run(testing.io, &w, &app, build);

    // The wait grew rather than staying at its first value: a stopped
    // engine is retried, but not hammered.
    try testing.expect(app.backoff.ms > events.Backoff.first);
    try testing.expect(app.backoff.ms <= events.Backoff.ceiling);
    // And the next attempt is scheduled, not forgotten.
    try testing.expect(app.retry_at_ms > 0);
    try testing.expect(!app.engine.up);
}

test "a machine that was asleep reconnects on its first frame back" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();

    var w: zui.headless.Window = try .open(gpa, 800, 600, 1);
    defer w.close();

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("DOCKER_HOST", "unix:///definitely/not/a/socket");

    var app = init(gpa, testing.io, &env);
    defer app.deinit();

    w.advance(30_000);
    try ui.run(testing.io, &w, &app, build);
    const before = app.retry_at_ms;
    try testing.expect(before > 0);

    // An hour passes with the lid shut. A deadline on the frame clock is
    // simply in the past when the machine wakes, so the first frame back
    // tries at once: there was no timer to miss while it was off. This is
    // why the reconnect is timed this way and not with `addTimer`.
    w.advance(60 * 60 * 1000);
    try ui.run(testing.io, &w, &app, build);

    // It did try again, and moved the deadline on rather than sitting on
    // a stale one.
    try testing.expect(app.retry_at_ms > before);
}

test "the shell has a canvas, a panel that can be hidden, and a status bar" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();

    var w: zui.headless.Window = try .open(gpa, 1000, 700, 1);
    defer w.close();

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("DOCKER_HOST", "unix:///definitely/not/a/socket");

    var app = init(gpa, testing.io, &env);
    defer app.deinit();

    try ui.run(testing.io, &w, &app, build);

    // The divider between the canvas and the panel is a real window
    // splitter, which is what makes it draggable and movable by keyboard
    // without any of that being written here.
    _ = try zui.testing.Finder.of(&ui).one(.{ .role = .separator });
    _ = try zui.testing.Finder.of(&ui).one(.{ .label = "Links" });
    _ = try zui.testing.Finder.of(&ui).one(.{ .role = .status });

    // Hidden, the panel goes and the divider with it; the canvas and the
    // status bar stay, because the status bar is on every screen.
    app.panel_open = false;
    try ui.run(testing.io, &w, &app, build);
    try testing.expectError(error.NoNode, zui.testing.Finder.of(&ui).one(.{ .label = "Links" }));
    try testing.expectError(error.NoNode, zui.testing.Finder.of(&ui).one(.{ .role = .separator }));
    _ = try zui.testing.Finder.of(&ui).one(.{ .role = .status });
    _ = try zui.testing.Finder.of(&ui).one(.{ .label = "melocal" });
}

test "the command palette lists the commands and is announced" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();

    var w: zui.headless.Window = try .open(gpa, 1000, 700, 1);
    defer w.close();

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("DOCKER_HOST", "unix:///definitely/not/a/socket");

    var app = init(gpa, testing.io, &env);
    defer app.deinit();

    // Closed, it is not in the tree at all: a screen reader should not
    // find rows for a palette nobody opened.
    try ui.run(testing.io, &w, &app, build);
    try testing.expectError(error.NoNode, zui.testing.Finder.of(&ui).one(.{ .label_contains = "Quit melocal" }));

    app.palette_open = true;
    try ui.run(testing.io, &w, &app, build);

    // Every command in the table is a row, under one name, so a command
    // added to the table needs no wiring here to be reachable. The rows
    // carry their shortcuts too, which is how anyone learns them.
    _ = try zui.testing.Finder.of(&ui).one(.{ .role = .list_item, .label = "Quit melocal" });
    _ = try zui.testing.Finder.of(&ui).one(.{ .role = .list_item, .label = "Reconnect to the engine" });
    _ = try zui.testing.Finder.of(&ui).one(.{ .label = "Ctrl+Q" });

    // A command that cannot run now is not merely greyed, it is absent:
    // zui leaves a disabled action out. With no engine there is nothing
    // to refresh, so the row is gone rather than offered and failing.
    try testing.expectError(error.NoNode, zui.testing.Finder.of(&ui).one(.{
        .role = .list_item,
        .label = "Refresh everything",
    }));

    // It is a field over a list, not a heap of loose text: a screen
    // reader gets something it can say is a palette, with rows to move
    // through. zui's palette follows the ARIA combobox pattern; what
    // reaches the tree is the field and the listbox it commands.
    _ = try zui.testing.Finder.of(&ui).one(.{ .role = .text_input });
    _ = try zui.testing.Finder.of(&ui).one(.{ .role = .list });

    var audit = try zui.testing.audit(gpa, .fromUi(&ui, w.bitmap()));
    defer audit.deinit();
    try audit.expectAccessible(.{});
}

test "every part of the shell can be reached by keyboard" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();

    var w: zui.headless.Window = try .open(gpa, 1000, 700, 1);
    defer w.close();

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("DOCKER_HOST", "unix:///definitely/not/a/socket");

    var app = init(gpa, testing.io, &env);
    defer app.deinit();

    try ui.run(testing.io, &w, &app, build);

    // Nothing in the shell is mouse-only: the divider takes focus, and so
    // does the retry button an engineless window shows. A shell whose
    // furniture cannot be tabbed to is one a keyboard user cannot resize
    // or act in at all.
    var audit = try zui.testing.audit(gpa, .fromUi(&ui, w.bitmap()));
    defer audit.deinit();
    try audit.expectAccessible(.{});

    _ = try zui.testing.Finder.of(&ui).one(.{ .role = .button, .label = "Try again" });
    _ = try zui.testing.Finder.of(&ui).one(.{ .role = .separator });
}

test "a shortcut runs its command" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();

    var w: zui.headless.Window = try .open(gpa, 1000, 700, 1);
    defer w.close();

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("DOCKER_HOST", "unix:///definitely/not/a/socket");

    var app = init(gpa, testing.io, &env);
    defer app.deinit();

    try ui.run(testing.io, &w, &app, build);
    try testing.expect(!app.palette_open);

    // Ctrl+P, as the table declares it. This is the whole point of the
    // table: the shortcut is never handled here, only declared.
    w.pressKey(.{ .sym = .p, .code = 0, .pressed = true, .mods = .{ .ctrl = true } }, "");
    try ui.run(testing.io, &w, &app, build);
    try testing.expect(app.palette_open);

    // Ctrl+B toggles the panel, both ways.
    w.releaseKey();
    w.pressKey(.{ .sym = .b, .code = 0, .pressed = true, .mods = .{ .ctrl = true } }, "");
    try ui.run(testing.io, &w, &app, build);
    try testing.expect(!app.panel_open);
}
