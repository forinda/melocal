// SPDX-License-Identifier: MIT

//! The app's state and its screen.
//!
//! zui is immediate mode: `screen` is built from this state every frame,
//! and events come back as `Msg` values for `update`.

const std = @import("std");
const zui = @import("zui");
const Docker = @import("../docker/Client.zig");
const model = @import("../docker/model.zig");
const graph_model = @import("../graph/model.zig");
const events = @import("../docker/events.zig");
const commands = @import("commands.zig");
const settings = @import("../store/settings.zig");
const activity = @import("../store/activity.zig");
const dismissed = @import("../store/dismissed.zig");
const Graph = @import("../graph/Graph.zig");
const graph_docker = @import("../graph/docker.zig");
const infer = @import("../graph/infer.zig");
const links = @import("parts/links.zig");
const canvas_part = @import("parts/canvas.zig");
const table_part = @import("parts/table.zig");
const status_part = @import("parts/status.zig");
const filter_part = @import("parts/filter.zig");
const chart_part = @import("parts/chart.zig");
const trace_part = @import("parts/trace.zig");
const views_part = @import("parts/views.zig");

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
/// The rail's share of the window's width.
rail_at: f32 = 0.22,
/// Where the nav ends, as a share of the window.
///
/// Held as a share because that is what a zui split takes, and
/// clamped back to a pixel range every frame: a nav is a list of ten
/// short words, so it wants the same width on a laptop and on a
/// 4K screen, and a share alone would give it a third of the latter.
nav_at: f32 = 0.19,
/// What that share is while the rail is shut. A field because
/// `ui.split` binds to one, and never moved.
rail_shut: f32 = 0,
/// Whether the rail of controls is shown.
rail_open: bool = true,
/// Whether the window is wide enough for the detail panel at all.
panel_fits: bool = true,
/// Whether there is room for the filter rail beside the nav.
///
/// Same idea as `panel_fits`: on a narrow window the nav, the rail
/// and a usable stage cannot all fit, and something has to stand
/// down. The rail goes rather than the nav, because navigation is
/// how somebody gets anywhere and the filter is a refinement of where
/// they already are. The wish to have it open is kept, so it comes
/// back when the window does.
rail_fits: bool = true,
panel_open: bool = true,
/// Settings on disk, or null when they could not be opened at all. A
/// melocal that cannot write its config is still a working melocal, so
/// this is never fatal.
store: ?settings.Store = null,
/// How many snapshots have been listed (#20). The graph carries the
/// number it was built with, so the window can say how old the map is.
snapshots: u64 = 0,
/// How many times events were known to have been missed: every dropped
/// stream is a gap, because the engine went on changing while melocal
/// was not listening. Each one is followed by a full relist.
gaps: u64 = 0,
/// How many graph-changing events have arrived since the last listing.
/// Reset by the listing that follows them.
events_since: u64 = 0,
/// The frame clock as of this frame, for the code that runs outside one.
last_frame_ms: i64 = 0,
/// The inferred links somebody has said are wrong. Null when the data
/// directory could not be opened, in which case nothing is remembered and
/// guesses come back — which is worth saying in the window rather than
/// pretending the dismissal worked.
dismissals: ?dismissed.Store = null,
/// What was last handed to the store, so a save is asked for only when
/// something actually moved.
/// The two remembered scalars as last written, so a frame that
/// changed neither owes no write.
saved: Remembered = .{},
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
actions: [commands.count + 2 * settings.max_views]zui.Action = undefined,
palette_items: [commands.count + 2 * settings.max_views]zui.widgets.PaletteItem = undefined,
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
/// Where the map's nodes are, and what is where (#21).
///
/// Built with the snapshot rather than every frame: panning over a still
/// map must not lay it out again.
placement: ?canvas_part.Placement = null,
/// Where each layout key was put last time, so it goes back there (#22).
///
/// Outlives every snapshot, which is what stops one new container
/// shuffling the rest of the map along.
layout_memory: ?canvas_part.Memory = null,
/// The same, for a filtered map, which is packed and so cannot share
/// the whole machine's slots.
focus_memory: ?canvas_part.Memory = null,
/// Where the map is being looked at from.
view: canvas_part.View = .{},
/// What is being searched for, and what matches it (#28).
///
/// The text is bound to the search box; the mask is worked out from it
/// once a frame at most and read by both views, so the map and the
/// table can never disagree about what matches.
filter_query: std.ArrayList(u8) = .empty,
filter_mask: filter_part.Mask = .{},
/// What the filter found, before the selection narrowed it.
///
/// The map draws the narrowed set; the rail's list and the table
/// show this one. They have to differ. Narrowing is driven by what
/// is selected, so a list of the narrowed set changes every time
/// somebody picks in it: pick the fourth row, the map narrows, the
/// list becomes five rows, the fourth row is now a different thing,
/// and it narrows again. A list has to hold still to be picked from.
list_mask: filter_part.Mask = .{},
/// Nodes kept visible whatever the filter says, by layout key (#30).
///
/// By layout key and not by id: an id changes every time a container
/// is replaced, and a pin that came unstuck when something restarted
/// would be worse than no pin at all.
pinned: std.StringHashMapUnmanaged(void) = .empty,
/// The name in the view box, which is both what a save is called and
/// what a rename renames to.
view_name: std.ArrayList(u8) = .empty,
/// Which saved view was opened last, so a rename knows what to
/// rename.
open_view: ?usize = null,
/// Set when a view was saved, renamed or deleted, so the next frame
/// tells the store a write is owed.
views_changed: bool = false,
/// Where the saved views' palette labels are built, one open and one
/// delete each. They have to outlive the frame, because an action is
/// dispatched after the screen is built.
view_labels: [settings.max_views][2][views_part.max_name + 16]u8 = undefined,
/// What to say about the view just opened, when part of it is gone.
view_note: std.ArrayList(u8) = .empty,

/// What the map is grouped by (#30).
group_by: canvas_part.By = .project,
/// The label key `group_by` uses when it is `.label`, owned here
/// because the query it came from is not a snapshot's to keep.
group_label: std.ArrayList(u8) = .empty,

/// Hide everything that is fine, and keep what each failure is joined
/// to (#29).
problems_only: bool = false,
/// The pickers: which entry each is showing. They are written from
/// the query each frame and read back after the screen is built, so
/// the box and the pickers are one filter rather than two.
pick_kind: usize = 0,
pick_status: usize = 0,
pick_project: usize = 0,
/// 1 when only problems are shown. A separate field from
/// `problems_only` because a segmented control binds to an index.
pick_problems: usize = 0,
/// Which entry the grouping picker is showing.
pick_group: usize = 0,
/// What the pickers were last shown as.
///
/// Without this there is no telling a picker somebody moved from one
/// the query moved, and the first version guessed "picker" every time
/// and so erased anything typed into the box by hand.
shown_picks: [3]usize = .{ 0, 0, 0 },
filter_choices: filter_part.Choices = .{},
/// What the selected node reaches, and what reaches it (#29). Null
/// when nothing is being traced.
reach: ?trace_part.Reach = null,
tracing: bool = false,

/// The table instead of the map (#24).
///
/// Not a fallback: past a few hundred nodes it is the only one of the
/// two that can be read, and it is the one that works without sight.
show_table: bool = false,
/// Whether the view has been decided, by the app or by somebody.
view_chosen: bool = false,
/// Set when the table was opened because the map would be a wall,
/// so the reason can be said rather than left to be guessed at.
table_by_default: bool = false,
table_selection: zui.widgets.Selection = .{},
table_sort: ?zui.widgets.Sort = null,
table_rows: table_part.Rows = .{},

/// Which projects are folded into one node (#23).
///
/// By name rather than by index, so folding survives a relist: the
/// point of collapsing a project is that it stays collapsed.
collapsed: std.StringHashMapUnmanaged(void) = .empty,
/// Whether the first machine has been listed yet.
started: bool = false,
/// What the selected node needs, and what needs it.
///
/// Rebuilt when the selection moves. Two lists rather than one,
/// because which way a link goes is the question somebody is asking
/// when they look at the panel at all, and a flat list of every link
/// on the machine never answers it.
needs: std.ArrayList(Side) = .empty,
needed_by: std.ArrayList(Side) = .empty,
/// Which row of each is picked.
pick_need: usize = 0,
pick_needed_by: usize = 0,
/// Which node those two were built for.
sides_of: ?usize = null,

/// The two colours the shell's panels are drawn with, copied off the
/// frame's theme each frame.
///
/// A screen function has no frame, so it cannot read the theme, and a
/// style literal needs real colours rather than role names. Copying
/// them here is how a panel gets a surface that follows a light or
/// dark theme instead of a hard-coded grey.
panel_fill: zui.Color = .hex(0x000000),
panel_line: zui.Color = .hex(0x000000),

/// Whether the rail's folded sections are open.
views_open: bool = false,
map_options_open: bool = false,
/// Which screen is open, as the nav rail's picked row.
///
/// Held as an index because that is what a zui list hands back, and
/// a list is what the rail is: one widget, with its keyboard and its
/// accessible name already right.
nav_pick: usize = 0,
/// What that was last frame, so a move can be told from a repeat.
nav_shown: usize = 0,
/// Which things need attention, by their index in the snapshot,
/// newest first. Rebuilt with the rows.
trouble: std.ArrayList(usize) = .empty,
/// Which row of that list is picked.
trouble_pick: usize = 0,
/// Which row of the rail's list is picked.
rail_pick: usize = 0,
/// What that was last frame, so a move can be told from a repeat.
rail_shown: usize = 0,
/// The same for the table's own selection.
table_shown: usize = 0,
/// How far the map reaches around the selection: 0 is everything.
///
/// One hop by default. Nothing is selected on the first frame, so it
/// changes nothing until somebody clicks a container, and then it is
/// already doing the thing they wanted.
pick_focus: usize = 1,
/// What the mask was last narrowed around, so it is rebuilt when the
/// selection moves.
focused: ?usize = null,
/// Which link the panel is showing, as an index into `graph.edges`.
/// `zui.widgets.list` writes this itself when a row is clicked or the
/// keys move, so there is no message for it. Reset by every relist,
/// because the next snapshot's edge at this index is a different link.
selected_link: usize = 0,
/// The last event, for the status line: proof the stream is live.
last_event: [96]u8 = undefined,
last_event_len: usize = 0,

