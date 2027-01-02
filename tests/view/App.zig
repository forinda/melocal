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
const Page = subject.Page;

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

    // The map: the links panel is the map's and the table's
    // furniture, and melocal opens on the overview, where it would
    // have nothing to say.
    app.nav_pick = @intFromEnum(Page.map);

    try ui.run(testing.io, &w, &app, build);

    // The divider between the canvas and the panel is a real window
    // splitter, which is what makes it draggable and movable by keyboard
    // without any of that being written here.
    // More than one now: the rail of controls rules its groups off
    // from each other, and each of those rules is a separator too.
    // What this is checking is that the draggable divider is there.
    const bars = try zui.testing.Finder.of(&ui).all(gpa, .{ .role = .separator });
    defer gpa.free(bars);
    try testing.expect(bars.len >= 1);
    _ = try zui.testing.Finder.of(&ui).one(.{ .label = "Links" });
    _ = try zui.testing.Finder.of(&ui).one(.{ .role = .status });

    // Hidden, the panel goes and the divider with it; the canvas and the
    // status bar stay, because the status bar is on every screen.
    app.panel_open = false;
    try ui.run(testing.io, &w, &app, build);
    try testing.expectError(error.NoNode, zui.testing.Finder.of(&ui).one(.{ .label = "Links" }));
    // The rail's own rules stay, so this cannot ask for no separators
    // at all any more. What it is checking is that the panel went.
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
    // By name, not just by role: the nav rail is a list too, so
    // asking for the only list in the window would find two.
    _ = try zui.testing.Finder.of(&ui).one(.{ .role = .list, .label = "Command palette" });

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
    const bars = try zui.testing.Finder.of(&ui).all(gpa, .{ .role = .separator });
    defer gpa.free(bars);
    try testing.expect(bars.len >= 1);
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

// ---------------------------------------------------------------------
// Numbered snapshots and recovery (#20).

/// Lists the engine afresh and builds a graph from it, with none of the
/// app's state involved.
///
/// This is the yardstick every recovery is measured against: counts can
/// agree while the contents do not, so the only assertion that really
/// says the map matches reality is comparing it with an independent
/// listing of the same machine.
fn freshGraph(gpa: std.mem.Allocator, arena: std.mem.Allocator, docker: *Docker) !Graph {
    const cs = try model.containers(docker, arena);
    const is = try model.images(docker, arena);
    const vs = try model.volumes(docker, arena);
    const ns = try model.networks(docker, arena);

    var g: Graph = .init(gpa);
    errdefer g.deinit();
    try graph_docker.build(&g, "local docker", .{
        .containers = cs.items,
        .images = is.items,
        .volumes = vs.items.Volumes,
        .networks = ns.items,
    });
    return g;
}

/// Whether the app's map agrees with a fresh listing of the same engine.
///
/// The inferred links are left out of the comparison: `freshGraph` does
/// not infer, and a guess is not part of what the engine states.
fn agreesWithEngine(app: *subject, gpa: std.mem.Allocator) !bool {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();

    var fresh = try freshGraph(gpa, arena_state.allocator(), &app.docker);
    defer fresh.deinit();

    const mine = app.snapshot() orelse return false;

    // Every node the fresh listing found is in the map, the same way.
    for (fresh.nodes.items) |node| {
        if (node.id.len == 0) continue;
        const match = mine.byId(node.id) orelse return false;
        if (!std.mem.eql(u8, node.kind, match.kind)) return false;
        if (!std.mem.eql(u8, node.name, match.name)) return false;
        if (!std.mem.eql(u8, node.layout_key, match.layout_key)) return false;
    }
    if (mine.liveNodes() != fresh.liveNodes()) return false;

    // And every declared link.
    for (fresh.edges.items) |edge| {
        for (mine.edges.items) |candidate| {
            if (candidate.confidence != .declared) continue;
            if (std.mem.eql(u8, edge.from, candidate.from) and
                std.mem.eql(u8, edge.to, candidate.to) and
                edge.kind == candidate.kind) break;
        } else return false;
    }
    return true;
}

