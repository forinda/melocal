// SPDX-License-Identifier: MIT

//! Narrowing the map and the table to what somebody is looking for (#28).
//!
//! One query, parsed once, answered against the graph. Both views read
//! the same answer, so the map and the table can never disagree about
//! what matches — which they would within a week if each did its own
//! matching.
//!
//! The query is words separated by spaces, combined with AND:
//!
//! ```text
//! postgres                 name, kind or project contains it
//! kind:container           what it is
//! status:failed            what state it is in
//! project:shop             the Compose project or namespace
//! label:com.example.team   a label key, or key=value
//! image:postgres:16        the image a container runs, or an image node
//! port:8080                a published port, or a port node
//! ```
//!
//! `type:` is accepted for `kind:`, because half the people who type
//! one mean the other and refusing them is not a lesson worth teaching.
//!
//! ## Why a mask and not a filtered list
//!
//! A non-match fades rather than vanishes, and the layout does not
//! move. That is the whole point: a map that re-laid itself on every
//! keystroke would lose the reader's place exactly when they are
//! hunting for something. So the answer is one bit per node against
//! the graph's own indices, and the layout never hears about it.

const std = @import("std");

const Graph = @import("../../graph/Graph.zig");
const model = @import("../../graph/model.zig");
const status_look = @import("status.zig");

/// The longest query that is kept. Past this it is a paste, not a
/// search, and the tail is dropped rather than grown into.
pub const max_query = 200;

pub const Field = enum {
    any,
    kind,
    status,
    project,
    label,
    image,
    port,

    fn of(prefix: []const u8) ?Field {
        if (eqIgnoringCase(prefix, "kind") or eqIgnoringCase(prefix, "type")) return .kind;
        if (eqIgnoringCase(prefix, "status")) return .status;
        if (eqIgnoringCase(prefix, "project") or eqIgnoringCase(prefix, "group")) return .project;
        if (eqIgnoringCase(prefix, "label")) return .label;
        if (eqIgnoringCase(prefix, "image")) return .image;
        if (eqIgnoringCase(prefix, "port")) return .port;
        return null;
    }
};

/// A term points into the query's own buffer by offset, not by slice.
///
/// A `Query` is passed around by value, and a slice into its `buf`
/// would go on pointing at wherever that copy used to be. Offsets
/// survive the copy; slices do not, and the version that did use them
/// matched nothing at all while looking perfectly reasonable.
pub const Term = struct {
    field: Field,
    start: u16,
    len: u16,
};

/// At most this many terms are read. Somebody typing more than this is
/// not narrowing anything.
pub const max_terms = 12;

pub const Query = struct {
    terms: [max_terms]Term = undefined,
    count: usize = 0,
    /// The text the terms point into, so a query outlives the buffer
    /// it was typed in.
    buf: [max_query]u8 = undefined,
    len: usize = 0,

    pub fn empty(q: *const Query) bool {
        return q.count == 0;
    }

    pub fn text(q: *const Query) []const u8 {
        return q.buf[0..q.len];
    }

    /// What a term is looking for.
    pub fn of(q: *const Query, term: Term) []const u8 {
        return q.buf[term.start..][0..term.len];
    }
};

/// Reads a query. Never fails: anything unparseable is a name to look
/// for, because a search box that rejects what somebody typed is worse
/// than one that looks for it literally.
pub fn parse(input: []const u8) Query {
    var q: Query = .{};
    q.len = @min(input.len, max_query);
    @memcpy(q.buf[0..q.len], input[0..q.len]);

    var it = std.mem.tokenizeAny(u8, q.buf[0..q.len], " \t");
    while (it.next()) |word| {
        if (q.count == max_terms) break;
        const from: u16 = @intCast(@intFromPtr(word.ptr) - @intFromPtr(&q.buf));
        if (std.mem.indexOfScalar(u8, word, ':')) |at| {
            // "postgres:16" is an image tag, not a field: only a known
            // prefix makes a field, and everything else is a name.
            if (Field.of(word[0..at])) |f| {
                if (word.len == at + 1) continue;
                q.terms[q.count] = .{
                    .field = f,
                    .start = from + @as(u16, @intCast(at)) + 1,
                    .len = @intCast(word.len - at - 1),
                };
                q.count += 1;
                continue;
            }
        }
        q.terms[q.count] = .{ .field = .any, .start = from, .len = @intCast(word.len) };
        q.count += 1;
    }
    return q;
}