/// One screen of the app (#49).
///
/// The map answers "what is this attached to", which is the third
/// question somebody has. The first is "is anything wrong", and the
/// overview answers that, so it is where melocal opens.
pub const Page = enum {
    overview,
    insights,
    gpu,
    map,
    containers,
    images,
    volumes,
    networks,
    logs,
    settings,

    /// What the rail calls it.
    pub fn name(p: Page) []const u8 {
        return switch (p) {
            .overview => "Overview",
            .insights => "Insights",
            .gpu => "GPU",
            .map => "Map",
            .containers => "Containers",
            .images => "Images",
            .volumes => "Volumes",
            .networks => "Networks",
            .logs => "Logs",
            .settings => "Settings",
        };
    }

    /// Its icon in the rail.
    pub fn icon(p: Page) zui.icons.Icon {
        const lucide = zui.icons.lucide;
        return switch (p) {
            .overview => lucide.layout_dashboard,
            .insights => lucide.chart_pie,
            .gpu => lucide.cpu,
            .map => lucide.map,
            .containers => lucide.container,
            .images => lucide.layers,
            .volumes => lucide.hard_drive,
            .networks => lucide.network,
            .logs => lucide.scroll_text,
            .settings => lucide.settings,
        };
    }

    /// Whether the filter rail and the links panel belong on this
    /// page.
    ///
    /// They are the map's and the table's furniture: the filter
    /// narrows what is drawn and the panel says what the selection
    /// is attached to. On the overview or in settings neither has
    /// anything to act on, and a control that does nothing is worse
    /// than no control, because somebody will type in it and wonder
    /// why nothing happened.
    pub fn browsing(p: Page) bool {
        return switch (p) {
            .map, .containers, .images, .volumes, .networks => true,
            .overview, .insights, .gpu, .logs, .settings => false,
        };
    }

    /// The kind of thing this page lists, for the four that are a
    /// list of one kind. The rest narrow nothing.
    pub fn kind(p: Page) ?[]const u8 {
        return switch (p) {
            .containers => "container",
            .images => "image",
            .volumes => "volume",
            .networks => "network",
            else => null,
        };
    }

    /// How many screens there are. `std.meta.fields` is gone in Zig
    /// 0.17, and `@typeInfo` spelled out at three call sites reads
    /// worse than a name.
    pub const count = @typeInfo(Page).@"enum".field_names.len;
};

/// One end of a link the selected node has.
pub const Side = struct {
    /// The other end, by its index in the snapshot.
    node: usize,
    /// What the link is: mounts, uses, joins.
    kind: graph_model.EdgeKind,
    /// Whether melocal worked this link out rather than being told.
    guess: bool,
};

/// What `saveSettings` compares frame to frame.
///
/// Not `Settings` itself: that now holds lists, which `std.meta.eql`
/// compares by pointer and length and which there is no reason to
/// compare every frame anyway.
pub const Remembered = struct {
    split_at: f32 = 0.72,
    panel_open: bool = true,
};

pub const Msg = enum {
    retry_now,
    /// The selected link is a guess, and it is wrong. Remembered, so it
    /// stays gone after a restart.
    dismiss_link,
    /// The header's panel toggles. The same things the commands do,
    /// reachable by pressing something that is on the screen: a panel
    /// that can only be opened by knowing a shortcut, or by finding a
    /// row in the palette, is a panel most people will never open
    /// again once they have shut it.
    show_rail,
    show_panel,
    show_other_view,
    zoom_in,
    zoom_out,
    zoom_fit,
    go_containers,
    go_images,
    go_volumes,
    go_networks,
};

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
    app.dismissals = dismissed.open(gpa, io, environ) catch |err| store: {
        // Not fatal: a window that cannot remember a dismissal is still a
        // window, and `dismissalNote` says so rather than letting a click
        // look as though it worked.
        std.log.warn("dismissed guesses are not being saved: {t}", .{err});
        break :store null;
    };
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
    app.saved = .{ .split_at = value.split_at, .panel_open = value.panel_open };
    app.store = store;
}

/// Hands the saving to the frame loop, so writes happen on its clock and
/// on a worker rather than in a frame.
pub fn attachStore(app: *App, ui: *zui.Ui) void {
    if (app.store) |*store| {
        store.attach(ui) catch |err| std.log.warn("settings will be saved on exit only: {t}", .{err});
    }
    if (app.dismissals) |*store| {
        store.attach(ui) catch |err| std.log.warn("dismissed guesses will be saved on exit only: {t}", .{err});
    }
}

pub fn deinit(app: *App) void {
    // Writes anything still owed, so settings changed in the last second
    // before quitting are not lost.
    if (app.store) |*store| store.deinit();
    if (app.dismissals) |*store| store.deinit();
    if (app.log) |*log| log.close();
    app.palette_query.deinit(app.gpa);
    app.filter_query.deinit(app.gpa);
    app.group_label.deinit(app.gpa);
    app.view_name.deinit(app.gpa);
    app.trouble.deinit(app.gpa);
    app.needs.deinit(app.gpa);
    app.needed_by.deinit(app.gpa);
    app.view_note.deinit(app.gpa);
    var pins = app.pinned.keyIterator();
    while (pins.next()) |key| app.gpa.free(key.*);
    app.pinned.deinit(app.gpa);
    app.filter_mask.deinit(app.gpa);
    app.list_mask.deinit(app.gpa);
    if (app.reach) |*r| r.deinit(app.gpa);
    app.filter_choices.deinit(app.gpa);
    if (app.stream) |*stream| stream.close();
    if (app.graph) |*g| g.deinit();
    if (app.placement) |*p| p.deinit(app.gpa);
    if (app.layout_memory) |*m| m.deinit();
    if (app.focus_memory) |*m| m.deinit();
    app.table_rows.deinit(app.gpa);
    var folded = app.collapsed.keyIterator();
    while (folded.next()) |name| app.gpa.free(name.*);
    app.collapsed.deinit(app.gpa);
    if (app.engine.len != 0 or app.engine.up) app.docker.deinit();
    app.* = undefined;
}

pub fn lastEvent(app: *const App) []const u8 {
    return app.last_event[0..app.last_event_len];
}

/// Remembers that the selected guess is wrong, and drops it from the map
/// at once rather than at the next relist.
///
/// The key is built from the two ends' layout keys, so the dismissal
/// survives the container being replaced.
fn dismissSelected(app: *App) void {
    const g = app.snapshot() orelse return;
    if (app.selected_link >= g.edges.items.len) return;
    const edge = g.edges.items[app.selected_link];
    // Only a guess can be dismissed. A declared link is what the engine
    // says, and hiding one would be hiding the truth.
    if (edge.confidence != .inferred) return;

    const from = g.byId(edge.from) orelse return;
    const to = g.byId(edge.to) orelse return;

    var buf: [dismissed.max_key]u8 = undefined;
    const key = infer.writeDismissalKey(&buf, from.layout_key, to.layout_key, infer.variableOf(edge.evidence)) catch return;

    if (app.dismissals) |*store| {
        dismissed.add(store, key, app.last_frame_ms) catch return;
    }

    // Gone from this snapshot too, so the click has an effect now and not
    // after the next event.
    if (app.graph) |*graph| graph.unlink(app.selected_link);
    if (app.selected_link > 0) app.selected_link -= 1;
}

/// Adds the guessed links (#19), which need one inspect per container:
/// the listing carries no environment and no network aliases.
///
/// **Only running containers are inspected.** A stopped container's name
/// does not resolve in Docker's DNS, so a guess that one is being called
/// could not be true, and on this machine it is two requests instead of
/// forty-six. A failed inspect is skipped rather than fatal: a container
/// may have been removed between the listing and this.
fn inferOver(app: *App, g: *Graph, arena: std.mem.Allocator, containers: []const model.Container) void {
    var inspects: std.ArrayList(model.Inspect) = .empty;
    for (containers) |container| {
        if (!container.isRunning()) continue;
        const it = model.inspect(&app.docker, arena, container.Id) catch continue;
        inspects.append(arena, it) catch return;
    }

    const asking: infer.Dismissed = if (app.dismissals) |*store| dismissed.asking(store) else .none;
    infer.link(g, arena, inspects.items, asking) catch {};
}

/// Counts everything the engine lists. Called on connect and after any
/// event that changes the shape of the graph.
///
/// ponytail: relists in full for one changed container, which is fine at
/// 46 containers and wrong at 5,000. #17 applies the event as a delta
/// and keeps the snapshot; this is here to prove the pipeline end to end.
pub fn relist(app: *App) void {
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

    app.inferOver(&next, arena, cs.items);

    app.snapshots += 1;
    next.seq = app.snapshots;

    // Every project folded, the first time a machine is listed.
    //
    // Four hundred nodes at once is not a map, it is a wall: a reader
    // cannot tell what anything is or why it is where it is, and the
    // only thing the window says is that there is a lot. Folded, the
    // same machine is a dozen projects somebody can read in a glance
    // and open the one they came for. Only on the first list, so a
    // project somebody opened stays open when the engine says
    // something changed.
    // Containers, the first time a machine is listed.
    //
    // Four hundred nodes at once is not a map, it is a wall: a reader
    // cannot tell what anything is or why it is where it is, and the
    // only thing the window says is that there is a lot. The question
    // people actually arrive with is about a container, and there are
    // forty-six of those. The rest of the machine is one click away:
    // pick a container and the map becomes that container and what it
    // touches.
    //
    // Done by setting the kind picker rather than by a hidden rule,
    // so the rail says "Kind: container" and the reason the other
    // nodes are not there is written on the screen.
    if (!app.started) {
        app.started = true;
        app.startOnContainers(&next);
    }

    // Laid out before the swap, so a failure here leaves the old
    // snapshot and its placement alone rather than half-replacing them.
    if (app.layout_memory == null) app.layout_memory = .init(app.gpa);
    const next_placement = canvas_part.placeSome(
        app.gpa,
        &next,
        &app.layout_memory.?,
        .{ .names = &app.collapsed },
        app.group_by,
    ) catch {
        next.deinit();
        return;
    };

    if (app.graph) |*old| old.deinit();
    if (app.placement) |*old| old.deinit(app.gpa);
    app.graph = next;
    app.placement = next_placement;
    // A new set of nodes means the old indices mean nothing.
    app.view.selected = null;
    app.view.hover = null;
    // The selection was an index into the graph just dropped.
    app.selected_link = 0;
    app.events_since = 0;
    app.resyncing = false;
}

/// Opens the event stream. Failure is not fatal: the map is still drawn
/// from the snapshot, it just stops following changes.
pub fn openStream(app: *App) void {
    if (app.stream != null) return;
    app.stream = events.Stream.open(app.gpa, app.io, app.docker.socket_path, app.docker.api) catch null;
}