test "every listing is the next snapshot, and the map says which" {
    const gpa = testing.allocator;
    std.Io.Dir.accessAbsolute(testing.io, Docker.default_socket, .{}) catch return error.SkipZigTest;

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();

    var app = subject.init(gpa, testing.io, &env);
    defer app.deinit();
    if (!app.engine.up) return error.SkipZigTest;

    // `init` connected and listed, so there is a first snapshot.
    const first = (app.snapshot() orelse return error.SkipZigTest).seq;
    try testing.expect(first >= 1);

    // Each listing is the next number, never the same one twice: a
    // snapshot number that stops moving while the machine changes is a
    // map that has quietly stopped following.
    app.relist();
    try testing.expectEqual(first + 1, app.snapshot().?.seq);
    app.relist();
    try testing.expectEqual(first + 2, app.snapshot().?.seq);
}

test "recovery: the engine's stream drops, and the map comes back agreeing" {
    const gpa = testing.allocator;
    std.Io.Dir.accessAbsolute(testing.io, Docker.default_socket, .{}) catch return error.SkipZigTest;

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();

    var app = subject.init(gpa, testing.io, &env);
    defer app.deinit();
    if (!app.engine.up) return error.SkipZigTest;
    try testing.expect(try agreesWithEngine(&app, gpa));

    const before = app.snapshot().?.seq;

    // The stream goes. Events are missed from here, which is why a
    // relist follows rather than trusting what is drawn.
    app.dropStream();
    try testing.expect(app.resyncing);
    // The map is still up, marked stale rather than blanked.
    try testing.expect(app.graph != null);

    app.openStream();
    app.relist();

    try testing.expect(!app.resyncing);
    try testing.expect(app.snapshot().?.seq > before);
    // The assertion that matters: not that it looks right, that it is
    // the same as listing the machine again from scratch.
    try testing.expect(try agreesWithEngine(&app, gpa));
}

test "recovery: a relist against a dead engine keeps the last good map" {
    const gpa = testing.allocator;
    std.Io.Dir.accessAbsolute(testing.io, Docker.default_socket, .{}) catch return error.SkipZigTest;

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();

    var app = subject.init(gpa, testing.io, &env);
    defer app.deinit();
    if (!app.engine.up) return error.SkipZigTest;

    const good = app.snapshot().?.seq;
    const nodes = app.snapshot().?.liveNodes();

    // The engine goes away under it. Every listing fails, so there is
    // nothing to build a snapshot from.
    app.docker.socket_path = "/var/run/melocal-no-such-engine.sock";
    app.relist();

    // The map is the last one that was true, at its own number, rather
    // than an empty map pretending the machine is empty.
    try testing.expect(app.graph != null);
    try testing.expectEqual(good, app.snapshot().?.seq);
    try testing.expectEqual(nodes, app.snapshot().?.liveNodes());
}

test "recovery: a laptop that slept comes back with a map that agrees" {
    const gpa = testing.allocator;
    std.Io.Dir.accessAbsolute(testing.io, Docker.default_socket, .{}) catch return error.SkipZigTest;

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();

    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var w = try zui.headless.Window.open(gpa, 800, 600, 1);
    defer w.close();

    var app = subject.init(gpa, testing.io, &env);
    defer app.deinit();
    if (!app.engine.up) return error.SkipZigTest;

    // Asleep: the stream is gone and a retry is due at some point on the
    // frame clock.
    app.dropStream();
    try testing.expect(app.resyncing);

    // Waking up is a frame clock that jumped. A deadline in the past is
    // simply in the past, which is why this is timed against the frame
    // and not with a timer that would have been missed while the machine
    // was off. The existing test of this uses a dead engine; here the
    // engine is real, so what the map says can be checked.
    w.advance(4 * 60 * 60 * 1000);
    try ui.run(testing.io, &w, &app, subject.build);

    try testing.expect(app.stream != null);
    try testing.expect(!app.resyncing);
    try testing.expect(try agreesWithEngine(&app, gpa));
}

test "recovery: a cluster that cannot be reached" {
    // [E8] is not built, so there is no cluster to lose: the Kubernetes
    // watch, its 410 Gone and the resync that follows land with #37.
    // Saying so here rather than leaving the story's fourth case looking
    // covered.
    return error.SkipZigTest;
}