/// Which nodes match. One bit per slot in `g.nodes`, so the map and the
/// table can both ask about a node by its own index.
pub const Mask = struct {
    bits: std.DynamicBitSetUnmanaged = .{},
    /// What this was computed for, so it is not computed again.
    seq: u64 = 0,
    query: [max_query]u8 = undefined,
    query_len: usize = 0,
    /// How many live nodes match, and how many there are.
    shown: usize = 0,
    total: usize = 0,
    /// False when nothing narrows the view: then everything matches
    /// and both views draw normally.
    filtering: bool = false,
    /// Whether the "problems only" view is on, which narrows further
    /// than the text does.
    problems_only: bool = false,

    pub fn deinit(m: *Mask, gpa: std.mem.Allocator) void {
        m.bits.deinit(gpa);
        m.* = .{};
    }

    /// A copy with a bit set of its own, so one can be narrowed while
    /// the other stays as the filter left it.
    pub fn clone(m: *const Mask, gpa: std.mem.Allocator) !Mask {
        var out = m.*;
        out.bits = try m.bits.clone(gpa);
        return out;
    }

    /// Whether node `i` is to be shown normally. Always true when
    /// nothing is being filtered.
    pub fn holds(m: *const Mask, i: usize) bool {
        if (!m.filtering) return true;
        if (i >= m.bits.bit_length) return false;
        return m.bits.isSet(i);
    }

    pub fn current(m: *const Mask, g: *const Graph, q: *const Query, problems_only: bool) bool {
        return m.seq == g.seq and
            m.problems_only == problems_only and
            std.mem.eql(u8, m.query[0..m.query_len], q.text());
    }
};

/// Works out what matches.
///
/// One pass over the nodes, plus one pass over the edges first to learn
/// each container's image and ports. Asking the graph per node per term
/// would be the obvious way and is quadratic in the edges.
/// A set of layout keys kept whatever the filter says.
pub const Pinned = std.StringHashMapUnmanaged(void);