/// Closes a stream that ended and marks the map as not to be trusted
/// until the relist that follows.
pub fn dropStream(app: *App) void {
    if (app.stream) |*stream| stream.close();
    // A stream that was actually carrying events and then stopped is a
    // gap: the engine went on changing while nobody was listening. The
    // relist that follows is what closes it.
    if (app.watching) app.gaps += 1;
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
        .dismiss_link => app.dismissSelected(),
        .show_rail => app.rail_open = !app.rail_open,
        .show_panel => app.panel_open = !app.panel_open,
        .show_other_view => {
            app.show_table = !app.show_table;
            app.view_chosen = true;
        },
        // Asked for here, done at the next paint: the canvas is the
        // only place that knows how big its own rectangle is, and
        // zooming about the middle needs that.
        .zoom_in => app.view.zoom_by += 3,
        .zoom_out => app.view.zoom_by -= 3,
        .zoom_fit => app.view.framed = false,
        .go_containers => app.nav_pick = @backingInt(Page.containers),
        .go_images => app.nav_pick = @backingInt(Page.images),
        .go_volumes => app.nav_pick = @backingInt(Page.volumes),
        .go_networks => app.nav_pick = @backingInt(Page.networks),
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

    // The shape every tool that draws a map of something settles on: a
    // thin bar across the top, a rail of controls down one side, the
    // map with everything that is left, and what is selected down the
    // other side. Controls in a stack above the map was the wrong
    // shape: they take the window's height, which is the scarcest
    // thing a map has, and they take it whether anybody is using them
    // or not.
    const body = if (app.rail_open and app.rail_fits and app.page().browsing())
        ui.split(.rail_at).set(.height, .grow).mount(.{
            app.rail(ui),
            app.stage(ui),
        })
    else
        ui.split(.rail_shut).set(.height, .grow).mount(.{
            ui.column(),
            app.stage(ui),
        });

    _ = root.mount(.{
        app.header(ui),
        // The nav sits beside the body rather than above it: a row
        // of ten screens across the top is a row that wraps, and
        // down the side each one has room for its count.
        // A split, not a row. A row sized the split inside it to fit,
        // which for a split is nothing: the rail's contents were laid
        // out 0 px wide and drawn over the stage. A split divides a
        // width it has been given, and nesting is how three panes are
        // built.
        ui.split(.nav_at)
            .set(.height, .grow)
            .set(.label, "The screens, and the screen")
            .set(.min_a, min_nav)
            .set(.min_b, min_rail + min_left)
            .mount(.{
            app.nav(ui),
            body,
        }),
        app.statusBar(ui),
        app.commandPalette(ui),
    });
}

/// The bar across the top: what this is, and what it is looking at.
///
/// One line, because a header is a label and not a panel. The counts
/// sit beside the name rather than under it for the same reason.
fn header(app: *const App, ui: *Ui) Ui.Of(.row) {
    const c = app.counts;
    // A row, not a panel: only a panel takes a style, and what this
    // would use one for is a line underneath, which the canvas's own
    // top edge already draws.
    const bar = ui.row()
        .set(.padding, .{ .top = .md, .bottom = .md, .left = .lg, .right = .lg })
        .set(.gap, .lg)
        .set(.cross_align, .center);

    if (!app.engine.up) {
        // The reason is said once, in the middle of the window where
        // the eye is, not here as well: twice is a thing a reader has
        // to check is the same thing.
        return bar.mount(.{
            ui.label("melocal").set(.role, .heading).set(.width, .grow),
            // A button as well as Ctrl+R: somebody looking at a window
            // that says Docker is not running should not have to know
            // a shortcut, or go through the palette, to try again.
            ui.button("Try again").set(.kind, .primary).on(.click, .retry_now),
        });
    }

    // The toggles live here, as buttons, because a panel somebody can
    // only open by knowing a shortcut or finding a palette row is a
    // panel most people will never open again once it is shut.
    const lucide = zui.icons.lucide;
    return bar.mount(.{
        ui.iconButton(
            if (app.rail_open) lucide.panel_left_close else lucide.panel_left_open,
            if (app.rail_open) "Hide the controls" else "Show the controls",
        ).set(.variant, .flat).on(.click, .show_rail),
        ui.label("melocal").set(.role, .heading),
        ui.label(ui.fmt("{d} containers, {d} running · {d} images · {d} volumes · {d} networks", .{
            c.containers, c.running, c.images, c.volumes, c.networks,
        })).set(.role, .caption).set(.width, .grow),
        ui.label(app.engine.text()).set(.role, .caption),
        ui.iconButton(
            if (app.show_table) lucide.map else lucide.table_2,
            if (app.show_table) "Show the map" else "Show the table",
        ).set(.variant, .flat).on(.click, .show_other_view),
        ui.iconButton(
            if (app.panel_open) lucide.panel_right_close else lucide.panel_right_open,
            if (app.panel_open) "Hide the details" else "Show the details",
        ).set(.variant, .flat).on(.click, .show_panel),
    });
}

/// The Overview: is anything wrong right now (#50).
///
/// The first question somebody has about their machine, and the one
/// melocal used to answer last. The counts are buttons rather than
/// dead text, because a number somebody cannot click is a number
/// they then have to go and find the page for.
fn overviewPage(app: *const App, ui: *Ui, area: Ui.Of(.column)) Ui.Of(.column) {
    const c = app.counts;
    return area.set(.padding, .all(.lg)).set(.gap, .md).mount(.{
        ui.label("Overview").set(.role, .heading),
        // Wrapped: four tiles need about 440 px and the stage is
        // narrower than that on a small window once the nav and the
        // rail have taken theirs. Unwrapped they were drawn off the
        // right edge.
        ui.row().set(.gap, .md).set(.wrap, true).mount(.{
            tile(ui, "Containers", c.containers, .go_containers),
            tile(ui, "Images", c.images, .go_images),
            tile(ui, "Volumes", c.volumes, .go_volumes),
            tile(ui, "Networks", c.networks, .go_networks),
        }),
        ui.row().set(.gap, .md).set(.height, .grow).mount(.{
            // What is wrong, first and biggest: the whole reason
            // this page exists.
            ui.panel("Needs attention")
                .set(.width, .grow)
                .set(.height, .grow)
                .set(.padding, .all(.md))
                .set(.gap, .sm)
                .set(.style, .{
                    .background = .{ .solid = app.panel_fill },
                    .border = .{ .paint = .{ .solid = app.panel_line } },
                })
                .mount(.{
                ui.label(app.troubleNote(ui)).set(.role, .caption),
                ui.list(app.trouble.items.len, .trouble_pick, troubleRow)
                    .set(.label, "What needs attention")
                    .set(.height, .grow),
            }),
            ui.panel("Containers by state")
                .set(.width, .fixed(320))
                .set(.height, .grow)
                .set(.padding, .all(.md))
                .set(.gap, .sm)
                .set(.style, .{
                    .background = .{ .solid = app.panel_fill },
                    .border = .{ .paint = .{ .solid = app.panel_line } },
                })
                .mount(.{
                ui.custom(app.mutable(), drawStates)
                    .set(.width, .grow)
                    .set(.height, .grow),
            }),
        }),
    });
}

/// Containers split by state, as a donut (#48).
///
/// Counted from the snapshot rather than from `counts`, because
/// `counts` knows how many are running and not what the rest are
/// doing, and "not running" covers a clean stop and a crash.
fn drawStates(app: *App, f: *zui.Ui.Frame, rect: zui.DrawList.Rect) !void {
    const g = app.snapshot() orelse return;

    var running: f64 = 0;
    var stopped: f64 = 0;
    var bad: f64 = 0;
    for (g.nodes.items) |node| {
        if (!std.mem.eql(u8, node.kind, "container")) continue;
        if (node.status.isBad()) bad += 1 else if (node.status == .ok) running += 1 else stopped += 1;
    }

    // The chart's own colours, not the map's. On the map a healthy
    // thing is deliberately quiet, so `ok` and `stopped` are both the
    // muted text colour and only the failures stand out. That is
    // right for a map and wrong for a chart: three slices, two of
    // them the same colour, is a chart that cannot be read. All three
    // still come from the theme, so a high-contrast one is honoured.
    const parts: []const chart_part.Slice = &.{
        .{ .label = "running", .value = running, .color = f.theme.colors.accent },
        .{ .label = "stopped", .value = stopped, .color = f.theme.colors.text_muted },
        .{ .label = "needs a look", .value = bad, .color = f.theme.colors.invalid },
    };

    // Capped, and the legend under it. Grown to the panel it was a
    // ring the height of the window, which is a lot of ink for three
    // numbers and still did not say which colour was which.
    const line_h = zui.widgets.controlHeight(f);
    const legend_h = line_h * @as(f32, @floatFromInt(parts.len));
    const size = @min(@min(rect.w, rect.h - legend_h), 220 * f.scale);
    if (size <= 0) return;

    chart_part.donut(f, .{
        .x = rect.x + (rect.w - size) / 2,
        .y = rect.y,
        .w = size,
        .h = size,
    }, parts);

    // Name and number against each colour. A ring alone is a picture
    // of proportions nobody can put a figure on, and a reader who
    // cannot tell the colours apart gets nothing from it at all.
    var y = rect.y + size + line_h / 2;
    for (parts) |part| {
        const dot = line_h * 0.34;
        f.draw(.{ .rect = .{
            .bounds = .{ .x = rect.x, .y = y + (line_h - dot) / 2, .w = dot, .h = dot },
            .color = part.color,
            .radius = .all(dot / 2),
        } }) catch return;
        var buf: [64]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "{d} {s}", .{ @as(usize, @intFromFloat(part.value)), part.label }) catch part.label;
        try zui.widgets.labelDraw(f, .{
            .x = rect.x + dot * 2,
            .y = y,
            .w = rect.w - dot * 2,
            .h = line_h,
        }, text, .{ .role = .caption });
        y += line_h;
    }
}

/// One count, as a button that opens its page.
///
/// One line, because a zui button measures its text as one line
/// whatever is in it: the big-number tile the design draws came out
/// 280 px wide and was drawn off the edge of the window.
///
/// ponytail: a real tile needs a panel that takes a click, which zui
/// has no widget for. The navigation is what these are for, and a
/// button does that; the answer to "is anything wrong" is the list
/// beside them, which is the right way round.
fn tile(ui: *Ui, what: []const u8, n: usize, go: Msg) Ui.Node {
    return ui.button(ui.fmt("{s} {d}", .{ what, n }))
        .set(.width, .grow)
        .set(.tooltip, ui.fmt("Open {s}", .{what}))
        .on(.click, go)
        .node();
}

