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
    /// False when the query is empty: then everything matches and the
    /// views draw normally.
    filtering: bool = false,

    pub fn deinit(m: *Mask, gpa: std.mem.Allocator) void {
        m.bits.deinit(gpa);
        m.* = .{};
    }

    /// Whether node `i` is to be shown normally. Always true when
    /// nothing is being filtered.
    pub fn holds(m: *const Mask, i: usize) bool {
        if (!m.filtering) return true;
        if (i >= m.bits.bit_length) return false;
        return m.bits.isSet(i);
    }

    pub fn current(m: *const Mask, g: *const Graph, q: *const Query) bool {
        return m.seq == g.seq and std.mem.eql(u8, m.query[0..m.query_len], q.text());
    }
};

/// Works out what matches.
///
/// One pass over the nodes, plus one pass over the edges first to learn
/// each container's image and ports. Asking the graph per node per term
/// would be the obvious way and is quadratic in the edges.
pub fn apply(gpa: std.mem.Allocator, g: *const Graph, q: *const Query) !Mask {
    var m: Mask = .{ .seq = g.seq, .filtering = !q.empty() };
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

    for (g.nodes.items, 0..) |node, i| {
        if (node.id.len == 0) continue;
        m.total += 1;
        if (!m.filtering) continue;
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
    if (m.shown == 0) {
        return std.fmt.bufPrint(buf, "Filter \"{s}\" matches nothing. All {d} nodes are faded.", .{ q.text(), m.total }) catch "Filter matches nothing.";
    }
    return std.fmt.bufPrint(buf, "Filter \"{s}\": {d} of {d} nodes shown, the rest faded.", .{ q.text(), m.shown, m.total }) catch "Filter on.";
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