pub fn apply(
    gpa: std.mem.Allocator,
    g: *const Graph,
    q: *const Query,
    problems_only: bool,
    pinned: ?*const Pinned,
) !Mask {
    var m: Mask = .{
        .seq = g.seq,
        .filtering = !q.empty() or problems_only,
        .problems_only = problems_only,
    };
    m.query_len = @min(q.text().len, max_query);
    @memcpy(m.query[0..m.query_len], q.text()[0..m.query_len]);
    errdefer m.bits.deinit(gpa);
    m.bits = try .initEmpty(gpa, g.nodes.items.len);

    // What each container runs and exposes, from the edges, so
    // `image:` and `port:` can be answered about the container and not
    // only about the image or port node itself.
    var linked: std.AutoHashMapUnmanaged(u32, Linked) = .empty;
    defer linked.deinit(gpa);
    if (hasFieldTerm(q, .image) or hasFieldTerm(q, .port)) {
        for (g.edges.items) |edge| {
            const from = g.by_id.get(edge.from) orelse continue;
            const to = g.by_id.get(edge.to) orelse continue;
            switch (edge.kind) {
                .uses => try note(gpa, &linked, @intCast(from), .{ .image = g.nodes.items[to].name }),
                .exposes => {
                    // A port node exposes a container, so the port's
                    // name belongs to the node at the other end.
                    try note(gpa, &linked, @intCast(to), .{ .port = g.nodes.items[from].name });
                    try note(gpa, &linked, @intCast(from), .{ .port = g.nodes.items[from].name });
                },
                else => {},
            }
        }
    }

    // "Problems only" keeps every node that is not ok and everything
    // directly linked to one, so a broken container arrives with the
    // volume it cannot find attached. One hop, not the whole
    // component: two hops out from a busy image is most of the
    // machine, which is the view this is meant to replace.
    var kept: std.DynamicBitSetUnmanaged = .{};
    defer kept.deinit(gpa);
    if (problems_only) {
        kept = try .initEmpty(gpa, g.nodes.items.len);
        for (g.nodes.items, 0..) |node, i| {
            if (node.id.len == 0) continue;
            if (node.status.isBad()) kept.set(i);
        }
        for (g.edges.items) |edge| {
            const a = g.by_id.get(edge.from) orelse continue;
            const b = g.by_id.get(edge.to) orelse continue;
            if (g.nodes.items[a].status.isBad()) kept.set(b);
            if (g.nodes.items[b].status.isBad()) kept.set(a);
        }
    }

    for (g.nodes.items, 0..) |node, i| {
        if (node.id.len == 0) continue;
        m.total += 1;
        if (!m.filtering) continue;
        // A pin beats the filter. That is what pinning is for: the
        // one container somebody is watching stays on screen while
        // they narrow everything else away from around it.
        if (pinned) |set| {
            if (set.contains(node.layout_key)) {
                m.bits.set(i);
                m.shown += 1;
                continue;
            }
        }
        if (problems_only and !kept.isSet(i)) continue;
        if (matches(node, linked.get(@intCast(i)), q)) {
            m.bits.set(i);
            m.shown += 1;
        }
    }
    if (!m.filtering) m.shown = m.total;
    return m;
}

const Linked = struct {
    image: ?[]const u8 = null,
    port: ?[]const u8 = null,
};

fn note(gpa: std.mem.Allocator, into: *std.AutoHashMapUnmanaged(u32, Linked), node: u32, add: Linked) !void {
    const e = try into.getOrPutValue(gpa, node, .{});
    if (add.image) |x| e.value_ptr.image = x;
    // Only the first port is remembered, which is enough to match on:
    // a container with twenty published ports is matched by any of
    // them through the port nodes themselves.
    if (add.port) |x| if (e.value_ptr.port == null) {
        e.value_ptr.port = x;
    };
}

fn hasFieldTerm(q: *const Query, f: Field) bool {
    for (q.terms[0..q.count]) |t| if (t.field == f) return true;
    return false;
}

/// Every term has to hold: terms narrow, they do not widen. Somebody
/// typing two words means both, which is what every search box they
/// have ever used does.
pub fn matches(node: model.Node, linked: ?Linked, q: *const Query) bool {
    for (q.terms[0..q.count]) |term| {
        if (!matchesTerm(node, linked, q.of(term), term.field)) return false;
    }
    return true;
}

fn matchesTerm(node: model.Node, linked: ?Linked, text: []const u8, field: Field) bool {
    return switch (field) {
        .any => containsIgnoringCase(node.name, text) or
            containsIgnoringCase(node.kind, text) or
            containsIgnoringCase(node.group orelse "", text) or
            containsIgnoringCase(status_look.look(node.status).word, text),
        .kind => containsIgnoringCase(node.kind, text),
        .status => containsIgnoringCase(status_look.look(node.status).word, text),
        .project => containsIgnoringCase(node.group orelse "", text),
        .label => matchesLabel(node, text),
        .image => containsIgnoringCase(imageOf(node, linked), text),
        .port => containsIgnoringCase(portOf(node, linked), text),
    };
}

/// An image node matches by its own name; a container by what it runs.
fn imageOf(node: model.Node, linked: ?Linked) []const u8 {
    if (std.mem.eql(u8, node.kind, "image")) return node.name;
    return (linked orelse return "").image orelse "";
}