/// How many things need attention, said in words.
fn troubleNote(app: *const App, ui: *Ui) []const u8 {
    if (app.trouble.items.len == 0) return "Nothing is failed or stopped unexpectedly.";
    return ui.fmt("{d} need a look, newest first", .{app.trouble.items.len});
}

/// One row of what needs attention: what it is, and what the engine
/// said about it.
///
/// The engine's own reason rather than a word melocal chose, because
/// "Exited (137)" is the thing somebody can search for and "failed"
/// is not.
fn troubleRow(app: *const App, ui: *Ui, index: usize) Ui.Node {
    const g = app.snapshot() orelse return ui.label("").node();
    if (index >= app.trouble.items.len) return ui.label("").node();
    const at = app.trouble.items[index];
    if (at >= g.nodes.items.len) return ui.label("").node();
    const node = g.nodes.items[at];
    const why = node.reason orelse status_part.look(node.status).word;
    return ui.label(ui.fmt("{s} · {s}", .{ node.name, why })).node();
}

/// A page that is drawn in the design but not yet built.
///
/// It says what it will hold. The alternative is an empty chart,
/// which reads as a measured zero to anybody who glances at it, and
/// "nothing here" is a worse lie than "not built".
fn soon(ui: *Ui, area: Ui.Of(.column), title: []const u8, what: []const u8) Ui.Of(.column) {
    return area.set(.padding, .all(.lg)).set(.gap, .sm).mount(.{
        ui.label(title).set(.role, .heading),
        ui.label(what).set(.role, .caption),
    });
}

/// What the table is a table of, which is the page's own name.
fn tableLabel(app: *const App) []const u8 {
    return switch (app.page()) {
        .containers => "Containers on this machine",
        .images => "Images on this machine",
        .volumes => "Volumes on this machine",
        .networks => "Networks on this machine",
        else => "Everything on this machine",
    };
}

/// Which screen is open.
pub fn page(app: *const App) Page {
    return @fromBackingInt(@intCast(@min(app.nav_pick, Page.count - 1)));
}

/// The nav down the far left: one row per screen, with its count.
///
/// A list rather than ten buttons, because a list already has the
/// arrow keys, the accessible name and the picked row, and ten
/// buttons would each need a message of their own.
///
/// The count sits on the row rather than in the header, so the
/// number is in front of somebody wherever in the app they are. That
/// was the header's job and the header could only hold one line of
/// them.
fn nav(app: *const App, ui: *Ui) Ui.Of(.panel) {
    return ui.panel("")
        .set(.height, .grow)
        .set(.padding, .{ .top = .sm, .bottom = .sm, .left = .xs, .right = .xs })
        .set(.style, .{
            .background = .{ .solid = app.panel_fill },
            .border = .{ .sides = .{ 0, 1, 0, 0 }, .paint = .{ .solid = app.panel_line } },
        })
        .mount(.{
        ui.list(Page.count, .nav_pick, navRow)
            .set(.label, "Screens")
            .set(.height, .grow),
    });
}

/// One row of the nav: its icon, its name, and how many there are.
fn navRow(app: *const App, ui: *Ui, index: usize) Ui.Node {
    if (index >= Page.count) return ui.label("").node();
    const p: Page = @fromBackingInt(@intCast(index));
    const c = app.counts;

    // Only the four pages that are a list of one kind carry a
    // number. A count beside "Settings" would be a number with
    // nothing to count.
    const tail: []const u8 = switch (p) {
        .containers => ui.fmt("{d}", .{c.containers}),
        .images => ui.fmt("{d}", .{c.images}),
        .volumes => ui.fmt("{d}", .{c.volumes}),
        .networks => ui.fmt("{d}", .{c.networks}),
        else => "",
    };

    return ui.row().set(.gap, .sm).set(.cross_align, .center).mount(.{
        ui.icon(p.icon()),
        ui.label(p.name()).set(.width, .grow),
        ui.label(tail).set(.role, .caption),
    }).node();
}

/// The rail of controls down the left.
///
/// Everything stacked and full width, which is what a narrow column
/// is for: the three pickers used to sit in a row that had to wrap,
/// and a wrapping row is a row that did not fit.
fn rail(app: *const App, ui: *Ui) Ui.Of(.panel) {
    // A panel, not a column: only a panel takes a style, and a style
    // is how the rail gets a surface of its own so it reads as a rail
    // rather than as the left quarter of the canvas. The title is
    // empty because the rail's own headings say more than one word
    // over all of them would.
    const column = ui.panel("")
        .set(.height, .grow)
        .set(.padding, .all(.lg))
        .set(.gap, .sm)
        .set(.style, .{
        .background = .{ .solid = app.panel_fill },
        .border = .{ .sides = .{ 0, 1, 0, 0 }, .paint = .{ .solid = app.panel_line } },
    });

    if (!app.engine.up) return column.mount(.{
        ui.label("Nothing to filter until an engine answers.").set(.role, .caption),
    });

    // Headings, because the controls below them say their values and
    // not their names: a picker reading "Any project" and one reading
    // "Project" are a filter and a grouping, and nothing on either
    // says which. A word over each group is cheaper than a label on
    // every control and leaves the rail narrow.
    return column.mount(.{
        ui.label("Filter").set(.role, .caption).set(.weight, .bold),
        ui.searchField("Search", .filter_query),
        // The pickers: the same filter with its choices shown. A typed
        // query is fast once you know it exists and invisible until
        // then.
        ui.dropdown("Kind", app.filter_choices.kinds.items, .pick_kind).set(.width, .grow),
        ui.dropdown("Status", filter_part.status_choices, .pick_status).set(.width, .grow),
        ui.dropdown("Project", app.filter_choices.projects.items, .pick_project).set(.width, .grow),
        // A segmented control rather than a checkbox: zui draws a
        // checkbox's box 14 px wide, and zui's own audit rejects that
        // against WCAG 2.5.8's 24 x 24 minimum target.
        ui.segmented(&.{ "Everything", "Problems" }, .pick_problems).set(.width, .grow),
        ui.separator(),
        // What is on the map, as a list, picked together with it.
        //
        // A map on its own makes somebody hunt: the names do not fit
        // in a box at map scale, so the only way to find one is to
        // move the pointer over everything. A list beside it names
        // them all, and picking in either shows it in both. Every
        // tool that draws a map of anything does this, from a store
        // locator to a service map.
        ui.label(app.shownNote(ui)).set(.role, .caption).set(.weight, .bold),
        ui.list(app.table_rows.items.items.len, .rail_pick, railRow)
            .set(.label, "What the filter found")
            .set(.height, .grow),
        ui.separator(),
        // Reach and grouping below the list and folded away.
        //
        // Both are set once and then left; the list is read all the
        // time. Above and open, they pushed the list down the rail
        // and left it five rows tall in a window with room for
        // twenty. Everything in a rail is competing for the same
        // height, and a control nobody is touching should not win.
        // Grown to the rail's width: an expander sizes its header to
        // its title and nothing else, which came out 0 px wide here
        // and failed zui's own audit against WCAG 2.5.8's 24 x 24
        // minimum. A header nobody can hit is a section nobody can
        // open.
        ui.expander("How the map is drawn", .map_options_open).set(.width, .grow).mount(.{
            ui.column().set(.gap, .xs).mount(.{
                ui.label("Show around the selection").set(.role, .caption),
                ui.dropdown("Reach", focus_choices, .pick_focus).set(.width, .grow),
                ui.label("Group by").set(.role, .caption),
                ui.dropdown("Group by", group_choices, .pick_group).set(.width, .grow),
            }),
        }),
        ui.separator(),
        // Folded away, because naming a view is something somebody
        // does now and then and the list is something they read all
        // the time. Open, it was two more fixed-height rows taking
        // the room the list needed.
        //
        // The name box is here because the palette cannot take free
        // text: this is where the words come from and the palette is
        // where the saving and renaming happen.
        ui.expander("Views", .views_open).set(.width, .grow).mount(.{
            ui.column().set(.gap, .xs).mount(.{
                ui.searchField("Name this view", .view_name),
                ui.label(app.view_note.items).set(.role, .caption),
            }),
        }),
    });
}

/// The map, or the table, with the detail panel beside it.
fn stage(app: *const App, ui: *Ui) Ui.Of(.split) {
    // Two mounts, because zui has no conditional child and the panel
    // is either there or it is not. When it is not, the second side
    // is an empty column the split gives no room to.
    if (app.panel_open and app.panel_fits and app.page().browsing()) {
        return ui.split(.split_at).set(.height, .grow).mount(.{
            app.view_area(ui),
            links.panel(app, ui),
        });
    }
    return ui.split(.split_at).set(.height, .grow).mount(.{
        app.view_area(ui),
        ui.column(),
    });
}

/// What the middle shows: the map, or the same machine as a table.
fn view_area(app: *const App, ui: *Ui) Ui.Of(.column) {
    const area = ui.column().set(.height, .grow).set(.width, .grow).set(.gap, .sm);

    if (!app.engine.up) {
        return area.set(.padding, .all(.lg)).mount(.{
            ui.label(app.engine.text()),
        });
    }

    switch (app.page()) {
        .overview => return app.overviewPage(ui, area),
        // Built, but not yet: each says what it will hold rather
        // than drawing an empty frame, because an empty chart reads
        // as a measured zero.
        .insights => return soon(ui, area, "Insights", "Charts you aim yourself: plot this by that, as a donut or over time. #55."),
        .gpu => return soon(ui, area, "GPU", "Which containers ask for a card, and who is really holding it. #50, #51."),
        .logs => return soon(ui, area, "Logs", "Several containers tailed at once, interleaved by time. #54."),
        .settings => return soon(ui, area, "Settings", "Engines, how hard melocal leans on them, and what it may do. #56."),
        // The rest are the map and the table, which the rest of this
        // function already draws.
        .map, .containers, .images, .volumes, .networks => {},
    }

    // Two mounts again: a table and a canvas are different widgets.
    // Every page but the map is a list, and the map falls back to
    // one when there is too much to draw.
    if (app.show_table or app.page() != .map) {
        return area.set(.padding, .all(.lg)).mount(.{
            ui.label(app.tableNote()).set(.role, .caption),
            ui.table(
                table_part.columns,
                app.table_rows.items.items.len,
                .table_selection,
                .table_sort,
                tableCell,
            ).set(.label, app.tableLabel()).set(.height, .grow).set(.width, .grow),
        });
    }

    return area.mount(.{
        // Zoom in, zoom out, frame everything: the three buttons
        // every canvas puts on itself. The keys and the wheel do the
        // same, but a control somebody can see is the one they find,
        // and nobody guesses at a shortcut on a map they have never
        // opened before.
        ui.row().set(.gap, .xs).set(.padding, .{ .left = .sm, .right = .sm, .top = .sm }).mount(.{
            ui.iconButton(zui.icons.lucide.zoom_in, "Zoom in")
                .set(.variant, .flat)
                .set(.tooltip, "Zoom in (Ctrl and the wheel, or Ctrl +)")
                .on(.click, .zoom_in),
            ui.iconButton(zui.icons.lucide.zoom_out, "Zoom out")
                .set(.variant, .flat)
                .set(.tooltip, "Zoom out (Ctrl and the wheel, or Ctrl -)")
                .on(.click, .zoom_out),
            ui.iconButton(zui.icons.lucide.maximize, "Frame everything")
                .set(.variant, .flat)
                .set(.tooltip, "Frame everything (Shift 1)")
                .on(.click, .zoom_fit),
            ui.label(app.zoomNote(ui)).set(.role, .caption),
        }),
        // The map itself. `custom` hands a rect and the frame over,
        // which is how anything that is not a widget gets drawn, and
        // it is where the canvas takes its own input.
        //
        // Both ways: a custom node has no contents to size itself
        // from, so without these it is handed a rect of no width and
        // draws nothing at all, which looks exactly like a broken
        // renderer.
        ui.custom(app.mutable(), canvas_part.draw)
            .set(.height, .grow)
            .set(.width, .grow),
    });
}