test "the window is drawn and accessible on a HiDPI screen too" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();

    // Twice the pixels for the same window: the canvas is handed a rect
    // in pixels and a scale of 2, and everything it draws has to take
    // account of it. A map framed to a quarter of the window, or clicks
    // landing at half the distance, are the usual way this goes wrong,
    // and every test at scale 1 passes while it does.
    var w: zui.headless.Window = try .open(gpa, 1600, 1200, 2);
    defer w.close();

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();

    var app = init(gpa, testing.io, &env);
    defer app.deinit();

    // The map, not the screen melocal opens on: the overview answers
    // "is anything wrong", which is the first question, and the map
    // answers "what is this attached to", which is the third.
    app.nav_pick = @intFromEnum(Page.map);

    try ui.run(testing.io, &w, &app, build);

    var audit = try zui.testing.audit(gpa, .fromUi(&ui, w.bitmap()));
    defer audit.deinit();
    try audit.expectAccessible(.{});

    // The map got a real rect rather than a collapsed one: a custom node
    // has no contents to size itself from, so this is the check that it
    // was told to grow both ways.
    const map = try zui.testing.Finder.of(&ui).one(.{ .label = "The map" });
    try testing.expect(map.bounds.w > 100);
    try testing.expect(map.bounds.h > 100);
}

test "the map is given a rect to draw in" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();

    var w: zui.headless.Window = try .open(gpa, 800, 600, 1);
    defer w.close();

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();

    var app = init(gpa, testing.io, &env);
    defer app.deinit();

    // The map, not the screen melocal opens on: the overview answers
    // "is anything wrong", which is the first question, and the map
    // answers "what is this attached to", which is the third.
    app.nav_pick = @intFromEnum(Page.map);

    try ui.run(testing.io, &w, &app, build);

    // Found by name, and wide as well as tall: this began as a canvas
    // with a width of zero, which draws nothing and looks exactly like a
    // broken renderer.
    const map = try zui.testing.Finder.of(&ui).one(.{ .label = "The map" });
    try testing.expect(map.bounds.w > 100);
    try testing.expect(map.bounds.h > 100);
}

test "the map is a list of nodes to a screen reader, not a picture" {
    const gpa = testing.allocator;
    std.Io.Dir.accessAbsolute(testing.io, Docker.default_socket, .{}) catch return error.SkipZigTest;

    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var w: zui.headless.Window = try .open(gpa, 1200, 900, 1);
    defer w.close();

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();

    var app = init(gpa, testing.io, &env);
    defer app.deinit();

    // The map, not the screen melocal opens on: the overview is
    // where it starts now, and this test is about the map.
    app.nav_pick = @intFromEnum(Page.map);
    if (!app.engine.up) return error.SkipZigTest;

    try ui.run(testing.io, &w, &app, build);

    // A picture of a graph says nothing. The map is a list, and the
    // nodes on it are items with what they are and how they are.
    const map = try zui.testing.Finder.of(&ui).one(.{ .label = "The map" });
    try testing.expectEqual(zui.semantics.Role.list, map.role);

    const every = try zui.testing.Finder.of(&ui).all(gpa, .{ .role = .list_item });
    defer gpa.free(every);
    // The links panel beside the map is a list of items too, so the
    // ones belonging to the map are picked out by where they are.
    const items = try onTheMap(gpa, every, map.bounds);
    defer gpa.free(items);
    try testing.expect(items.len > 0);

    // Each item says its name, what kind of thing it is, what state it
    // is in and how many links touch it: enough to know without seeing.
    for (items) |item| {
        var commas: usize = 0;
        for (item.label) |c| commas += @intFromBool(c == ',');
        if (commas < 3 or !(std.mem.endsWith(u8, item.label, "links") or
            std.mem.endsWith(u8, item.label, "link")))
        {
            std.debug.print("\nnot described as a node: \"{s}\"\n", .{item.label});
            return error.NotDescribed;
        }
    }

    var audit = try zui.testing.audit(gpa, .fromUi(&ui, w.bitmap()));
    defer audit.deinit();
    try audit.expectAccessible(.{});
}

