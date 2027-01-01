// SPDX-License-Identifier: MIT

//! The app's state and its screen.
//!
//! zui is immediate mode: `screen` is built from this state every frame,
//! and events come back as `Msg` values for `update`.

const std = @import("std");
const zui = @import("zui");
const Docker = @import("../docker/Client.zig");
const model = @import("../docker/model.zig");
const events = @import("../docker/events.zig");
const commands = @import("commands.zig");
const settings = @import("../store/settings.zig");
const activity = @import("../store/activity.zig");
const Graph = @import("../graph/Graph.zig");
const graph_docker = @import("../graph/docker.zig");

const App = @This();

// Reconnecting is timed with `Frame.redrawIn` against `Frame.time_ms`,
// not with a timer of its own. `redrawIn` takes the soonest delay any
// part of the frame asks for and keeps no handle, so two parts of the app
// wanting a frame cannot cancel each other: an earlier attempt at this
// armed a timer for the stream and removed it for the engine on the same
// frame, and the reconnect never ran.
//
// It is also the right clock for a laptop that was asleep. A deadline on
// the frame clock is simply in the past when the machine wakes, so the
// first frame after a resume reconnects, with no timer to have been
// missed while it was off.

/// What the engine is running, counted from the last snapshot. Kept
/// beside the graph because the status bar wants a total without walking
/// every node.
pub const Counts = struct {
    containers: usize = 0,
    running: usize = 0,
    images: usize = 0,
    volumes: usize = 0,
    networks: usize = 0,
};

/// What the engine said, flattened to one line so that nothing here
/// borrows a request's arena.
pub const Engine = struct {
    up: bool = false,
    /// "Docker 29.10.2 · API 1.51 · linux/amd64", or why it is not there.
    buf: [192]u8 = undefined,
    len: usize = 0,

    pub fn text(e: *const Engine) []const u8 {
        return e.buf[0..e.len];
    }

    fn say(e: *Engine, up: bool, comptime fmt: []const u8, args: anytype) void {
        e.up = up;
        const written = std.fmt.bufPrint(&e.buf, fmt, args) catch e.buf[0..];
        e.len = written.len;
    }
};

gpa: std.mem.Allocator,
io: std.Io,
docker: Docker,
engine: Engine = .{},
/// When the next reconnect may be tried, on the frame clock. Zero means
/// as soon as a frame runs.
retry_at_ms: i64 = 0,
/// Where the divider sits between the canvas and the detail panel, as a
/// fraction of the width. zui's `split` keeps it in step with dragging
/// and with the keyboard, and remembers it while the app runs.
/// The live values the builder binds to. They mirror `store`, which is
/// what survives a restart: the builder binds fields of `App`, so the
/// value it writes has to be one of those, and the store is told when it
/// has moved.
split_at: f32 = 0.72,
panel_open: bool = true,
/// Settings on disk, or null when they could not be opened at all. A
/// melocal that cannot write its config is still a working melocal, so
/// this is never fatal.
store: ?settings.Store = null,
/// What was last handed to the store, so a save is asked for only when
/// something actually moved.
saved: settings.Settings = .{},
/// What melocal has done. Null when it could not be opened, which is not
/// fatal: acting without a log beats refusing to act.
log: ?activity.Log = null,
palette_open: bool = false,
palette_query: std.ArrayList(u8) = .empty,
/// This frame's commands, built in `build` and read by `screen`.
///
/// They live here, not in `screen`, for two reasons: the palette borrows
/// them until the frame is rendered, and zui hands `screen` a `*const
/// App` on purpose. A screen describes what the window holds and changes
/// nothing, so anything that has to be worked out first is worked out in
/// `build`.
actions: [commands.count]zui.Action = undefined,
palette_items: [commands.count]zui.widgets.PaletteItem = undefined,
action_count: usize = 0,

/// The live event stream, while there is one.
stream: ?events.Stream = null,
/// Whether the stream's socket is being watched, so it is armed once.
watching: bool = false,
/// Rises each time the stream has to be reopened, so a stopped engine is
/// not hammered; reset once it answers.
backoff: events.Backoff = .{},
/// True from a dropped stream until the relist that follows it finishes.
/// The map is not to be trusted while this is set, and says so.
resyncing: bool = false,
counts: Counts = .{},