/// Where the map will be drawn [E3]. For now it carries the counts, so
/// there is something true on screen rather than a placeholder.
/// The app, mutably, for `ui.custom`.
///
/// A screen function is handed `*const App` because describing a screen
/// must not change it. `custom` draws during the frame instead, and its
/// canvas has input to record, so it needs the other kind of pointer.
/// Narrow and ugly on purpose: this is the one place that does it.
fn mutable(app: *const App) *App {
    return @constCast(app);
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
pub fn snapshot(app: *const App) ?*const Graph {
    if (app.graph) |*g| return g;
    return null;
}

/// Whether a dismissal will actually be remembered.
///
/// A window that cannot write its data directory still works, but a click
/// that silently does not last is worse than one that says so.
pub fn dismissalNote(app: *const App) []const u8 {
    const store = app.dismissals orelse return "This will come back next time: the file cannot be written.";
    if (store.read_only) return "This will come back next time: the file was written by a newer melocal.";
    return "Dismissing it keeps it hidden after a restart.";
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
    // The filter and the trace are said here rather than in the rail.
    //
    // They have to be said somewhere: what a filter hid is invisible
    // to a screen reader, and so are the rings that tell the two
    // directions of a trace apart. In the rail they were two more
    // lines of prose competing with the list for height, in a rail
    // that was already overfull. The status bar is on every screen
    // and has the room.
    return ui.statusBar()
        .set(.left, &.{ app.context().name, app.filterText(ui), app.traceText(ui) })
        .set(.right, &.{ app.snapshotText(ui), app.followText() });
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
    // Said while it runs, because a map being rebuilt is a map that may
    // disagree with the machine for a moment, and somebody looking at it
    // should know that rather than trust it.
    if (app.resyncing) return "Events were missed. Listing everything again...";
    if (app.stream == null) return "Not following changes.";
    if (app.last_event_len > 0) return app.lastEvent();
    return "Live.";
}

/// Which snapshot the map is, and how much has happened since (#20).
///
/// Shown so that a map which has quietly stopped following is visible as
/// one: "snapshot 12" that never becomes 13 while containers come and go
/// is a bug somebody can see.
fn snapshotText(app: *const App, ui: *Ui) []const u8 {
    const g = app.snapshot() orelse return "No snapshot yet";
    if (app.gaps > 0) {
        return ui.fmt("Snapshot {d} · {d} recovered", .{ g.seq, app.gaps });
    }
    return ui.fmt("Snapshot {d}", .{g.seq});
}

pub fn build(app: *App, f: *zui.Ui.Frame) !void {
    f.title = "melocal";
    // Kept so `update`, which has no frame, can time a save on the same
    // clock as everything else.
    app.last_frame_ms = f.time_ms;
    app.panel_fill = f.theme.colors.surface;
    app.panel_line = f.theme.colors.border;

    // A group whose title was pressed last frame. Done here rather
    // than where the press was seen, because laying the map out again
    // frees the very placement that frame was still reading from.
    if (app.view.toggle) |name| {
        app.view.toggle = null;
        app.toggleGroup(name);
    }

    // A node let go of last frame. Same reason as the fold above: the
    // new position is in the layout memory, and reading it means
    // laying the map out again, which frees what that frame was
    // drawing from.
    if (app.view.dropped) {
        app.view.dropped = false;
        app.keepSelectionThrough(relayoutOnly);
    }

    // A page opened. The four that are a list of one kind say so in
    // the search box rather than filtering behind it: somebody who
    // opens Volumes and sees "kind:volume" in the box can edit it,
    // and can see why they are not being shown their containers.
    if (app.nav_pick != app.nav_shown) {
        app.nav_shown = app.nav_pick;
        app.openedPage();
    }

    // Double clicking a node drills into it, double clicking the
    // ground comes back out.
    //
    // Drilling in means showing that node and what it touches, which
    // is what the reach picker does; this is the same thing reached
    // by the gesture canvases use for it, rather than by a dropdown
    // somebody has to find first. Drilling in when already narrowed
    // goes one hop further out, so the gesture keeps working instead
    // of doing nothing the second time.
    if (app.view.drill) |_| {
        app.view.drill = null;
        app.pick_focus = if (app.pick_focus == 0)
            1
        else
            @min(app.pick_focus + 1, focus_choices.len - 1);
    }
    if (app.view.drill_out) {
        app.view.drill_out = false;
        app.pick_focus = 0;
    }

    app.reconnect(f);
    app.followEngine(f);
    app.saveSettings(f);
    app.chooseView();
    app.clampSplit(f);
    app.readPickers();
    app.readGrouping();
    app.problems_only = app.pick_problems == 1;
    app.refreshFilter();
    app.refreshChoices();
    app.showPickers();
    app.refreshTrace();
    app.refreshRows();
    app.syncSelection();
    app.refreshSides();
    // Every frame, unguarded: it is one pass over the nodes with no
    // allocation after the first, and guarding it on the snapshot's
    // seq would go stale the moment an event patched a status in
    // place without a relist.
    app.refreshTrouble();
    // The table has to exist before the screen is built, because the
    // palette's rows point at it.
    app.buildCommands();

    try zui.builder.render(f, app, screen);

    // Built again, because the selection is made *during* the render:
    // the canvas reads the keys and the pointer as it draws. Built
    // only before it, a command that depends on the selection carries
    // the previous frame's answer, and since the app draws no frames
    // while nothing is happening, "previous" can be a long time ago.
    // That left "Pin this" disabled with something plainly selected.
    app.buildCommands();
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
        const now: Remembered = .{ .split_at = app.split_at, .panel_open = app.panel_open };
        if (std.meta.eql(now, app.saved) and !app.views_changed) return;

        // The two fields, not the whole struct. Assigning a fresh
        // `Settings` would drop the saved views with it, every frame,
        // which is a quiet way to lose somebody's work.
        store.value.split_at = now.split_at;
        store.value.panel_open = now.panel_open;
        // Batched: zui writes it a second later, on a worker, so calling
        // this every frame a divider is dragged costs one write.
        store.changed(f.time_ms);
        app.saved = now;
        app.views_changed = false;
    }
}

/// This frame's commands, as they stand now.
fn buildCommands(app: *App) void {
    const acts = commands.table(.{
        .engine_up = app.engine.up,
        .panel_open = app.panel_open,
        .rail_open = app.rail_open,
        .showing_table = app.show_table,
        .problems_only = app.problems_only,
        .tracing = app.tracing,
        .has_selection = app.view.selected != null,
        .can_save_view = views_part.usable(app.view_name.items) != null,
        .view_open = app.open_view != null,
        .pinned = app.selectedIsPinned(),
        .moved = app.selectedWasMoved(),
    }, app.actions[0..commands.count]);
    // The saved views are commands too, two each: the palette is
    // where #30 asks for them to be listed, and a view nobody can
    // find is a view nobody has.
    var n = acts.len;
    for (app.savedViews(), 0..) |view, i| {
        if (n + 2 > app.actions.len) break;
        app.actions[n] = .{
            .name = "view.open",
            .label = app.viewLabel(i, "Open view: ", view.name.items),
        };
        n += 1;
        app.actions[n] = .{
            .name = "view.delete",
            .label = app.viewLabel(i, "Delete view: ", view.name.items),
        };
        n += 1;
    }
    _ = commands.paletteItems(app.actions[0..n], &app.palette_items);
    app.action_count = n;
}

/// The label for a view's palette entry, kept in a buffer of the
/// app's so it outlives the frame the action is dispatched on.
fn viewLabel(app: *App, i: usize, prefix: []const u8, name: []const u8) []const u8 {
    if (i >= app.view_labels.len) return prefix;
    const buf = &app.view_labels[i];
    const which: usize = if (std.mem.startsWith(u8, prefix, "Open")) 0 else 1;
    return std.fmt.bufPrint(&buf[which], "{s}{s}", .{ prefix, name }) catch prefix;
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
        // Past the fixed table are the saved views, two rows each:
        // open, then delete, in the order they are stored.
        if (i >= commands.count) {
            const at = (i - commands.count) / 2;
            if ((i - commands.count) % 2 == 0) app.openView(at) else app.deleteView(at);
            continue;
        }
        switch (@as(commands.Name, @fromBackingInt(@intCast(i)))) {
            .reconnect => {
                app.backoff.reset();
                app.retry_at_ms = 0;
                app.connect();
            },
            .refresh => app.relist(),
            .toggle_panel => app.panel_open = !app.panel_open,
            .toggle_rail => app.rail_open = !app.rail_open,
            .fold_all => app.foldAll(),
            .open_all => app.openEveryProject(),
            .save_view => app.saveView(),
            .rename_view => app.renameView(),
            .pin_selected => app.togglePin(),
            .put_back => app.putSelectedBack(),
            .toggle_problems => {
                app.problems_only = !app.problems_only;
                app.pick_problems = if (app.problems_only) 1 else 0;
            },
            .toggle_trace => {
                app.tracing = !app.tracing;
                if (!app.tracing) {
                    if (app.reach) |*r| r.deinit(app.gpa);
                    app.filter_choices.deinit(app.gpa);
                    app.reach = null;
                }
            },
            .toggle_view => {
                app.show_table = !app.show_table;
                // Chosen now, so the app stops deciding for them.
                app.view_chosen = true;
                app.table_by_default = false;
            },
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
        seen.app.events_since += 1;
        const written = std.fmt.bufPrint(&seen.app.last_event, "{s} {s} {s}", .{
            e.Type, e.Action, e.Actor.name() orelse e.Actor.ID[0..@min(12, e.Actor.ID.len)],
        }) catch seen.app.last_event[0..];
        seen.app.last_event_len = written.len;
    }
};