fn portOf(node: model.Node, linked: ?Linked) []const u8 {
    if (std.mem.eql(u8, node.kind, "port")) return node.name;
    return (linked orelse return "").port orelse "";
}

/// `label:key` matches a key; `label:key=value` matches both.
fn matchesLabel(node: model.Node, text: []const u8) bool {
    const labels = node.labels orelse return false;
    const at = std.mem.indexOfScalar(u8, text, '=');
    var it = labels.map.iterator();
    while (it.next()) |pair| {
        if (at) |cut| {
            if (!containsIgnoringCase(pair.key_ptr.*, text[0..cut])) continue;
            if (containsIgnoringCase(pair.value_ptr.*, text[cut + 1 ..])) return true;
        } else if (containsIgnoringCase(pair.key_ptr.*, text)) return true;
    }
    return false;
}

/// What the filter is doing, in a sentence.
///
/// Said out loud rather than shown only by fading, because fading is
/// invisible to a screen reader and a reader who cannot see the map
/// would otherwise have no way of knowing anything was hidden.
pub fn describe(buf: []u8, m: *const Mask, q: *const Query) []const u8 {
    if (!m.filtering) {
        return std.fmt.bufPrint(buf, "No filter. {d} nodes.", .{m.total}) catch "No filter.";
    }
    if (m.problems_only and q.empty()) {
        if (m.shown == 0) {
            return std.fmt.bufPrint(buf, "Problems only: nothing is wrong. All {d} nodes are hidden.", .{m.total}) catch "Nothing is wrong.";
        }
        return std.fmt.bufPrint(buf, "Problems only: {d} of {d} nodes shown, the rest hidden.", .{ m.shown, m.total }) catch "Problems only.";
    }
    if (m.problems_only) {
        return std.fmt.bufPrint(buf, "Problems only, filter \"{s}\": {d} of {d} nodes shown, the rest hidden.", .{ q.text(), m.shown, m.total }) catch "Problems only.";
    }
    if (m.shown == 0) {
        return std.fmt.bufPrint(buf, "Filter \"{s}\" matches nothing. All {d} nodes are hidden.", .{ q.text(), m.total }) catch "Filter matches nothing.";
    }
    return std.fmt.bufPrint(buf, "Filter \"{s}\": {d} of {d} nodes shown, the rest hidden.", .{ q.text(), m.shown, m.total }) catch "Filter on.";
}