test "a bad node says why on the map, not only in the panel" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var w: zui.headless.Window = try .open(gpa, 1200, 900, 1);
    defer w.close();

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    // No engine, so nothing is listed and the map below is the only
    // thing on it. Without this the real engine's snapshot would be
    // built first and then leaked when this one replaced it.
    try env.put("DOCKER_HOST", "unix:///definitely/not/a/socket");

    var app = init(gpa, testing.io, &env);
    defer app.deinit();

    // The map, not the screen melocal opens on: the overview is
    // where it starts now, and this test is about the map.
    app.nav_pick = @intFromEnum(Page.map);

    // A map of one failed container, built by hand so the test does not
    // need a broken container on the real machine.
    var g: melocal.graph.Graph = .init(gpa);
    try g.add(.{
        .id = "container:broken",
        .layout_key = "local docker//compose_service/shop_db",
        .engine = .docker,
        .context = "local docker",
        .kind = "container",
        .name = "shop-db-1",
        .group = "shop",
        .status = .failed,
        .reason = "Exited (1) 2 minutes ago",
        .labels = .{},
    });
    g.seq = 1;
    app.graph = g;
    // The canvas is only drawn when there is an engine to draw one
    // for; without this the screen shows "try again" and has no map.
    app.engine.up = true;
    app.layout_memory = .init(gpa);
    app.placement = try melocal.view.layout.place(gpa, &app.graph.?, &app.layout_memory.?);

    try ui.run(testing.io, &w, &app, build);

    // The reason reaches the screen reader as the node's value, which
    // is where somebody looking at the map finds out what went wrong
    // without having to select it first.
    const map = try zui.testing.Finder.of(&ui).one(.{ .label = "The map" });
    const every = try zui.testing.Finder.of(&ui).all(gpa, .{ .role = .list_item });
    defer gpa.free(every);
    const items = try onTheMap(gpa, every, map.bounds);
    defer gpa.free(items);
    var found = false;
    for (items) |item| {
        if (std.mem.indexOf(u8, item.label, "shop-db-1") == null) continue;
        found = true;
        try testing.expect(std.mem.indexOf(u8, item.label, "failed") != null);
        try testing.expectEqualStrings("Exited (1) 2 minutes ago", item.value);
    }
    try testing.expect(found);
}

/// The semantic nodes lying inside the map's rect.
fn onTheMap(gpa: std.mem.Allocator, nodes: []const zui.semantics.Node, map: zui.DrawList.Rect) ![]zui.semantics.Node {
    var out: std.ArrayList(zui.semantics.Node) = .empty;
    errdefer out.deinit(gpa);
    for (nodes) |n| {
        if (n.bounds.x >= map.x and n.bounds.y >= map.y and
            n.bounds.x + n.bounds.w <= map.x + map.w + 1 and
            n.bounds.y + n.bounds.h <= map.y + map.h + 1) try out.append(gpa, n);
    }
    return out.toOwnedSlice(gpa);
}

// ---------------------------------------------------------------------
// The table (#24).

/// An app holding a hand-built machine, with no engine behind it.
///
/// The same shape as the map tests above: a real engine would list
/// first and then leak when its snapshot was replaced.
fn withMachine(gpa: std.mem.Allocator, env: *std.process.Environ.Map, count: usize) !subject {
    try env.put("DOCKER_HOST", "unix:///definitely/not/a/socket");
    var app = init(gpa, testing.io, env);
    errdefer app.deinit();

    var g: melocal.graph.Graph = .init(gpa);
    for (0..count) |i| {
        const id = try std.fmt.allocPrint(gpa, "container:{d}", .{i});
        defer gpa.free(id);
        const key = try std.fmt.allocPrint(gpa, "local docker//compose_service/shop_{d}", .{i});
        defer gpa.free(key);
        const name = try std.fmt.allocPrint(gpa, "shop-svc-{d}", .{i});
        defer gpa.free(name);
        try g.add(.{
            .id = id,
            .layout_key = key,
            .engine = .docker,
            .context = "local docker",
            .kind = "container",
            .name = name,
            .group = "shop",
            .status = if (i % 5 == 0) .failed else .ok,
            .reason = if (i % 5 == 0) "Exited (1) a minute ago" else "",
            .labels = .{},
        });
    }
    g.seq = 1;
    app.graph = g;
    app.engine.up = true;
    app.layout_memory = .init(gpa);
    app.placement = try melocal.view.layout.place(gpa, &app.graph.?, &app.layout_memory.?);
    return app;
}

test "the table is a grid with titled columns and a row for every node" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var w: zui.headless.Window = try .open(gpa, 1200, 900, 1);
    defer w.close();

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var app = try withMachine(gpa, &env, 12);
    defer app.deinit();
    // The map's own fallback to a table, which is what these tests
    // are about: melocal opens on the overview, which is neither.
    app.nav_pick = @intFromEnum(Page.map);
    app.show_table = true;
    app.view_chosen = true;

    try ui.run(testing.io, &w, &app, build);

    const grid = try zui.testing.Finder.of(&ui).one(.{ .label = "Everything on this machine" });
    try testing.expectEqual(zui.semantics.Role.grid, grid.role);

    // Titled columns, because a cell read out without its column is a
    // word with no idea attached to it.
    const heads = try zui.testing.Finder.of(&ui).all(gpa, .{ .role = .columnheader });
    defer gpa.free(heads);
    try testing.expectEqual(melocal.view.table.columns.len, heads.len);
    for (melocal.view.table.columns, heads) |want, got| {
        try testing.expectEqualStrings(want.label, got.label);
    }

    try testing.expectEqual(@as(usize, 12), app.table_rows.items.items.len);

    var audit = try zui.testing.audit(gpa, .fromUi(&ui, w.bitmap()));
    defer audit.deinit();
    try audit.expectAccessible(.{});
}