/// Folds a project into one node, or opens it again, and lays the map
/// out afresh so the change is on screen now rather than at the next
/// relist.
///
/// A collapsed group keeps the room it had, so opening it again moves
/// nothing: see `layout.placeSome`.
pub fn toggleGroup(app: *App, name: []const u8) void {
    if (app.collapsed.fetchRemove(name)) |gone| {
        app.gpa.free(gone.key);
    } else {
        const copy = app.gpa.dupe(u8, name) catch return;
        app.collapsed.put(app.gpa, copy, {}) catch {
            app.gpa.free(copy);
            return;
        };
    }
    app.relayout();
}

/// Lays the current snapshot out again, without listing the engine.
pub fn relayout(app: *App) void {
    const g = app.snapshot() orelse return;
    if (app.layout_memory == null) app.layout_memory = .init(app.gpa);

    // A filtered map is laid out from its own memory, over only the
    // nodes it shows.
    //
    // Laid out from the whole machine's memory, the few nodes left
    // keep the places they had in a crowd, which is far apart, so
    // framing them zooms out until each is a smudge with a long line
    // to the next one. Packed, they arrive beside each other, which
    // is what asking for them meant.
    //
    // Its own memory, thrown away each time, because the remembered
    // slots are the whole machine's and writing a packed layout into
    // them would move everything the next time the filter came off.
    const filtering = app.filter_mask.filtering and app.filter_mask.shown > 0;
    if (filtering) {
        if (app.focus_memory) |*m| m.clear() else app.focus_memory = .init(app.gpa);
        app.carryMovesOver();
    }

    const memory = if (filtering) &app.focus_memory.? else &app.layout_memory.?;
    const next = canvas_part.placeShown(
        app.gpa,
        g,
        memory,
        .{ .names = &app.collapsed },
        app.group_by,
        if (filtering) .{ .holds = maskHolds, .ctx = app } else .all,
    ) catch return;
    if (app.placement) |*old| old.deinit(app.gpa);
    app.placement = next;
    app.view.hover = null;
    app.view.hovered_link = null;
}

/// One cell of the table.
fn tableCell(app: *const App, ui: *Ui, row: usize, column: usize) Ui.Node {
    const g = app.snapshot() orelse return ui.label("").node();
    if (row >= app.table_rows.items.items.len) return ui.label("").node();
    const r = app.table_rows.items.items[row];
    if (r.node >= g.nodes.items.len) return ui.label("").node();

    // No colour here, unlike the map. A screen function describes and
    // has no frame, so it cannot read the theme, and a hard-coded red
    // would be the one colour in the app that ignores the theme. The
    // word says the status and the column sorts by how bad it is,
    // which is what a table is for.
    return ui.label(table_part.cellText(ui, g, r, column)).node();
}

/// Why the table is open, when it opened itself.
fn tableNote(app: *const App) []const u8 {
    if (!app.table_by_default) return "Every node, sortable by any column.";
    return "This machine has more on it than the map can show clearly, so the table is open instead. Ctrl+M for the map.";
}

/// Keeps the table's rows in step with the snapshot and the sort.
fn refreshRows(app: *App) void {
    const g = app.snapshot() orelse return;
    if (table_part.current(&app.table_rows, g, app.table_sort, &app.list_mask)) return;
    const next = table_part.build(app.gpa, g, app.table_sort, &app.list_mask) catch return;
    app.table_rows.deinit(app.gpa);
    app.table_rows = next;
    if (app.table_selection.at >= next.items.items.len) {
        app.table_selection = .{};
    }
}

/// The map and the table show the same snapshot, so picking in one
/// picks in the other: a row and a box are two views of one node, and
/// a panel that disagreed with the view beside it would be a bug
/// somebody would have to learn to live with.
fn syncSelection(app: *App) void {
    _ = app.snapshot() orelse return;
    const p = if (app.placement) |*it| it else return;
    const rows = app.table_rows.items.items;

    // Three places can hold the selection now: the map, the table,
    // and the rail's list of what is shown. Whichever of them moved
    // since the last frame is the one that meant it, and the other
    // two are told. Without the "since the last frame" part they
    // fight: each would keep writing its own idea back over the
    // others and the selection would never move at all.
    if (app.rail_pick != app.rail_shown and app.rail_pick < rows.len) {
        app.selectRow(app.rail_pick, p);
    } else if (app.show_table and app.table_selection.at != app.table_shown and
        app.table_selection.at < rows.len)
    {
        app.selectRow(app.table_selection.at, p);
    } else if (app.view.selected) |box| {
        // The map moved, or nothing did.
        if (box >= p.boxes.items.len) return;
        const node = p.boxes.items[box].node;
        for (rows, 0..) |row, i| {
            if (row.node != node) continue;
            app.table_selection = .{ .at = i, .anchor = i };
            app.rail_pick = i;
            break;
        }
    }

    app.rail_shown = app.rail_pick;
    app.table_shown = app.table_selection.at;
}

/// Which things need a look, newest first.
///
/// Everything the engine calls bad, plus what is stopped with a
/// reason other than somebody stopping it. A container somebody
/// stopped on purpose is not a problem, and a list that says it is
/// is a list people learn to ignore.
fn refreshTrouble(app: *App) void {
    const g = app.snapshot() orelse return;
    app.trouble.clearRetainingCapacity();
    for (g.nodes.items, 0..) |node, i| {
        if (!node.status.isBad()) continue;
        app.trouble.append(app.gpa, i) catch return;
    }
    if (app.trouble_pick >= app.trouble.items.len) app.trouble_pick = 0;
}

/// Sets the search box to what the page that just opened is a list
/// of, so the narrowing is visible and editable rather than hidden.
///
/// A page that is not a list of one kind clears whatever a kind page
/// left behind, but only that: a query somebody typed themselves is
/// theirs, and quietly wiping it would be the app arguing with them.
fn openedPage(app: *App) void {
    const text = app.filter_query.items;
    // Exactly what a kind page writes and nothing else: one term,
    // beginning with `kind:`. Anything with a space in it has more
    // in it than this function put there.
    const ours = std.mem.startsWith(u8, text, "kind:") and
        std.mem.indexOfScalar(u8, text, ' ') == null;

    if (app.page().kind()) |kind| {
        app.filter_query.clearRetainingCapacity();
        app.filter_query.appendSlice(app.gpa, "kind:") catch return;
        app.filter_query.appendSlice(app.gpa, kind) catch return;
    } else if (ours) {
        app.filter_query.clearRetainingCapacity();
    } else {
        // Somebody's own query, on a page that narrows nothing.
        return;
    }
    app.refreshFilter();
}

/// Points the map and both lists at one row.
fn selectRow(app: *App, at: usize, p: *const canvas_part.Placement) void {
    const node = app.table_rows.items.items[at].node;
    app.view.selected = p.boxOfNode(node);
    app.table_selection = .{ .at = at, .anchor = at };
    app.rail_pick = at;
}

/// Opens the table instead of the map when the map would be a wall.
///
/// Once only, and only if nobody has chosen a view yet: an app that
/// kept overriding the view somebody picked would be worse than one
/// that never helped.
fn chooseView(app: *App) void {
    if (app.view_chosen) return;
    const g = app.snapshot() orelse return;
    app.view_chosen = true;
    if (g.liveNodes() > table_part.too_many_to_draw) {
        app.show_table = true;
        app.table_by_default = true;
    }
}

/// Works out what the filter matches, when it has changed.
fn refreshFilter(app: *App) void {
    const g = app.snapshot() orelse return;
    const q = filter_part.parse(app.filter_query.items);
    const focus = app.focusNow();
    if (app.filter_mask.current(g, &q, app.problems_only) and
        std.meta.eql(focus, app.focused)) return;

    var next = filter_part.apply(app.gpa, g, &q, app.problems_only, &app.pinned) catch return;
    // The list keeps the filter's own result; only the map is
    // narrowed to what the selection touches.
    app.list_mask.deinit(app.gpa);
    app.list_mask = next.clone(app.gpa) catch .{};
    if (focus) |origin| app.narrowToFocus(g, &next, origin);

    // What somebody has narrowed to is what the window should be full
    // of; the map frames it on the next frame, when it has a rectangle.
    app.view.refit = true;
    app.filter_mask.deinit(app.gpa);
    if (app.reach) |*r| r.deinit(app.gpa);
    app.filter_choices.deinit(app.gpa);
    app.filter_mask = next;
    app.focused = focus;
    // The mask decides what is laid out now, so a new mask is a new
    // layout. Here rather than in the canvas, because laying the map
    // out again frees what a frame would be drawing from.
    app.keepSelectionThrough(relayoutOnly);
}

/// What the map is focused on, if anything.
///
/// A focus is the selection, so nothing new has to be picked: looking
/// at something and narrowing to it are one move.
fn focusNow(app: *const App) ?usize {
    if (app.pick_focus == 0) return null;
    return app.selectedNode();
}

/// Makes the map about one thing and what is around it.
///
/// This replaces the filter rather than being ANDed with it, and that
/// is the point. The filter says what somebody can pick from; once
/// they have picked, what is around their pick is the answer, whether
/// or not the things around it are the kind they were searching. A
/// container focused while the kind picker says "container" has to
/// show its volumes, or focusing it has told nobody anything.
fn narrowToFocus(app: *App, g: *const Graph, mask: *filter_part.Mask, origin: usize) void {
    var near = filter_part.near(app.gpa, g, origin, app.pick_focus) catch return;
    defer near.deinit(app.gpa);

    var shown: usize = 0;
    for (0..g.nodes.items.len) |i| {
        if (near.isSet(i)) {
            mask.bits.set(i);
            shown += 1;
        } else {
            mask.bits.unset(i);
        }
    }
    mask.shown = shown;
    mask.filtering = true;
}

/// How far a focus reaches, as the rail offers it.
pub const focus_choices: []const []const u8 = &.{ "Everything", "What it touches", "Two hops", "Three hops" };

