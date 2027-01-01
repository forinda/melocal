// SPDX-License-Identifier: MIT

//! How a status looks on the map (#23).
//!
//! Four carriers, deliberately redundant, because each one fails
//! somewhere:
//!
//!   * a **word** — the most accessible of all, and the first thing a
//!     screen reader gets; culled when a box is too small to hold it.
//!   * a **glyph** — survives greyscale and colour blindness; culled
//!     when the box is smaller still.
//!   * a **border shape** — its width and whether it is dashed. This is
//!     the one that is left when a map is zoomed right out, and it is
//!     why status is legible at any distance.
//!   * a **colour** — fastest to read, and the only one that is no use
//!     to a colour-blind reader or in a printed screenshot.
//!
//! Colour is last on that list on purpose. The rule the issue sets is
//! that it never carries status alone, and the way to keep that true is
//! for the shape to be decided first and the colour added after.
//!
//! The colours are chosen to clear 3:1 against both themes' surfaces,
//! which is the WCAG 1.4.11 bar for something that is not text, and
//! `zui.Theme.contrast` checks it in a test rather than by eye.

const std = @import("std");
const zui = @import("zui");
const model = @import("../../graph/model.zig");

pub const Status = model.Status;

/// How a border is drawn, which is what carries status when a box is
/// too small for anything else.
pub const Stroke = enum {
    /// Nothing is wrong: the thinnest line, so a healthy map is quiet.
    thin,
    /// Something is wrong and settled: a heavy line that reads as a
    /// box drawn twice.
    heavy,
    /// Not wrong, but not finished either: a broken line.
    dashed,
    /// Nothing is known: the faintest mark, so an unknown is plainly
    /// not a claim.
    faint,

    /// Pixels, at the frame's scale.
    pub fn width(s: Stroke, scale: f32) f32 {
        const px: f32 = switch (s) {
            .thin => 1,
            .heavy => 3,
            .dashed => 2,
            .faint => 1,
        };
        return @max(1, @round(px * scale));
    }

    pub fn dashes(s: Stroke) bool {
        return s == .dashed;
    }
};

/// Everything a status looks like.
pub const Look = struct {
    /// Said out loud, and drawn when there is room.
    word: []const u8,
    /// One character, drawn in the corner when there is room for it.
    ///
    /// Kept to marks this app already draws elsewhere, so none of them
    /// can come out as a missing-glyph box in the bundled font.
    glyph: []const u8,
    stroke: Stroke,
    tone: Tone,

    /// Read from the theme, so a custom theme is honoured and a high
    /// contrast one is not fought with hard-coded hexes.
    pub fn color(l: Look, theme: *const zui.Theme) zui.Color {
        return switch (l.tone) {
            .bad => theme.colors.invalid,
            .warn => theme.colors.warningColor(),
            .ok, .quiet => theme.colors.text_muted,
        };
    }
};

pub const Tone = enum { ok, bad, warn, quiet };

/// What a status looks like. One place, so the map, the list and the
/// panel cannot drift apart.
pub fn look(s: Status) Look {
    return switch (s) {
        // A healthy thing says nothing: a map where everything is fine
        // should be quiet, or the marks that matter do not stand out.
        // "ok", not "running": most of what is on the map is a volume,
        // an image or a path on disk, and none of those run. A screen
        // reader saying "/etc/coredns/Corefile, bind, running" is
        // saying something untrue.
        .ok => .{ .word = "ok", .glyph = "", .stroke = .thin, .tone = .ok },
        .pending => .{ .word = "starting", .glyph = "~", .stroke = .dashed, .tone = .warn },
        .warning => .{ .word = "warning", .glyph = "!", .stroke = .heavy, .tone = .warn },
        .failed => .{ .word = "failed", .glyph = "x", .stroke = .heavy, .tone = .bad },
        // Stopped on purpose is not a fault, so it is quiet and solid
        // rather than alarming: a map that shouts about every stopped
        // container teaches people to ignore it.
        .stopped => .{ .word = "stopped", .glyph = "=", .stroke = .thin, .tone = .quiet },
        .missing => .{ .word = "missing", .glyph = "?", .stroke = .dashed, .tone = .bad },
        .unknown => .{ .word = "unknown", .glyph = "?", .stroke = .faint, .tone = .quiet },
    };
}

/// A one-line summary of a group's health, for its collapsed form.
///
/// Worst first, because the reason somebody looks at a collapsed
/// project is to find out whether anything in it is wrong.
///
/// "running" is right here where it would be wrong on a single node:
/// only containers carry a group, so everything being counted is a
/// thing that either runs or does not.
pub fn summary(buf: []u8, counts: Counts) []const u8 {
    if (counts.total == 0) return "empty";
    if (counts.bad > 0) {
        return std.fmt.bufPrint(buf, "{d} of {d} not running", .{ counts.bad, counts.total }) catch "not running";
    }
    return std.fmt.bufPrint(buf, "{d} running", .{counts.total}) catch "running";
}

pub const Counts = struct { total: usize = 0, bad: usize = 0 };

/// The worst status of a set, for a collapsed group's own look.
pub fn worst(a: Status, b: Status) Status {
    return if (rank(b) > rank(a)) b else a;
}

/// How bad a status is, 0 being fine. The table sorts by this.
pub fn rank(s: Status) u8 {
    return switch (s) {
        .ok => 0,
        .stopped => 1,
        .unknown => 2,
        .pending => 3,
        .warning => 4,
        .missing => 5,
        .failed => 6,
    };
}