test "a row and a box on the map are the same node" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var w: zui.headless.Window = try .open(gpa, 1200, 900, 1);
    defer w.close();

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var app = try withMachine(gpa, &env, 9);
    defer app.deinit();
    // The map's own fallback to a table, which is what these tests
    // are about: melocal opens on the overview, which is neither.
    app.nav_pick = @intFromEnum(Page.map);
    app.show_table = true;
    app.view_chosen = true;

    // Pick the fourth row, the way the keys would.
    app.table_selection = .{ .at = 3, .anchor = 3 };
    try ui.run(testing.io, &w, &app, build);

    const g = app.snapshot().?;
    const p = &app.placement.?;
    const row_node = app.table_rows.items.items[3].node;
    try testing.expectEqual(p.boxOfNode(row_node), app.view.selected);

    // And back the other way: picking on the map picks the row.
    const other = p.boxes.items[0].node;
    app.show_table = false;
    app.view.selected = 0;
    try ui.run(testing.io, &w, &app, build);
    try testing.expectEqual(other, app.table_rows.items.items[app.table_selection.at].node);
    _ = g;
}

test "a machine too big for the map opens the table, and says why" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var w: zui.headless.Window = try .open(gpa, 1200, 900, 1);
    defer w.close();

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var app = try withMachine(gpa, &env, melocal.view.table.too_many_to_draw + 1);
    defer app.deinit();

    // The map, because the note this checks for is the map's own
    // explanation of why it gave way to a table.
    app.nav_pick = @intFromEnum(Page.map);

    try ui.run(testing.io, &w, &app, build);

    try testing.expect(app.show_table);

    // A view that changed itself without saying so would look like a
    // bug, and somebody would go looking for the map they expected.
    const every = try zui.testing.Finder.of(&ui).all(gpa, .{ .role = .label });
    defer gpa.free(every);
    var explained = false;
    for (every) |n| {
        if (std.mem.indexOf(u8, n.label, "than the map can show") != null) explained = true;
    }
    try testing.expect(explained);
}

test "a machine the map can hold opens the map" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var w: zui.headless.Window = try .open(gpa, 1200, 900, 1);
    defer w.close();

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var app = try withMachine(gpa, &env, 20);
    defer app.deinit();

    // The map, not the screen melocal opens on: the overview is
    // where it starts now, and this test is about the map.
    app.nav_pick = @intFromEnum(Page.map);

    try ui.run(testing.io, &w, &app, build);
    try testing.expect(!app.show_table);
    _ = try zui.testing.Finder.of(&ui).one(.{ .label = "The map" });
}

test "a view somebody chose is not taken back off them" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var w: zui.headless.Window = try .open(gpa, 1200, 900, 1);
    defer w.close();

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var app = try withMachine(gpa, &env, melocal.view.table.too_many_to_draw + 1);
    defer app.deinit();

    // They asked for the map, on a machine the app would not have
    // chosen it for. An app that kept overruling that would be worse
    // than one that never helped at all.
    app.show_table = false;
    app.view_chosen = true;
    try ui.run(testing.io, &w, &app, build);
    try testing.expect(!app.show_table);
}

// ---------------------------------------------------------------------
// Overflow: nothing drawn outside the part of the window it belongs to.

/// Everything in the window that is drawn past `edge` while starting
/// left of it.
///
/// The status bar spans the whole window on purpose and is the one
/// thing allowed across.
fn crossing(gpa: std.mem.Allocator, nodes: []const zui.semantics.Node, edge: f32) ![]zui.semantics.Node {
    var out: std.ArrayList(zui.semantics.Node) = .empty;
    errdefer out.deinit(gpa);
    for (nodes) |n| {
        if (n.role == .status or n.role == .window) continue;
        if (n.bounds.w == 0) continue;
        if (n.bounds.x < edge - 1 and n.bounds.x + n.bounds.w > edge + 1) try out.append(gpa, n);
    }
    return out.toOwnedSlice(gpa);
}