/// What the filter is doing, in words.
pub fn filterText(app: *const App, ui: *Ui) []const u8 {
    // Nothing on a page the filter does not reach. The query is
    // still there and comes back with the map, but saying "46 of 421
    // shown" under a page showing neither is a sentence about a
    // screen somebody is not looking at.
    if (!app.page().browsing()) return "";
    const q = filter_part.parse(app.filter_query.items);
    var buf: [filter_part.max_query + 96]u8 = undefined;
    return ui.fmt("{s}", .{filter_part.describe(&buf, &app.filter_mask, &q)});
}

/// Works out what the selection reaches, when it has changed.
///
/// Following the selection rather than freezing on the node the trace
/// started from: moving the selection while tracing is how somebody
/// walks a chain, and a trace that stayed behind would be a trace of
/// where they used to be.
fn refreshTrace(app: *App) void {
    if (!app.tracing) return;
    const g = app.snapshot() orelse return;
    const p = if (app.placement) |*it| it else return;
    const box = app.view.selected orelse return;
    if (box >= p.boxes.items.len) return;
    const node = p.boxes.items[box].node;

    if (app.reach) |*r| if (r.current(g, node)) return;
    const next = trace_part.from(app.gpa, g, node) catch return;
    if (app.reach) |*r| r.deinit(app.gpa);
    app.filter_choices.deinit(app.gpa);
    app.reach = next;
}

/// What the trace is showing, in words, or nothing when not tracing.
pub fn traceText(app: *const App, ui: *Ui) []const u8 {
    const r = if (app.reach) |*it| it else return "";
    const g = app.snapshot() orelse return "";
    var buf: [256]u8 = undefined;
    return ui.fmt("{s}", .{trace_part.describe(&buf, r, g)});
}

/// The kinds and projects the pickers offer, for this snapshot.
fn refreshChoices(app: *App) void {
    const g = app.snapshot() orelse return;
    if (app.filter_choices.current(g)) return;
    const next = filter_part.choices(app.gpa, g) catch return;
    app.filter_choices.deinit(app.gpa);
    app.filter_choices = next;
}

/// Takes whatever a picker was moved to last frame into the query.
///
/// The query is the one source of truth: a picker does not filter
/// anything itself, it writes a term. That is what keeps the typed box
/// and the pickers from ever disagreeing, and it means a term somebody
/// typed by hand moves the picker that owns it.
fn readPickers(app: *App) void {
    const q = filter_part.parse(app.filter_query.items);
    // Against what they were last *shown* as, not against what the
    // query says now: a term typed into the box also makes those two
    // differ, and acting on that would throw the typing away.
    const was = app.shown_picks;
    const now: [3]usize = .{ app.pick_kind, app.pick_status, app.pick_project };
    const fields: [3]filter_part.Field = .{ .kind, .status, .project };
    const lists: [3][]const []const u8 = .{
        app.filter_choices.kinds.items,
        filter_part.status_choices,
        app.filter_choices.projects.items,
    };

    for (was, now, fields, lists) |before, after, field, list| {
        if (before == after) continue;
        // Index 0 is the "any" entry, which means no term at all.
        const value: []const u8 = if (after == 0 or after >= list.len) "" else list[after];
        var buf: [filter_part.max_query]u8 = undefined;
        const text = filter_part.with(&buf, &q, field, value);
        app.filter_query.clearRetainingCapacity();
        app.filter_query.appendSlice(app.gpa, text) catch {};
        return;
    }
}

/// Moves the pickers to whatever the query says, so typing a term by
/// hand is shown in the picker that owns it.
fn showPickers(app: *App) void {
    const q = filter_part.parse(app.filter_query.items);
    app.pick_kind = filter_part.choiceOf(&q, .kind, app.filter_choices.kinds.items);
    app.pick_status = filter_part.choiceOf(&q, .status, filter_part.status_choices);
    app.pick_project = filter_part.choiceOf(&q, .project, app.filter_choices.projects.items);
    app.shown_picks = .{ app.pick_kind, app.pick_status, app.pick_project };
}

/// The narrowest either side of the split is allowed to get, in
/// logical pixels.
///
/// The left side has to hold a picker, which zui draws about 200 wide
/// and which cannot shrink; the right has to hold a link's text at
/// some readable width.
pub const min_left = 264;
/// What the rail may not be narrower or wider than, in logical pixels.
///
/// Narrower and it cannot hold a dropdown's label; wider and it is
/// taking room from the thing it is a rail for.
/// The nav's bounds in pixels: wide enough for "Containers" and its
/// count, narrow enough that it is never the widest thing on screen.
pub const min_nav = 168;
pub const max_nav = 216;
pub const min_rail = 252;
/// As far as a divider may be pushed: far enough to be shut, not so
/// far that the divider itself is off the window.
const shut = 0.97;
pub const max_rail = 380;
pub const min_right = 200;

/// Keeps the divider where both sides still fit.
///
/// zui's `split` takes a fraction and no minimum, so dragging it far
/// enough made the left column narrower than its own contents, and a
/// column is as wide as its widest child whatever the split says: the
/// map, the pickers and the counts were all drawn straight over the
/// panel beside them. The two sides were not aware of each other.
fn clampSplit(app: *App, f: *zui.Ui.Frame) void {
    const width = f.width / f.scale;
    if (width <= 0) return;

    // Three dividers, nested, so each is clamped against what the one
    // outside it left rather than against the whole window. The nav
    // took its share of the window; the rail takes its share of the
    // rest; the panel takes its share of what the rail left. Clamping
    // all three against the window was the bug that put the table's
    // last two columns off the edge: the stage thought it had 418 px
    // and had 250.
    //
    // Every bound is checked against its partner before it is used.
    // On a narrow window a minimum can be more than the share it is
    // being clamped into, so the low bound passes the high one and
    // `std.math.clamp` asserts: a crash on resize, which is exactly
    // what a minimum was supposed to prevent.
    const nav_low = min_nav / width;
    const nav_high = @min(max_nav / width, 0.4);
    app.nav_at = if (nav_low > nav_high) nav_high else std.math.clamp(app.nav_at, nav_low, nav_high);

    // What the nav left. The rail's fraction is of this, not of the
    // window, because the rail is the inner split's first pane.
    const body_w = width * (1 - app.nav_at);
    if (body_w <= 0) return;

    // Nav, rail and stage all at their minimum is more than some
    // windows have. The rail stands down first.
    app.rail_fits = body_w - min_rail >= min_left;
    if (!app.rail_fits) {
        app.split_at = shut;
        app.panel_fits = false;
        return;
    }

    const rail_low = min_rail / body_w;
    const rail_high = @min(max_rail / body_w, 0.5);
    app.rail_at = if (rail_low > rail_high)
        rail_high
    else
        std.math.clamp(app.rail_at, rail_low, rail_high);

    const stage_w = body_w * (1 - app.rail_at);
    if (stage_w <= min_left + min_right) {
        // Not 1: a split at its far end puts the divider on the
        // window's edge, and a divider has a width of its own, so the
        // last few pixels of it are drawn outside the window.
        app.split_at = shut;
        // And the panel is not drawn: three pixels of panel is not a
        // panel, it is a heading drawn off the side of the window.
        // The wish to have it open is kept, so it comes back when the
        // window is wide enough for it again.
        app.panel_fits = false;
        return;
    }
    app.panel_fits = true;
    const low = min_left / stage_w;
    const high = (stage_w - min_right) / stage_w;
    app.split_at = @min(shut, if (low > high) high else std.math.clamp(app.split_at, low, high));
}

/// What the map can be grouped by, in the picker's order.
///
/// Namespace and cluster node, which #30 also asks for, are not here:
/// nothing has a namespace until #8, and a picker offering choices
/// that do nothing is worse than one that is short.
pub const group_choices: []const []const u8 = &.{ "Project", "Context", "Nothing" };

/// Takes a grouping the picker was moved to, and lays out again.
///
/// The selection is kept across the regroup by remembering which
/// *node* was selected rather than which box: every box index changes
/// when the areas do, so keeping the index would silently select
/// something else, which is worse than losing the selection outright.
fn readGrouping(app: *App) void {
    const want: canvas_part.By = switch (app.pick_group) {
        0 => .project,
        1 => .context,
        else => .none,
    };
    if (want.eql(app.group_by)) return;

    const node = blk: {
        const p = if (app.placement) |*it| it else break :blk null;
        const box = app.view.selected orelse break :blk null;
        if (box >= p.boxes.items.len) break :blk null;
        break :blk p.boxes.items[box].node;
    };

    app.group_by = want;
    // Grouping decides which area a node is in, and the remembered
    // slots are per area, so they mean nothing under a new grouping.
    if (app.layout_memory) |*m| m.clear();
    app.relayout();

    if (node) |n| {
        if (app.placement) |*p| app.view.selected = p.boxOfNode(n);
    }
}

/// The saved views, or nothing when there is no store.
pub fn savedViews(app: *const App) []const settings.View {
    const store = if (app.store) |*it| it else return &.{};
    return store.value.views.items;
}

/// Saves what is on screen under the name in the view box.
///
/// A name already used is overwritten rather than added twice: two
/// views with one name is a thing somebody has to tell apart by
/// guessing, and overwriting is what they meant.
fn saveView(app: *App) void {
    const store = if (app.store) |*it| it else return;
    const name = views_part.usable(app.view_name.items) orelse return;

    var made: settings.View = .{};
    errdefer views_part.free(app.gpa, &made);
    app.fillView(&made, name) catch return;

    if (views_part.indexOf(store.value.views.items, name)) |at| {
        views_part.free(app.gpa, &store.value.views.items[at]);
        store.value.views.items[at] = made;
    } else {
        if (store.value.views.items.len >= settings.max_views) {
            views_part.free(app.gpa, &made);
            app.sayAboutView("There is no room for another view. Delete one first.") catch {};
            return;
        }
        store.value.views.append(app.gpa, made) catch {
            views_part.free(app.gpa, &made);
            return;
        };
    }
    app.views_changed = true;
    app.sayAboutView("") catch {};
}

fn fillView(app: *const App, into: *settings.View, name: []const u8) !void {
    try views_part.setText(app.gpa, &into.name, name);
    try views_part.setText(app.gpa, &into.query, app.filter_query.items);
    into.problems_only = app.problems_only;
    into.group_by = views_part.groupingOf(app.group_by);
    try views_part.setText(app.gpa, &into.group_label, switch (app.group_by) {
        .label => |key| key,
        else => "",
    });
    try views_part.setNames(app.gpa, &into.collapsed, &app.collapsed);
    try views_part.setNames(app.gpa, &into.pinned, &app.pinned);
    into.split_at = app.split_at;
    into.panel_open = app.panel_open;
}