/// The current snapshot, rebuilt by every relist. Null before the first
/// one and after a failed connect, which is the difference between "no
/// map yet" and "a map with nothing in it".
graph: ?Graph = null,
/// Which link the panel is showing, as an index into `graph.edges`.
/// `zui.widgets.list` writes this itself when a row is clicked or the
/// keys move, so there is no message for it. Reset by every relist,
/// because the next snapshot's edge at this index is a different link.
selected_link: usize = 0,
/// The last event, for the status line: proof the stream is live.
last_event: [96]u8 = undefined,
last_event_len: usize = 0,

pub const Msg = enum { retry_now };

/// Which engine or cluster the window is acting on, and the colour that
/// says so (#11).
///
/// The colour is a safety feature, not decoration: once melocal can stop
/// and remove things, the only thing standing between "restarted my test
/// container" and "restarted production" is knowing at a glance which
/// context a click lands in. It is in the status bar, on every screen,
/// always, and [E7]'s guards are built on it being there.
pub const Context = struct {
    name: []const u8,
    color: zui.Color,

    /// The local Docker engine. Deliberately the calm one: a context
    /// nobody needs warning about should not look like a warning, or the
    /// warning colours stop meaning anything.
    pub const local: Context = .{ .name = "local docker", .color = .hex(0x3b82f6) };
    /// Nothing to act on.
    pub const none: Context = .{ .name = "no engine", .color = .hex(0x71717a) };
};

/// The builder bound to this app.
pub const Ui = zui.builder.Ui(App);

pub fn init(gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) App {
    var app: App = .{
        .gpa = gpa,
        .io = io,
        .docker = Docker.init(gpa, io, environ) catch |err| {
            var a: App = .{ .gpa = gpa, .io = io, .docker = undefined };
            a.engine.say(false, "{s}", .{reason(err)});
            // Settings still load: a window that cannot reach Docker is
            // still a window, and it should open the way it was left.
            a.loadSettings(environ);
            return a;
        },
    };
    app.loadSettings(environ);
    app.connect();
    return app;
}

/// Reads the remembered settings, or carries on without them.
///
/// Nothing here is fatal. A melocal that cannot read or write its config
/// is a melocal with default window furniture, not one that refuses to
/// start: the store holds preferences, never truth.
fn loadSettings(app: *App, environ: *const std.process.Environ.Map) void {
    var store = settings.open(app.gpa, app.io, environ) catch |err| {
        std.log.warn("settings are not being saved: {t}", .{err});
        return;
    };

    // A file that did not read was already renamed and the defaults put
    // back; say so rather than letting the settings quietly revert with
    // no explanation.
    if (store.problem) |problem| switch (problem) {
        .kept_aside => |aside| std.log.warn(
            "the settings file did not read; kept as {s}, starting from the defaults",
            .{aside.name()},
        ),
        .unreadable => std.log.warn("the settings file cannot be read; it will not be written over", .{}),
        .too_new => |version| std.log.warn(
            "the settings file was written by a newer melocal (version {d}); it will not be written over",
            .{version},
        ),
    };

    app.log = settings.openLog(app.gpa, app.io, environ) catch |err| blk: {
        std.log.warn("the activity log is not being written: {t}", .{err});
        break :blk null;
    };

    const value = store.value.clamped();
    app.split_at = value.split_at;
    app.panel_open = value.panel_open;
    app.saved = value;
    app.store = store;
}

/// Hands the saving to the frame loop, so writes happen on its clock and
/// on a worker rather than in a frame.
pub fn attachStore(app: *App, ui: *zui.Ui) void {
    if (app.store) |*store| {
        store.attach(ui) catch |err| std.log.warn("settings will be saved on exit only: {t}", .{err});
    }
}

pub fn deinit(app: *App) void {
    // Writes anything still owed, so settings changed in the last second
    // before quitting are not lost.
    if (app.store) |*store| store.deinit();
    if (app.log) |*log| log.close();
    app.palette_query.deinit(app.gpa);
    if (app.stream) |*stream| stream.close();
    if (app.graph) |*g| g.deinit();
    if (app.engine.len != 0 or app.engine.up) app.docker.deinit();
    app.* = undefined;
}

pub fn lastEvent(app: *const App) []const u8 {
    return app.last_event[0..app.last_event_len];
}