test "nothing on the left is drawn over the panel on the right" {
    const gpa = testing.allocator;

    // A window this app is actually opened at, one small enough to be
    // awkward, and the small one again at twice the scale. One row
    // too wide for its column pushes the column itself wider than the
    // split it sits in, and then everything inside it, the map
    // included, lands on top of the panel beside it. That happened,
    // and no test I had would have caught it: zui's audit checks
    // contrast and target sizes, not whether a thing is where it
    // should be.
    const sizes = [_]struct { w: i32, h: i32, scale: f32 }{
        .{ .w = 1200, .h = 900, .scale = 1 },
        .{ .w = 900, .h = 700, .scale = 1 },
        .{ .w = 800, .h = 600, .scale = 1 },
        .{ .w = 800, .h = 600, .scale = 2 },
    };

    for (sizes) |size| {
        var ui = zui.Ui.init(gpa);
        defer ui.deinit();
        var w: zui.headless.Window = try .open(gpa, size.w, size.h, size.scale);
        defer w.close();

        var env: std.process.Environ.Map = .init(gpa);
        defer env.deinit();
        var app = try withMachine(gpa, &env, 30);
        defer app.deinit();

        try ui.run(testing.io, &w, &app, build);

        // The divider between the map and the links panel.
        const split = zui.testing.Finder.of(&ui).one(.{ .role = .separator }) catch continue;
        const every = try zui.testing.Finder.of(&ui).all(gpa, .{});
        defer gpa.free(every);
        const over = try crossing(gpa, every, split.bounds.x);
        defer gpa.free(over);

        if (over.len != 0) {
            std.debug.print("at {d}x{d} scale {d}, the split is at x={d:.0}:\n", .{
                size.w, size.h, size.scale, split.bounds.x,
            });
            for (over) |n| {
                std.debug.print("  {s} \"{s}\" runs from {d:.0} to {d:.0}\n", .{
                    @tagName(n.role), n.label, n.bounds.x, n.bounds.x + n.bounds.w,
                });
            }
            return error.DrawnOutsideItsColumn;
        }
    }
}

test "nothing is drawn outside the window" {
    const gpa = testing.allocator;
    const sizes = [_]struct { w: i32, h: i32, scale: f32 }{
        .{ .w = 1200, .h = 900, .scale = 1 },
        .{ .w = 800, .h = 600, .scale = 1 },
        .{ .w = 800, .h = 600, .scale = 1.5 },
    };

    for (sizes) |size| {
        var ui = zui.Ui.init(gpa);
        defer ui.deinit();
        var w: zui.headless.Window = try .open(gpa, size.w, size.h, size.scale);
        defer w.close();

        var env: std.process.Environ.Map = .init(gpa);
        defer env.deinit();
        var app = try withMachine(gpa, &env, 30);
        defer app.deinit();

        try ui.run(testing.io, &w, &app, build);

        const every = try zui.testing.Finder.of(&ui).all(gpa, .{});
        defer gpa.free(every);
        const right: f32 = @floatFromInt(size.w);
        for (every) |n| {
            if (n.bounds.w == 0) continue;
            // A pixel of slack: rounding at fractional scales puts an
            // edge a hair past the window and that is not a bug.
            if (n.bounds.x + n.bounds.w > right + 1) {
                std.debug.print("at {d}x{d} scale {d}: {s} \"{s}\" x={d:.0} w={d:.0} ends at {d:.0}, past {d:.0}\n", .{
                    size.w,        size.h,        size.scale, @tagName(n.role), n.label,
                    n.bounds.x,    n.bounds.w,
                    n.bounds.x + n.bounds.w, right,
                });
                return error.DrawnOutsideTheWindow;
            }
        }
    }
}

test "the table's columns fit the space the table is given" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    var w: zui.headless.Window = try .open(gpa, 800, 600, 1);
    defer w.close();

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var app = try withMachine(gpa, &env, 30);
    defer app.deinit();
    // The map's own fallback to a table, which is what these tests
    // are about: melocal opens on the overview, which is neither.
    app.nav_pick = @intFromEnum(Page.map);
    app.show_table = true;
    app.view_chosen = true;

    try ui.run(testing.io, &w, &app, build);

    // The last two columns sat off the right edge once, where
    // somebody would have had to scroll sideways to find out what was
    // wrong with anything.
    const grid = try zui.testing.Finder.of(&ui).one(.{ .label = "Everything on this machine" });
    const heads = try zui.testing.Finder.of(&ui).all(gpa, .{ .role = .columnheader });
    defer gpa.free(heads);
    const right = grid.bounds.x + grid.bounds.w;
    for (heads) |h| {
        if (h.bounds.x + h.bounds.w > right + 1) {
            std.debug.print("column \"{s}\" ends at {d:.0}, past the table's {d:.0}\n", .{
                h.label, h.bounds.x + h.bounds.w, right,
            });
            return error.ColumnOffTheEdge;
        }
    }
}

