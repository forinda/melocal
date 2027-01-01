// SPDX-License-Identifier: MIT

//! Settings that outlive a run (#12), in a file under the XDG config
//! directory.
//!
//! The spec called for SQLite. A zui binary links no libc, so SQLite
//! would mean taking libc on for a handful of values that have no
//! queries, no joins and no concurrent writers. zui's own `Persisted`
//! already does the hard parts of keeping a struct in a file, and does
//! them better than hand-rolled code would:
//!
//!   * versioned JSON, with an upgrade chain for older shapes
//!   * a temporary file, synced, renamed over the old one, and the
//!     directory synced: a crash leaves the old file or the new one,
//!     never half of one
//!   * a file that does not read is renamed `.broken` and the defaults
//!     are used, rather than the app refusing to start
//!   * a file from a newer version is never written over
//!   * saves batched on the frame clock, written on a worker, so frames
//!     never wait for the disk
//!
//! So this file is the shape of the data and where it lives, and nothing
//! about files at all.
//!
//! Only preferences belong here. Nothing read from an engine is written:
//! if this directory is deleted melocal forgets how the window was
//! arranged and nothing else, which is the rule the store is designed
//! around.

const std = @import("std");
const zui = @import("zui");

const activity = @import("activity.zig");

/// Reverse DNS, because `zui.paths` requires it of an app id: it becomes
/// a directory name, so `melocal` alone would be a path element with no
/// owner in it. The window's title is still just "melocal".
pub const app_id = "io.github.forinda.melocal";

/// The file's name inside the config directory.
pub const file_name = "settings.json";

/// What melocal remembers between runs.
///
/// Every field needs a default that is correct on a first launch, since
/// that is what a missing or unreadable file falls back to.
pub const Settings = struct {
    /// Where the divider sits between the canvas and the detail panel,
    /// as a fraction of the width (#11).
    split_at: f32 = 0.72,
    /// Whether the detail panel is shown.
    panel_open: bool = true,

    /// Clamps anything a hand-edited or older file may hold.
    ///
    /// The file is the user's to edit, which is half the point of text,
    /// so a fraction of 40 or -3 is a thing that happens. A divider
    /// dragged off the window cannot be dragged back, so this is the
    /// difference between an odd setting and an app that has to be fixed
    /// by deleting its config.
    pub fn clamped(s: Settings) Settings {
        var out = s;
        if (!std.math.isFinite(out.split_at)) out.split_at = 0.72;
        out.split_at = std.math.clamp(out.split_at, 0.2, 0.9);
        return out;
    }
};

pub const Store = zui.Persisted(Settings, .{});

/// Opens the store, making the config directory if it is not there.
///
/// The directory is the user's alone, mode 0700, which is `zui.paths`'
/// doing and the right default for anything an app keeps.
pub fn open(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) !Store {
    var dirs = try zui.paths.dirs(gpa, env, app_id);
    defer dirs.deinit(gpa);

    try zui.paths.create(io, dirs.config);
    return Store.load(gpa, io, dirs.config, file_name, .{});
}

/// Opens the activity log under the state directory, which is where
/// history goes: it is about this machine, not a preference anyone would
/// carry to another one.
pub fn openLog(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) !activity.Log {
    var dirs = try zui.paths.dirs(gpa, env, app_id);
    defer dirs.deinit(gpa);

    try zui.paths.create(io, dirs.state);
    return activity.Log.open(io, dirs.state, log_name);
}

/// The activity log's name inside the state directory.
pub const log_name = "activity.log";