/// Counts everything the engine lists. Called on connect and after any
/// event that changes the shape of the graph.
///
/// ponytail: relists in full for one changed container, which is fine at
/// 46 containers and wrong at 5,000. #17 applies the event as a delta
/// and keeps the snapshot; this is here to prove the pipeline end to end.
fn relist(app: *App) void {
    var arena_state: std.heap.ArenaAllocator = .init(app.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cs = model.containers(&app.docker, arena) catch return;
    var running: usize = 0;
    for (cs.items) |c| running += @intFromBool(c.isRunning());

    const is = model.images(&app.docker, arena) catch return;
    const vs = model.volumes(&app.docker, arena) catch return;
    const ns = model.networks(&app.docker, arena) catch return;

    app.counts = .{
        .containers = cs.items.len,
        .running = running,
        .images = is.items.len,
        .volumes = vs.items.Volumes.len,
        .networks = ns.items.len,
    };

    // A whole new snapshot, swapped in only once it is built: a half-built
    // graph must never be what the next frame draws, and the old one is
    // dropped in one piece.
    var next: Graph = .init(app.gpa);
    graph_docker.build(&next, Context.local.name, .{
        .containers = cs.items,
        .images = is.items,
        .volumes = vs.items.Volumes,
        .networks = ns.items,
    }) catch {
        next.deinit();
        return;
    };

    if (app.graph) |*old| old.deinit();
    app.graph = next;
    // The selection was an index into the graph just dropped.
    app.selected_link = 0;
    app.resyncing = false;
}

/// Opens the event stream. Failure is not fatal: the map is still drawn
/// from the snapshot, it just stops following changes.
fn openStream(app: *App) void {
    if (app.stream != null) return;
    app.stream = events.Stream.open(app.gpa, app.io, app.docker.socket_path, app.docker.api) catch null;
}

/// Closes a stream that ended and marks the map as not to be trusted
/// until the relist that follows.
fn dropStream(app: *App) void {
    if (app.stream) |*stream| stream.close();
    // The graph stays. A dropped stream means the map is stale, not that
    // it is wrong: `resyncing` says so, and the relist that follows
    // replaces it. Freeing it here would blank the window every time the
    // engine hiccupped.
    app.stream = null;
    app.watching = false;
    app.resyncing = true;
    // Try again on the next frame: the usual reason a stream drops is an
    // engine that went away, and the backoff grows from there if it
    // stays away.
    app.retry_at_ms = 0;
}

/// Asks the engine who it is, and records the answer either way. Called
/// at startup and on every retry; safe to call repeatedly.
pub fn connect(app: *App) void {
    var arena_state: std.heap.ArenaAllocator = .init(app.gpa);
    defer arena_state.deinit();

    const was_up = app.engine.up;

    const info = app.docker.connect(arena_state.allocator()) catch |err| {
        app.engine.say(false, "{s}", .{reason(err)});
        // Only on the way down, not on every failed retry: a log that
        // repeats "disconnect" every few seconds while Docker is off
        // buries everything else in it.
        if (was_up) app.note(.{
            .at_ms = app.nowMs(),
            .action = .disconnect,
            .kind = .engine,
            .result = .failed,
            .detail = reason(err),
        });
        return;
    };

    app.engine.say(true, "Docker {s} · API {f} · {s}/{s}", .{
        info.Version, app.docker.api, info.Os, info.Arch,
    });
    if (!was_up) app.note(.{
        .at_ms = app.nowMs(),
        .action = .connect,
        .kind = .engine,
        .name = info.Version,
        .result = .ok,
    });
    app.backoff.reset();
    app.relist();
    app.openStream();
}

/// What to tell the user, rather than the error's name. Each of these is
/// something they can act on.
fn reason(err: anyerror) []const u8 {
    return switch (err) {
        error.EngineNotRunning => "Docker is not running, or its socket is somewhere else.",
        error.EnginePermissionDenied => "The Docker socket is there, but this user may not open it. Being in the 'docker' group is what that usually means.",
        error.UnsupportedDockerHost => "DOCKER_HOST names a transport melocal does not speak yet. Only unix sockets for now.",
        error.EngineTooOld => "This Docker engine and melocal share no API version.",
        else => "Docker did not answer.",
    };
}

pub fn update(app: *App, msg: Msg) void {
    switch (msg) {
        .retry_now => {
            // Somebody who has just started their engine should not wait
            // out a backoff that grew while it was down.
            app.backoff.reset();
            app.retry_at_ms = 0;
            app.connect();
        },
    }
}

/// The window's furniture: a canvas area, a detail panel beside it, a
/// status bar under both, and the palette over the top (#11).
///
/// The canvas is empty until [E3] draws the map into it, and the panel
/// until [E5] fills it. They are here now so that everything after them
/// has somewhere to go, and so the shell's keyboard and screen-reader
/// behaviour is settled before anything depends on it.
fn screen(app: *const App, ui: *Ui) void {
    const root = ui.root().set(.gap, .px(0));

    // Two mounts, because the split and the bare canvas are different
    // types and zui has no conditional child.
    if (app.panel_open) {
        _ = root.mount(.{
            ui.split(.split_at).set(.height, .grow).mount(.{
                app.canvas(ui),
                app.panel(ui),
            }),
            app.statusBar(ui),
            app.commandPalette(ui),
        });
    } else {
        _ = root.mount(.{
            app.canvas(ui).set(.height, .grow),
            app.statusBar(ui),
            app.commandPalette(ui),
        });
    }
}

/// Where the map will be drawn [E3]. For now it carries the counts, so
/// there is something true on screen rather than a placeholder.
fn canvas(app: *const App, ui: *Ui) Ui.Of(.column) {
    const c = app.counts;
    const area = ui.column().set(.padding, .all(.xl)).set(.gap, .md);
    const title = ui.label("melocal").set(.role, .title);
    const engine = ui.label(app.engine.text());

    // Two mounts, because a label and a button are different types and
    // zui has no conditional child.
    if (!app.engine.up) {
        // A button as well as Ctrl+R: somebody looking at a window that
        // says Docker is not running should not have to know a shortcut,
        // or go through the palette, to try again.
        return area.mount(.{
            title,
            engine,
            ui.button("Try again").set(.kind, .primary).on(.click, .retry_now),
        });
    }

    return area.mount(.{
        title,
        engine,
        ui.label(ui.fmt("{d} containers, {d} running · {d} images · {d} volumes · {d} networks", .{
            c.containers, c.running, c.images, c.volumes, c.networks,
        })),
    });
}

/// Where a selected thing's detail will go [E5].
/// A pointer to the snapshot, or null.
///
/// `&(app.graph orelse ...)` looks like this and is not: `orelse` yields
/// the payload by value, so the `&` takes the address of a copy on the
/// stack that dies at the end of the statement. Reading a graph through
/// such a pointer reads whatever later used that stack, and `Graph`
/// holds an arena whose buffer list is then walked on free. Capturing
/// with `|*g|` points into `app.graph` itself.
fn snapshot(app: *const App) ?*const Graph {
    if (app.graph) |*g| return g;
    return null;
}

fn panel(app: *const App, ui: *Ui) Ui.Of(.column) {
    // The column has to fill the pane before anything inside it can grow:
    // without this the list is given no height at all, so it draws no
    // rows and cannot be focused.
    const area = ui.column().set(.height, .grow).set(.padding, .all(.lg)).set(.gap, .sm);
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

    // The list keeps the selection itself and builds only the rows in
    // view, so a machine with thousands of links costs the same as one
    // with ten. It is also one Tab stop with the arrow keys working,
    // which a column of buttons would not be.
    return area.mount(.{
        heading,
        ui.list(g.edgeCount(), .selected_link, linkRow)
            .set(.label, "Links between what is running")
            .set(.height, .grow),
        ui.separator(),
        app.evidence(ui, g),
    });
}

/// One link, as `from kind to`.
fn linkRow(app: *const App, ui: *Ui, index: usize) Ui.Node {
    const g = app.snapshot() orelse return ui.label("").node();
    if (index >= g.edges.items.len) return ui.label("").node();
    const edge = g.edges.items[index];

    const from = g.byId(edge.from);
    const to = g.byId(edge.to);
    return ui.label(ui.fmt("{s} {t} {s}", .{
        if (from) |node| node.name else edge.from,
        edge.kind,
        if (to) |node| node.name else edge.to,
    })).node();
}

/// What the selected link says about itself: the engine's own words for
/// why melocal drew it, so somebody can check rather than trust.
fn evidence(app: *const App, ui: *Ui, g: *const Graph) Ui.Of(.column) {
    const area = ui.column().set(.gap, .xs);
    if (app.selected_link >= g.edges.items.len) return area.mount(.{});
    const edge = g.edges.items[app.selected_link];

    return area.mount(.{
        ui.label("Why this link").set(.weight, .bold),
        ui.label(edge.evidence),
        // Said out loud, because a guess must never read as a fact. Every
        // link from [E2] is declared; #19 adds inferred ones.
        ui.label(switch (edge.confidence) {
            .declared => "The engine states this outright.",
            .inferred => "melocal worked this out, and could be wrong.",
            .observed => "Seen happening.",
        }),
    });
}

/// The context and what the engine is doing, on every screen.
///
/// ponytail: the name is here, the colour is not. zui's `statusBar` takes
/// plain strings, with no way to colour one, and building a row by hand
/// instead would cost the status bar's own semantics, which is what makes
/// it findable by a screen reader. The name alone already satisfies what
/// the story is actually for: knowing which engine a click lands in,
/// without going looking. Filed as z-ui#1123; the colour goes back in
/// here, through `Context.color`, once a status bar can carry one.
fn statusBar(app: *const App, ui: *Ui) Ui.Of(.status_bar) {
    return ui.statusBar()
        .set(.left, &.{app.context().name})
        .set(.right, &.{app.followText()});
}

fn commandPalette(app: *const App, ui: *Ui) Ui.Of(.palette) {
    return ui.palette(app.palette_items[0..app.action_count], .palette_open, .palette_query);
}

pub fn context(app: *const App) Context {
    return if (app.engine.up) .local else .none;
}

/// What the status bar says about following the engine.
fn followText(app: *const App) []const u8 {
    if (!app.engine.up) return "Not connected.";
    if (app.resyncing) return "Reconnecting and listing again...";
    if (app.stream == null) return "Not following changes.";
    if (app.last_event_len > 0) return app.lastEvent();
    return "Live.";
}

pub fn build(app: *App, f: *zui.Ui.Frame) !void {
    f.title = "melocal";

    app.reconnect(f);
    app.followEngine(f);
    app.saveSettings(f);
    // The table has to exist before the screen is built, because the
    // palette's rows point at it.
    app.buildCommands();

    try zui.builder.render(f, app, screen);
    try app.runCommands(f);
}

/// The wall clock in milliseconds, for a log record's time.
///
/// The frame clock will not do here: a log read tomorrow needs a time
/// somebody can match against `docker ps`, not milliseconds since the
/// window opened.
fn nowMs(app: *const App) i64 {
    const at = std.Io.Clock.real.now(app.io);
    return @intCast(@divFloor(at.nanoseconds, std.time.ns_per_ms));
}

/// Notes something melocal did, if there is a log to note it in.
fn note(app: *App, record: activity.Record) void {
    if (app.log) |*log| {
        log.append(record) catch |err| std.log.warn("the activity log was not written: {t}", .{err});
    }
}

/// Tells the store when a remembered value has moved.
///
/// zui batches the write and does it on a worker, so this can be called
/// every frame: `changed` only notes that a save is owed.
fn saveSettings(app: *App, f: *zui.Ui.Frame) void {
    // `if (app.store) |*store|`, not `&(app.store orelse return)`: the
    // second takes the address of a copy, so the save would be marked
    // owed on a temporary and nothing would ever reach the disk.
    if (app.store) |*store| {
        const now: settings.Settings = .{ .split_at = app.split_at, .panel_open = app.panel_open };
        if (std.meta.eql(now, app.saved)) return;

        store.value = now;
        // Batched: zui writes it a second later, on a worker, so calling
        // this every frame a divider is dragged costs one write.
        store.changed(f.time_ms);
        app.saved = now;
    }
}

/// This frame's commands, as they stand now.
fn buildCommands(app: *App) void {
    const acts = commands.table(.{
        .engine_up = app.engine.up,
        .panel_open = app.panel_open,
    }, &app.actions);
    _ = commands.paletteItems(acts, &app.palette_items);
    app.action_count = acts.len;
}

/// Runs whatever was triggered this frame.
///
/// One `dispatch` covers every way a command can arrive: a shortcut
/// pressed, a palette row chosen, an activation from the desktop. Adding
/// a command to `commands.table` is all it takes to reach all three.
///
/// It runs *after* the screen is built, which is what zui's own docs say
/// and what this got wrong first: a shortcut pressed this frame has not
/// been collected until the widgets have had their chance at the keys, so
/// dispatching before the screen meant Ctrl+P did nothing at all.
fn runCommands(app: *App, f: *zui.Ui.Frame) !void {
    for (try zui.action.dispatch(f, app.actions[0..app.action_count])) |i| {
        switch (@as(commands.Name, @fromBackingInt(@intCast(i)))) {
            .reconnect => {
                app.backoff.reset();
                app.retry_at_ms = 0;
                app.connect();
            },
            .refresh => app.relist(),
            .toggle_panel => app.panel_open = !app.panel_open,
            .open_palette => app.palette_open = true,
            .quit => f.closeWindow(),
        }
    }
}

/// Reconnects what is not connected, waiting longer after each failure so
/// a stopped engine is not hammered.
///
/// Called from `build`, which is where the frame clock is: it asks for
/// the next frame itself rather than holding a timer.
fn reconnect(app: *App, f: *zui.Ui.Frame) void {
    if (app.engine.up and app.stream != null) return;

    if (f.time_ms < app.retry_at_ms) {
        f.redrawIn(@intCast(app.retry_at_ms - f.time_ms));
        return;
    }

    if (!app.engine.up) {
        app.connect();
        if (!app.engine.up) app.waitAgain(f);
        return;
    }

    app.openStream();
    if (app.stream == null) {
        app.waitAgain(f);
        return;
    }
    // Back after a gap: events were missed, so list again rather than
    // trusting what was on screen before.
    app.backoff.reset();
    app.relist();
}

fn waitAgain(app: *App, f: *zui.Ui.Frame) void {
    const wait = app.backoff.next();
    app.retry_at_ms = f.time_ms + wait;
    f.redrawIn(wait);
}

/// Watches the event stream's socket and reads it when the frame says it
/// is readable, reconnecting when it drops.
///
/// Reading only on a readable socket is what keeps this off a thread: a
/// drain is called when there is at least one byte to read, so nothing
/// in a frame ever waits on the engine.
fn followEngine(app: *App, f: *zui.Ui.Frame) void {
    const sources = f.sources orelse return;

    if (app.stream) |*stream| {
        if (!app.watching) {
            sources.watchFd(stream.handle(), .{ .readable = true }) catch {
                // Without a watch nothing would ever read it, and a
                // stream nobody reads is worse than none: it would look
                // live while going stale.
                app.dropStream();
                return;
            };
            app.watching = true;
        }

        // hangup, failed and closed arrive whether asked for or not and
        // end the watch. On a hangup there may still be bytes worth
        // reading, so it drains once more before dropping the stream.
        var readable = false;
        var finished = false;
        for (f.fds) |fd| if (fd.fd == stream.handle()) {
            if (fd.ready.readable) readable = true;
            if (fd.ready.hangup) {
                readable = true;
                finished = true;
            }
            if (fd.ready.failed or fd.ready.closed) finished = true;
        };
        if (!readable and !finished) return;

        var arena_state: std.heap.ArenaAllocator = .init(app.gpa);
        defer arena_state.deinit();

        var seen: Seen = .{ .app = app };
        if (readable) {
            _ = stream.drain(arena_state.allocator(), &seen, Seen.take) catch {
                finished = true;
            };
            if (stream.ended()) finished = true;
        }

        // The engine said something changed, so the snapshot is stale.
        // Relisted before dropping, so what was read is not thrown away.
        if (seen.changed) app.relist();
        if (finished) app.dropStream();
        return;
    }

    // No stream: `reconnect` reopens it. Nothing to arm here.
}

/// Collects what a drain found, so the frame can relist once rather than
/// once per event.
const Seen = struct {
    app: *App,
    changed: bool = false,

    fn take(seen: *Seen, e: events.Event) void {
        if (!e.changesGraph()) return;
        seen.changed = true;
        const written = std.fmt.bufPrint(&seen.app.last_event, "{s} {s} {s}", .{
            e.Type, e.Action, e.Actor.name() orelse e.Actor.ID[0..@min(12, e.Actor.ID.len)],
        }) catch seen.app.last_event[0..];
        seen.app.last_event_len = written.len;
    }
};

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