test "dragging the split does not make either side overflow the other" {
    const gpa = testing.allocator;

    // Dragging the divider is the other way the two sides get narrow,
    // and the window-size test does not cover it: a window can be
    // wide while the column inside it is not.
    const places = [_]f32{ 0.9, 0.72, 0.5, 0.35, 0.2, 0.1 };
    for (places) |at| {
        var ui = zui.Ui.init(gpa);
        defer ui.deinit();
        var w: zui.headless.Window = try .open(gpa, 1000, 700, 1);
        defer w.close();

        var env: std.process.Environ.Map = .init(gpa);
        defer env.deinit();
        var app = try withMachine(gpa, &env, 30);
        defer app.deinit();
        app.split_at = at;

        try ui.run(testing.io, &w, &app, build);

        const split = zui.testing.Finder.of(&ui).one(.{ .role = .separator }) catch continue;
        const every = try zui.testing.Finder.of(&ui).all(gpa, .{});
        defer gpa.free(every);
        const over = try crossing(gpa, every, split.bounds.x);
        defer gpa.free(over);

        if (over.len != 0) {
            std.debug.print("with the split at {d}, it sits at x={d:.0}:\n", .{ at, split.bounds.x });
            for (over) |n| {
                std.debug.print("  {s} \"{s}\" runs from {d:.0} to {d:.0}\n", .{
                    @tagName(n.role), n.label, n.bounds.x, n.bounds.x + n.bounds.w,
                });
            }
            return error.DrawnOutsideItsColumn;
        }
    }
}

/// Links each container to the next, so the links panel is as full as
/// it is on a real machine.
fn fillWithLinks(g: *melocal.graph.Graph, count: usize) !void {
    var i: usize = 1;
    while (i < count) : (i += 1) {
        var from: [32]u8 = undefined;
        var to: [32]u8 = undefined;
        g.link(.{
            .from = try std.fmt.bufPrint(&from, "container:{d}", .{i - 1}),
            .to = try std.fmt.bufPrint(&to, "container:{d}", .{i}),
            .kind = .calls,
            .confidence = .declared,
            .evidence = "made up for the test",
        }) catch {};
    }
}

/// Whether two rectangles share any area.
fn overlaps(a: zui.DrawList.Rect, b: zui.DrawList.Rect) bool {
    return a.x < b.x + b.w - 1 and b.x < a.x + a.w - 1 and
        a.y < b.y + b.h - 1 and b.y < a.y + a.h - 1;
}

test "no two pieces of text are drawn on top of each other" {
    const gpa = testing.allocator;

    // The horizontal checks above miss a panel whose parts run into
    // each other vertically, which is how "Why this link" ended up
    // printed over the last rows of the list beside it. Text on text
    // is unreadable whichever direction it came from.
    const sizes = [_]struct { w: i32, h: i32, split: f32 }{
        .{ .w = 1200, .h = 900, .split = 0.72 },
        .{ .w = 800, .h = 600, .split = 0.72 },
        .{ .w = 800, .h = 600, .split = 0.3 },
        .{ .w = 1000, .h = 500, .split = 0.5 },
    };

    for (sizes) |size| {
        var ui = zui.Ui.init(gpa);
        defer ui.deinit();
        var w: zui.headless.Window = try .open(gpa, size.w, size.h, 1);
        defer w.close();

        var env: std.process.Environ.Map = .init(gpa);
        defer env.deinit();
        var app = try withMachine(gpa, &env, 400);
        defer app.deinit();
        app.split_at = size.split;
        // The links panel has to be full, or its list is short enough
        // that everything fits and nothing is learnt. An empty panel
        // is exactly why the first version of this test passed while
        // the real window was printing one part over another.
        try fillWithLinks(&app.graph.?, 400);
        // And a link selected, because "Why this link" is only drawn
        // for a selected one and that block is what ran into the list.
        app.selected_link = 3;
        app.panel_open = true;

        try ui.run(testing.io, &w, &app, build);

        const every = try zui.testing.Finder.of(&ui).all(gpa, .{});
        defer gpa.free(every);

        var text: std.ArrayList(zui.semantics.Node) = .empty;
        defer text.deinit(gpa);
        for (every) |n| {
            switch (n.role) {
                .label, .heading => {},
                else => continue,
            }
            if (n.label.len == 0 or n.bounds.w == 0 or n.bounds.h == 0) continue;
            try text.append(gpa, n);
        }

        for (text.items, 0..) |a, i| {
            for (text.items[i + 1 ..]) |b| {
                if (!overlaps(a.bounds, b.bounds)) continue;
                std.debug.print("at {d}x{d} split {d}: \"{s}\" and \"{s}\" overlap\n", .{
                    size.w, size.h, size.split, a.label, b.label,
                });
                std.debug.print("  {d:.0},{d:.0} {d:.0}x{d:.0} against {d:.0},{d:.0} {d:.0}x{d:.0}\n", .{
                    a.bounds.x, a.bounds.y, a.bounds.w, a.bounds.h,
                    b.bounds.x, b.bounds.y, b.bounds.w, b.bounds.h,
                });
                return error.TextOnTopOfText;
            }
        }
    }
}

