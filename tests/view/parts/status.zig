// SPDX-License-Identifier: MIT

//! Status on the map: never by colour alone, and readable in both
//! themes.

const std = @import("std");
const testing = std.testing;
const zui = @import("zui");
const melocal = @import("melocal");

const subject = melocal.view.status;
const Status = melocal.graph.model.Status;

const every: []const Status = &.{ .ok, .pending, .warning, .failed, .stopped, .missing, .unknown };

test "every status carries itself without colour" {
    // The rule: take the colour away and a status must still be
    // distinguishable. A colour-blind reader and a greyscale screenshot
    // both get exactly this much.
    for (every) |a| {
        const la = subject.look(a);
        try testing.expect(la.word.len > 0);

        for (every) |b| {
            if (a == b) continue;
            const lb = subject.look(b);
            // Two statuses may share a stroke or share a glyph, but not
            // both, or they are the same mark on the map.
            const same_shape = la.stroke == lb.stroke and std.mem.eql(u8, la.glyph, lb.glyph);
            if (same_shape) {
                std.debug.print("\n{t} and {t} are drawn identically once colour is gone\n", .{ a, b });
                return error.ColourIsDoingTheWork;
            }
            // And the words are always different, since that is what a
            // screen reader gets.
            try testing.expect(!std.mem.eql(u8, la.word, lb.word));
        }
    }
}

test "a bad status is never quiet, and a healthy one never shouts" {
    // What somebody scanning a map relies on: the marks that stand out
    // are the ones worth looking at.
    for (every) |s| {
        const l = subject.look(s);
        if (s.isBad()) {
            try testing.expect(l.glyph.len > 0);
            try testing.expect(l.stroke != .thin and l.stroke != .faint);
        }
    }
    // Running is the quiet case: no glyph at all, thinnest line.
    const ok = subject.look(.ok);
    try testing.expectEqualStrings("", ok.glyph);
    try testing.expectEqual(subject.Stroke.thin, ok.stroke);
}

test "status colours clear 3:1 on both themes' surfaces" {
    // WCAG 1.4.11: something that is not text needs 3:1 against what it
    // is drawn on. Checked here rather than by eye, and in both themes,
    // because a colour picked against a dark surface is very often
    // invisible on a light one.
    for ([_]zui.Theme{ .dark, .light }) |theme| {
        for (every) |s| {
            const l = subject.look(s);
            const c = l.color(&theme);
            for ([_]zui.Color{ theme.colors.surface, theme.colors.background }) |on| {
                const ratio = zui.Theme.contrast(c, on);
                if (ratio < 3) {
                    std.debug.print("\n{t} in the {t} theme: {d:.2}:1, needs 3:1\n", .{ s, theme.scheme, ratio });
                    return error.NotEnoughContrast;
                }
            }
        }
    }
}

test "the worst status of a set is the one a group reports" {
    // A group shows its worst, because the reason to look at a
    // collapsed project is to find out whether anything in it is wrong.
    try testing.expectEqual(Status.failed, subject.worst(.ok, .failed));
    try testing.expectEqual(Status.failed, subject.worst(.failed, .ok));
    try testing.expectEqual(Status.failed, subject.worst(.warning, .failed));
    try testing.expectEqual(Status.warning, subject.worst(.stopped, .warning));
    try testing.expectEqual(Status.ok, subject.worst(.ok, .ok));
    // A stopped container is worse than nothing to report, but better
    // than something that went wrong on its own.
    try testing.expectEqual(Status.stopped, subject.worst(.ok, .stopped));
    try testing.expectEqual(Status.failed, subject.worst(.stopped, .failed));
}

test "a group's summary leads with what is wrong" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("4 running", subject.summary(&buf, .{ .total = 4, .bad = 0 }));
    try testing.expectEqualStrings("2 of 5 not running", subject.summary(&buf, .{ .total = 5, .bad = 2 }));
    try testing.expectEqualStrings("empty", subject.summary(&buf, .{ .total = 0, .bad = 0 }));
}

test "a summary too long for its buffer still says something true" {
    // Never a half-written sentence, and never a crash: the buffer is
    // on the frame's stack and the numbers come from the engine.
    var tiny: [4]u8 = undefined;
    const said = subject.summary(&tiny, .{ .total = 123456, .bad = 99999 });
    try testing.expect(said.len > 0);
    try testing.expectEqualStrings("not running", said);
}