/// Puts a saved view back, and says what of it is gone.
fn openView(app: *App, at: usize) void {
    const store = if (app.store) |*it| it else return;
    if (at >= store.value.views.items.len) return;
    const view = &store.value.views.items[at];

    views_part.setText(app.gpa, &app.filter_query, view.query.items) catch {};
    views_part.setText(app.gpa, &app.view_name, view.name.items) catch {};
    app.problems_only = view.problems_only;
    app.pick_problems = if (view.problems_only) 1 else 0;

    views_part.setText(app.gpa, &app.group_label, view.group_label.items) catch {};
    app.group_by = views_part.groupingFrom(view.group_by, app.group_label.items);
    app.pick_group = switch (app.group_by) {
        .project => 0,
        .context => 1,
        else => 2,
    };

    views_part.intoSet(app.gpa, &app.collapsed, view.collapsed.items) catch {};
    views_part.intoSet(app.gpa, &app.pinned, view.pinned.items) catch {};
    app.split_at = view.split_at;
    app.panel_open = view.panel_open;

    // The grouping and what is folded both decide the areas, so the
    // remembered slots mean nothing now.
    if (app.layout_memory) |*m| m.clear();
    app.relayout();

    // Opened either way, and then told what is not here. Refusing to
    // open it would be worse, and opening it silently would leave
    // somebody waiting for a node that is not coming.
    var buf: [256]u8 = undefined;
    const said = if (app.snapshot()) |g|
        views_part.missingIn(view, g).describe(&buf, view.name.items)
    else
        "";
    app.sayAboutView(said) catch {};
    app.open_view = at;
}

fn deleteView(app: *App, at: usize) void {
    const store = if (app.store) |*it| it else return;
    if (at >= store.value.views.items.len) return;
    var gone = store.value.views.orderedRemove(at);
    views_part.free(app.gpa, &gone);
    app.views_changed = true;
    app.sayAboutView("") catch {};
}

/// Renames the view whose name is open in the box.
///
/// The palette cannot take free text, so the new name comes from the
/// box and the command renames whichever view is open. Clunkier than
/// typing it in the palette, and the alternative was a rename that
/// could only ever call a view what it was already called.
fn renameView(app: *App) void {
    const store = if (app.store) |*it| it else return;
    const at = app.open_view orelse return;
    if (at >= store.value.views.items.len) return;
    const name = views_part.usable(app.view_name.items) orelse return;
    if (views_part.indexOf(store.value.views.items, name)) |clash| {
        if (clash != at) {
            app.sayAboutView("Another view is already called that.") catch {};
            return;
        }
    }
    views_part.setText(app.gpa, &store.value.views.items[at].name, name) catch return;
    app.views_changed = true;
    app.sayAboutView("") catch {};
}

fn sayAboutView(app: *App, text: []const u8) !void {
    try views_part.setText(app.gpa, &app.view_note, text);
}

/// The layout key of whatever is selected, or null.
fn selectedKey(app: *const App) ?[]const u8 {
    const g = app.snapshot() orelse return null;
    const p = if (app.placement) |*it| it else return null;
    const box = app.view.selected orelse return null;
    if (box >= p.boxes.items.len) return null;
    const node = p.boxes.items[box].node;
    if (node >= g.nodes.items.len) return null;
    return g.nodes.items[node].layout_key;
}

pub fn selectedIsPinned(app: *const App) bool {
    const key = app.selectedKey() orelse return false;
    return app.pinned.contains(key);
}

/// Pins or unpins the selection.
fn togglePin(app: *App) void {
    const key = app.selectedKey() orelse return;
    if (app.pinned.fetchRemove(key)) |gone| {
        app.gpa.free(gone.key);
        return;
    }
    const owned = app.gpa.dupe(u8, key) catch return;
    app.pinned.put(app.gpa, owned, {}) catch {
        app.gpa.free(owned);
        return;
    };
}

/// Lays the map out again, keeping whatever was selected selected.
///
/// Every box index changes when the boxes do, so keeping the index
/// would quietly select a different thing, which is worse than losing
/// the selection outright.
fn keepSelectionThrough(app: *App, comptime redo: fn (*App) void) void {
    const node = if (app.selectedNode()) |n| n else null;
    redo(app);
    if (node) |n| {
        if (app.placement) |*place| app.view.selected = place.boxOfNode(n);
    }
}

fn relayoutOnly(app: *App) void {
    app.relayout();
}

/// Which graph node is selected, by its index in the snapshot.
fn selectedNode(app: *const App) ?usize {
    const p = if (app.placement) |*it| it else return null;
    const box = app.view.selected orelse return null;
    if (box >= p.boxes.items.len) return null;
    return p.boxes.items[box].node;
}

/// Puts the selected node back where the layout wanted it.
fn putSelectedBack(app: *App) void {
    const key = app.selectedKey() orelse return;
    const m = if (app.layout_memory) |*it| it else return;
    if (!m.moved.contains(key)) return;
    m.unnudge(key);
    app.keepSelectionThrough(relayoutOnly);
}

/// Whether the selected node has been dragged off its slot.
pub fn selectedWasMoved(app: *const App) bool {
    const key = app.selectedKey() orelse return false;
    const m = if (app.layout_memory) |*it| it else return false;
    return m.moved.contains(key);
}

/// Narrows a first launch to the containers.
fn startOnContainers(app: *App, g: *const Graph) void {
    // Only when nothing is already set: a saved view, or a filter
    // typed before the engine answered, is what somebody asked for.
    if (app.filter_query.items.len > 0) return;
    for (g.nodes.items) |node| {
        if (node.id.len == 0) continue;
        if (!std.mem.eql(u8, node.kind, "container")) continue;
        app.filter_query.appendSlice(app.gpa, "kind:container") catch {};
        return;
    }
}

/// Folds every project in a snapshot.
fn foldEveryProject(app: *App, g: *const Graph) void {
    for (g.nodes.items) |node| {
        if (node.id.len == 0) continue;
        const group = node.group orelse continue;
        if (group.len == 0 or app.collapsed.contains(group)) continue;
        const copy = app.gpa.dupe(u8, group) catch return;
        app.collapsed.put(app.gpa, copy, {}) catch {
            app.gpa.free(copy);
            return;
        };
    }
}

/// Opens every project at once, for somebody who does want the wall.
fn openEveryProject(app: *App) void {
    var it = app.collapsed.keyIterator();
    while (it.next()) |key| app.gpa.free(key.*);
    app.collapsed.clearRetainingCapacity();
    app.keepSelectionThrough(relayoutOnly);
}

/// Folds every project back up.
fn foldAll(app: *App) void {
    const g = app.snapshot() orelse return;
    app.foldEveryProject(g);
    app.keepSelectionThrough(relayoutOnly);
}

/// Answers the layout's question about one node, for a filtered map.
fn maskHolds(ctx: *const anyopaque, i: usize) bool {
    const app: *const App = @ptrCast(@alignCast(ctx));
    return app.filter_mask.holds(i);
}

/// Copies what has been dragged into the focused map's own memory.
///
/// A node somebody moved stays moved whether or not a filter is on:
/// the two memories hold different slots on purpose, but where
/// somebody put something is not a slot.
fn carryMovesOver(app: *App) void {
    const from = if (app.layout_memory) |*m| m else return;
    const into = if (app.focus_memory) |*m| m else return;
    var it = from.moved.iterator();
    while (it.next()) |e| _ = into.nudge(e.key_ptr.*, e.value_ptr.*) catch {};
}

/// One row of the rail's list: what it is called, and what it is.
fn railRow(app: *const App, ui: *Ui, index: usize) Ui.Node {
    const g = app.snapshot() orelse return ui.label("").node();
    const rows = app.table_rows.items.items;
    if (index >= rows.len) return ui.label("").node();
    const node = g.nodes.items[rows[index].node];

    // The status word only when it is worth saying. "ok" on every row
    // of a list is a column of the word "ok", which says nothing and
    // takes the room the name needed.
    const look = status_part.look(node.status);
    if (node.status == .ok) return ui.label(node.name).node();
    return ui.label(ui.fmt("{s} · {s}", .{ node.name, look.word })).node();
}

/// How many of the machine the list is showing.
fn shownNote(app: *const App, ui: *Ui) []const u8 {
    const shown = app.table_rows.items.items.len;
    if (!app.list_mask.filtering) return ui.fmt("{d} found", .{shown});
    return ui.fmt("{d} of {d} found", .{ shown, app.list_mask.total });
}

/// The name of whatever is selected, or null.
pub fn selectedName(app: *const App) ?[]const u8 {
    const g = app.snapshot() orelse return null;
    const node = app.selectedNode() orelse return null;
    if (node >= g.nodes.items.len) return null;
    return g.nodes.items[node].name;
}

/// What the panel says above the two lists.
pub fn sidesNote(app: *const App, ui: *Ui) []const u8 {
    const g = app.snapshot() orelse return "";
    const node = app.selectedNode() orelse return "";
    if (node >= g.nodes.items.len) return "";
    const it = g.nodes.items[node];
    const look = status_part.look(it.status);
    if (it.status == .ok) return ui.fmt("{s}", .{it.kind});
    return ui.fmt("{s} · {s}", .{ it.kind, look.word });
}

/// Rebuilds the two lists when the selection moves.
fn refreshSides(app: *App) void {
    const node = app.selectedNode();
    if (std.meta.eql(node, app.sides_of)) return;
    app.sides_of = node;
    app.needs.clearRetainingCapacity();
    app.needed_by.clearRetainingCapacity();
    app.pick_need = 0;
    app.pick_needed_by = 0;

    const g = app.snapshot() orelse return;
    const at = node orelse return;
    if (at >= g.nodes.items.len) return;
    const id = g.nodes.items[at].id;

    for (g.edges.items) |edge| {
        const guess = edge.confidence == .inferred;
        if (std.mem.eql(u8, edge.from, id)) {
            const other = g.by_id.get(edge.to) orelse continue;
            app.needs.append(app.gpa, .{ .node = other, .kind = edge.kind, .guess = guess }) catch return;
        } else if (std.mem.eql(u8, edge.to, id)) {
            const other = g.by_id.get(edge.from) orelse continue;
            app.needed_by.append(app.gpa, .{ .node = other, .kind = edge.kind, .guess = guess }) catch return;
        }
    }
}

/// How far the map is zoomed, as a percentage.
///
/// Said out loud because the buttons beside it otherwise give no
/// sign of having done anything on a map whose nodes are already
/// small, and because somebody who has zoomed a long way in wants to
/// know how far out they have to come back.
fn zoomNote(app: *const App, ui: *Ui) []const u8 {
    return ui.fmt("{d:.0}%", .{app.view.zoom * 100});
}