test "the wheel pans the map and Ctrl with the wheel zooms it" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();

    var w: zui.headless.Window = try .open(gpa, 800, 600, 1);
    defer w.close();

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var app = try withMachine(gpa, &env, 12);
    defer app.deinit();
    // The map: melocal opens on the overview, and a wheel over the
    // overview is not what this is about.
    app.nav_pick = @intFromEnum(Page.map);
    app.view_chosen = true;

    try ui.run(testing.io, &w, &app, build);
    const framed_zoom = app.view.zoom;
    const framed_pan = app.view.pan;

    // The middle of the map, asked of the map rather than worked out
    // from the window: a fixed 420 was inside the map until the nav
    // rail arrived and pushed everything right, and then the wheel
    // was landing on the rail with nothing to say why.
    const over = try zui.testing.Finder.of(&ui).one(.{ .label = "The map" });
    ui.pointer = .{ .x = over.bounds.x + over.bounds.w / 2, .y = over.bounds.y + over.bounds.h / 2 };
    ui.addEvent(.{ .scroll = .{ .x = 0, .y = 120, .steps_y = 3, .source = .wheel } });
    try ui.run(testing.io, &w, &app, build);

    // A bare wheel moves the map and leaves the zoom alone. This is
    // the thing every canvas does and melocal did not: a nudge of the
    // wheel to see a little further down used to make the whole map
    // leap at you.
    try testing.expectEqual(framed_zoom, app.view.zoom);
    try testing.expect(app.view.pan[1] != framed_pan[1]);

    const panned = app.view.pan;
    ui.addEvent(.{ .scroll = .{ .x = 0, .y = -120, .steps_y = -3, .source = .wheel, .mods = .{ .ctrl = true } } });
    try ui.run(testing.io, &w, &app, build);

    try testing.expect(app.view.zoom > framed_zoom);
    _ = panned;
}

test "Shift and the wheel sends the map sideways" {
    const gpa = testing.allocator;
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();

    var w: zui.headless.Window = try .open(gpa, 800, 600, 1);
    defer w.close();

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var app = try withMachine(gpa, &env, 12);
    defer app.deinit();
    // The map: melocal opens on the overview, and a wheel over the
    // overview is not what this is about.
    app.nav_pick = @intFromEnum(Page.map);
    app.view_chosen = true;

    try ui.run(testing.io, &w, &app, build);
    const at = app.view.pan;

    // Asked of the map, not a fixed point: see the test above.
    const over = try zui.testing.Finder.of(&ui).one(.{ .label = "The map" });
    ui.pointer = .{ .x = over.bounds.x + over.bounds.w / 2, .y = over.bounds.y + over.bounds.h / 2 };
    ui.addEvent(.{ .scroll = .{ .x = 0, .y = 120, .steps_y = 3, .source = .wheel, .mods = .{ .shift = true } } });
    try ui.run(testing.io, &w, &app, build);

    // One wheel, two directions: how a mouse without a sideways
    // wheel reaches the right-hand side of a wide map.
    try testing.expect(app.view.pan[0] != at[0]);
    try testing.expectEqual(at[1], app.view.pan[1]);
}