fn eqIgnoringCase(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

fn containsIgnoringCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

// ---------------------------------------------------------------------
// The pickers (#28, asked for after the typed box).
//
// A typed query is fast once you know it exists, and invisible until
// then. The pickers are the same filter with its choices shown: each
// one writes a term into the query text, so there is one filter engine
// and the box and the pickers cannot disagree. Typing `kind:volume`
// moves the Kind picker, and moving the Kind picker types it.

/// The statuses offered, in the order they are shown. Index 0 is
/// "any", which is why these are one longer than `Status`.
pub const status_choices: []const []const u8 = &.{
    "Any status", "ok", "failed", "missing", "warning", "stopped", "pending", "unknown",
};

/// The terms of a query that are not of `field`, written back out.
///
/// This is how a picker replaces its own term without touching the
/// rest of what somebody typed.
pub fn without(buf: []u8, q: *const Query, field: Field) []const u8 {
    var w: usize = 0;
    for (q.terms[0..q.count]) |term| {
        if (term.field == field) continue;
        const text = q.of(term);
        const prefix = prefixOf(term.field);
        const need = prefix.len + text.len + @as(usize, if (w == 0) 0 else 1);
        if (w + need > buf.len) break;
        if (w != 0) {
            buf[w] = ' ';
            w += 1;
        }
        @memcpy(buf[w..][0..prefix.len], prefix);
        w += prefix.len;
        @memcpy(buf[w..][0..text.len], text);
        w += text.len;
    }
    return buf[0..w];
}

fn prefixOf(f: Field) []const u8 {
    return switch (f) {
        .any => "",
        .kind => "kind:",
        .status => "status:",
        .project => "project:",
        .label => "label:",
        .image => "image:",
        .port => "port:",
    };
}

/// The query with `field` set to `value`, or with it removed when
/// `value` is empty.
pub fn with(buf: []u8, q: *const Query, field: Field, value: []const u8) []const u8 {
    var rest_buf: [max_query]u8 = undefined;
    const rest = without(&rest_buf, q, field);
    if (value.len == 0) {
        const keep = @min(rest.len, buf.len);
        @memcpy(buf[0..keep], rest[0..keep]);
        return buf[0..keep];
    }
    const prefix = prefixOf(field);
    // Never `catch rest`: `rest` points into `rest_buf`, which is
    // this function's own stack, so returning it hands the caller a
    // slice of a frame that no longer exists. On overflow the
    // remainder is copied into the caller's buffer instead, which
    // drops the new term and keeps what was already there.
    return std.fmt.bufPrint(buf, "{s}{s}{s}{s}", .{
        rest,
        if (rest.len == 0) "" else " ",
        prefix,
        value,
    }) catch {
        const keep = @min(rest.len, buf.len);
        @memcpy(buf[0..keep], rest[0..keep]);
        return buf[0..keep];
    };
}

/// What `field` is currently set to in a query, or "" for nothing.
///
/// The first one wins. Two terms on one field is a contradiction that
/// matches nothing, and the picker shows the first rather than
/// pretending to know which was meant.
pub fn valueOf(q: *const Query, field: Field) []const u8 {
    for (q.terms[0..q.count]) |term| {
        if (term.field == field) return q.of(term);
    }
    return "";
}

/// Which choice a picker should be showing, by matching the query
/// against the list it offers. 0 when nothing matches, which is the
/// "any" entry.
pub fn choiceOf(q: *const Query, field: Field, offered: []const []const u8) usize {
    const value = valueOf(q, field);
    if (value.len == 0) return 0;
    for (offered[1..], 1..) |choice, i| {
        if (std.ascii.eqlIgnoreCase(choice, value)) return i;
    }
    return 0;
}

/// The kinds and projects actually on this machine, for the pickers to
/// offer.
///
/// Built from the graph rather than hard-coded: "volume" and
/// "container" are always there, but a machine with no Compose project
/// should not be offered one, and the kinds grow when Kubernetes
/// lands.
pub const Choices = struct {
    kinds: std.ArrayList([]const u8) = .empty,
    projects: std.ArrayList([]const u8) = .empty,
    seq: u64 = 0,
    ready: bool = false,

    pub fn deinit(c: *Choices, gpa: std.mem.Allocator) void {
        // Owned, not borrowed: see `choices`.
        for (c.kinds.items[@min(1, c.kinds.items.len)..]) |it| gpa.free(it);
        for (c.projects.items[@min(1, c.projects.items.len)..]) |it| gpa.free(it);
        c.kinds.deinit(gpa);
        c.projects.deinit(gpa);
        c.* = .{};
    }

    pub fn current(c: *const Choices, g: *const Graph) bool {
        return c.ready and c.seq == g.seq;
    }
};

/// Gathers the kinds and projects on a machine, each once, sorted.
///
/// The strings are **copied**, not borrowed. A node's `kind` lives in
/// its snapshot's arena, and a relist frees that arena whole; these
/// are read on the frame after one, before the new snapshot's choices
/// have been gathered, so borrowing them is a use-after-free waiting
/// for a container to restart at the wrong moment. There are a dozen
/// of them and they are short.
///
/// The first entry of each list is the "any" label, which is static
/// and is not freed.
pub fn choices(gpa: std.mem.Allocator, g: *const Graph) !Choices {
    var c: Choices = .{ .seq = g.seq, .ready = true };
    errdefer c.deinit(gpa);
    try c.kinds.append(gpa, "Any kind");
    try c.projects.append(gpa, "Any project");

    var kinds: std.StringHashMapUnmanaged(void) = .empty;
    defer kinds.deinit(gpa);
    var projects: std.StringHashMapUnmanaged(void) = .empty;
    defer projects.deinit(gpa);

    for (g.nodes.items) |node| {
        if (node.id.len == 0) continue;
        if (!kinds.contains(node.kind)) {
            try kinds.put(gpa, node.kind, {});
            try c.kinds.append(gpa, try gpa.dupe(u8, node.kind));
        }
        const group = node.group orelse continue;
        if (!projects.contains(group)) {
            try projects.put(gpa, group, {});
            try c.projects.append(gpa, try gpa.dupe(u8, group));
        }
    }

    // Sorted, because a picker whose entries move when a container
    // starts is one nobody can learn the shape of. The "any" entry
    // stays first.
    std.mem.sort([]const u8, c.kinds.items[1..], {}, lessAlphabetically);
    std.mem.sort([]const u8, c.projects.items[1..], {}, lessAlphabetically);
    return c;
}

fn lessAlphabetically(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

// ---------------------------------------------------------------------
// Focus: one thing and what is around it.

/// The most hops a focus reaches.
pub const max_hops = 3;

/// Everything within `hops` links of `origin`, the origin included.
///
/// A map of a whole machine answers "what is here"; nobody asks that
/// twice. The question people actually have is about one thing: what
/// it needs, what needs it, what breaks if it goes. That is a handful
/// of nodes, and a handful of nodes is something a reader can hold.
///
/// Undirected, because "what is around this" does not care which way
/// an arrow points. Direction is what the trace is for.
pub fn near(
    gpa: std.mem.Allocator,
    g: *const Graph,
    origin: usize,
    hops: usize,
) !std.DynamicBitSetUnmanaged {
    const n = g.nodes.items.len;
    var seen = try std.DynamicBitSetUnmanaged.initEmpty(gpa, n);
    errdefer seen.deinit(gpa);
    if (origin >= n or g.nodes.items[origin].id.len == 0) return seen;
    seen.set(origin);
    if (hops == 0) return seen;

    // One pass over the edges into adjacency, because walking the
    // whole edge list once per hop is quadratic and this runs every
    // time somebody moves the selection.
    var both: std.AutoHashMapUnmanaged(u32, std.ArrayList(u32)) = .empty;
    defer {
        var it = both.valueIterator();
        while (it.next()) |list| list.deinit(gpa);
        both.deinit(gpa);
    }
    for (g.edges.items) |edge| {
        const a = g.by_id.get(edge.from) orelse continue;
        const b = g.by_id.get(edge.to) orelse continue;
        try join(gpa, &both, @intCast(a), @intCast(b));
        try join(gpa, &both, @intCast(b), @intCast(a));
    }

    var front: std.ArrayList(u32) = .empty;
    defer front.deinit(gpa);
    var next: std.ArrayList(u32) = .empty;
    defer next.deinit(gpa);
    try front.append(gpa, @intCast(origin));

    var left = @min(hops, max_hops);
    while (left > 0 and front.items.len > 0) : (left -= 1) {
        next.clearRetainingCapacity();
        for (front.items) |at| {
            const list = both.get(at) orelse continue;
            for (list.items) |to| {
                if (seen.isSet(to)) continue;
                seen.set(to);
                try next.append(gpa, to);
            }
        }
        std.mem.swap(std.ArrayList(u32), &front, &next);
    }
    return seen;
}

fn join(
    gpa: std.mem.Allocator,
    map: *std.AutoHashMapUnmanaged(u32, std.ArrayList(u32)),
    a: u32,
    b: u32,
) !void {
    const slot = try map.getOrPut(gpa, a);
    if (!slot.found_existing) slot.value_ptr.* = .empty;
    try slot.value_ptr.append(gpa, b);
}
