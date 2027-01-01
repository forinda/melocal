// SPDX-License-Identifier: MIT

//! Links guessed from environment variables (#19).
//!
//! The link that makes the map worth looking at: a web container needs a
//! database, and neither engine says so anywhere. It is inferred from
//! `DATABASE_URL` naming the database's hostname.
//!
//! A wrong line drawn with confidence is worse than no line, so every
//! link from here is `.inferred`, names the variable it came from, and
//! can be dismissed.
//!
//! ## What is never read
//!
//! A variable whose **name** says it holds a secret is not parsed at all.
//! Not parsed and then discarded: never read. `screened` decides from the
//! name alone, before the value is touched, because the only way to be
//! sure a password never reaches a window or an issue is to never look
//! at it.
//!
//! Screening is deliberately generous. A name like `MONKEY_URL` is
//! skipped over the `KEY` in it, and the cost is one missing guess on a
//! map that still draws every declared link. Reading a value that turns
//! out to be a credential costs a leak.
//!
//! Even for a name that passes, only the host is taken. `host` drops the
//! userinfo of a URL — which is exactly where a password sits — before it
//! looks at anything else, and the value itself is never stored, logged
//! or put in `evidence`.
//!
//! ## Why the matching is dull
//!
//! An exact match of a hostname against a name the other container
//! actually answers to, and nothing else. No fuzzy matching, no stemming,
//! no guessing at intent: `db` matches a container named `db`, and
//! `mydbhost` matches nothing.
//!
//! The two must also share a network, because that is the condition under
//! which Docker's DNS would resolve the name at all. On a machine with
//! forty containers in a dozen projects, half of them with a service
//! called `db`, this is the difference between a map and a cobweb.

const std = @import("std");

/// Whether a variable's name says it may hold a secret, in which case its
/// value is never read.
///
/// Matched on the name only, and on substrings, so it catches
/// `DB_PASSWORD`, `STRIPE_SECRET_KEY` and `jwt_token` alike.
pub fn screened(name: []const u8) bool {
    const marks = [_][]const u8{
        "secret",   "password", "passwd",  "token",
        "key",      "auth",     "cred",    "private",
        "cert",     "salt",     "sign",    "hash",
        "session",  "cookie",   "license", "pin",
        "otp",      "seed",     "nonce",   "bearer",
        "apikey",   "access",   "refresh", "encrypt",
        "decrypt",  "cipher",   "jwt",     "oauth",
        "password", "pwd",      "pass",
    };

    var lower: [max_name]u8 = undefined;
    if (name.len > lower.len) return true; // Too long to judge: skip it.
    for (name, 0..) |c, i| lower[i] = std.ascii.toLower(c);
    const haystack = lower[0..name.len];

    for (marks) |mark| {
        if (std.mem.indexOf(u8, haystack, mark) != null) return true;
    }
    return false;
}

pub const max_name = 256;

/// The hostname a value names, or null.
///
/// Handles what a connection string actually looks like: a scheme, a
/// userinfo with a password in it, a port, a path, a query. The userinfo
/// is dropped first and never examined.
///
///     postgres://user:pw@db:5432/shop  -> db
///     http://cache/healthz             -> cache
///     db:5432                          -> db
///     redis                            -> redis
pub fn host(value: []const u8) ?[]const u8 {
    if (value.len == 0 or value.len > max_value) return null;

    var rest = value;

    // The scheme, if there is one. Everything before "://" goes.
    if (std.mem.indexOf(u8, rest, "://")) |at| rest = rest[at + 3 ..];

    // The userinfo, if there is one: `user:password@`. Taken from the
    // last `@`, because a password may itself contain one, and dropped
    // without being looked at.
    if (std.mem.lastIndexOfScalar(u8, rest, '@')) |at| rest = rest[at + 1 ..];

    // Whatever follows the authority.
    for ([_]u8{ '/', '?', '#' }) |mark| {
        if (std.mem.indexOfScalar(u8, rest, mark)) |at| rest = rest[0..at];
    }

    // An IPv6 literal, which melocal does not treat as a name.
    if (rest.len > 0 and rest[0] == '[') return null;

    // The port.
    if (std.mem.lastIndexOfScalar(u8, rest, ':')) |at| rest = rest[0..at];

    if (rest.len == 0 or rest.len > max_host) return null;
    if (!isHostname(rest)) return null;
    return rest;
}

pub const max_value = 4 << 10;
const max_host = 253;

/// Whether this could be a hostname at all: letters, digits, dashes,
/// dots and underscores, and not an address.
///
/// An address is left out because an inferred link to 127.0.0.1 or to a
/// container's own IP would be a guess about a number, and the numbers
/// change on every restart.
fn isHostname(text: []const u8) bool {
    var all_digits_and_dots = true;
    for (text) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '.' and c != '_') return false;
        if (!std.ascii.isDigit(c) and c != '.') all_digits_and_dots = false;
    }
    if (all_digits_and_dots) return false;
    if (text[0] == '-' or text[text.len - 1] == '-') return false;
    return true;
}

/// One variable, split but not judged.
pub const Variable = struct {
    name: []const u8,
    value: []const u8,

    /// Splits Docker's `NAME=value`. A line with no `=` is a name with an
    /// empty value, which is what Docker means by it.
    pub fn parse(line: []const u8) Variable {
        const at = std.mem.indexOfScalar(u8, line, '=') orelse return .{ .name = line, .value = "" };
        return .{ .name = line[0..at], .value = line[at + 1 ..] };
    }
};

/// The hostname a variable points at, or null if there is none or the
/// variable is screened.
///
/// This is the only door to a value: a screened name returns before
/// `host` is called, so the value is never parsed.
pub fn target(line: []const u8) ?struct { name: []const u8, host: []const u8 } {
    const v: Variable = .parse(line);
    if (v.name.len == 0) return null;
    if (screened(v.name)) return null;
    const h = host(v.value) orelse return null;
    return .{ .name = v.name, .host = h };
}

// ---------------------------------------------------------------------
// Turning a match into a link.

const Graph = @import("Graph.zig");
const dockermodel = @import("../docker/model.zig");

/// Decides whether a guess has been dismissed. `key` is what
/// `dismissalKey` writes.
pub const Dismissed = struct {
    context: *const anyopaque,
    holds: *const fn (*const anyopaque, key: []const u8) bool,

    pub fn has(d: Dismissed, key: []const u8) bool {
        return d.holds(d.context, key);
    }

    /// Nothing dismissed.
    pub const none: Dismissed = .{
        .context = undefined,
        .holds = struct {
            fn no(_: *const anyopaque, _: []const u8) bool {
                return false;
            }
        }.no,
    };
};

/// What a dismissal is remembered by.
///
/// Built from the two ends' layout keys rather than their ids, so
/// dismissing a guess about a service keeps it dismissed after the
/// container is replaced. An id would forget on the next deploy, which is
/// the same as not remembering at all.
pub fn dismissalKey(arena: std.mem.Allocator, from_layout_key: []const u8, to_layout_key: []const u8, variable: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, key_format, .{ from_layout_key, to_layout_key, variable });
}

/// The same key, into a caller's buffer, for the window — which has one
/// to hand and no arena.
///
/// Both go through `key_format`: two copies of it would drift, and a
/// dismissal whose key no longer matches is a dismissal that silently
/// stopped working.
pub fn writeDismissalKey(buf: []u8, from_layout_key: []const u8, to_layout_key: []const u8, variable: []const u8) ![]const u8 {
    var writer = std.Io.Writer.fixed(buf);
    try writer.print(key_format, .{ from_layout_key, to_layout_key, variable });
    return writer.buffered();
}

const key_format = "{s}|{s}|{s}";

/// The variable named in an inferred link's evidence, which `link` writes
/// as `env NAME names host`.
///
/// Here rather than in the window, beside the code that writes it.
pub fn variableOf(evidence: []const u8) []const u8 {
    const prefix = "env ";
    if (!std.mem.startsWith(u8, evidence, prefix)) return evidence;
    const rest = evidence[prefix.len..];
    const at = std.mem.indexOf(u8, rest, " names ") orelse return rest;
    return rest[0..at];
}

/// Adds a dashed link for every environment variable naming a container
/// that could actually answer to it.
///
/// `inspects` must line up with containers already in `g`. Anything that
/// does not resolve is simply not drawn: a guess with nothing to point at
/// is not a link.
pub fn link(
    g: *Graph,
    arena: std.mem.Allocator,
    inspects: []const dockermodel.Inspect,
    dismissed: Dismissed,
) !void {
    // What each container answers to, and on which networks. Built once:
    // every variable is then one lookup.
    var answers: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(usize)) = .empty;

    for (inspects, 0..) |it, i| {
        var named = namesOf(it);
        while (named.next()) |name| {
            const entry = try answers.getOrPut(arena, name);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            // One container may answer to a name twice, as its own name
            // and again as a DNS name; it is still one candidate.
            for (entry.value_ptr.items) |held| {
                if (held == i) break;
            } else try entry.value_ptr.append(arena, i);
        }
    }

    for (inspects, 0..) |from, i| {
        const env = from.Config.Env orelse continue;
        const from_id = try std.fmt.allocPrint(arena, "container:{s}", .{from.Id});
        const from_node = g.byId(from_id) orelse continue;

        for (env) |line| {
            const found = target(line) orelse continue;
            const candidates = answers.get(found.host) orelse continue;

            for (candidates.items) |j| {
                // A container does not call itself, however its own name
                // is written in its environment.
                if (j == i) continue;
                // Docker's resolver only answers across a shared network,
                // so without one the name would not resolve and the line
                // would be a lie.
                if (!shareNetwork(from, inspects[j])) continue;

                const to_id = try std.fmt.allocPrint(arena, "container:{s}", .{inspects[j].Id});
                const to_node = g.byId(to_id) orelse continue;

                const key = try dismissalKey(arena, from_node.layout_key, to_node.layout_key, found.name);
                if (dismissed.has(key)) continue;

                // The variable's name, never its value. The value may be
                // a connection string with a password in it, and this
                // text is shown in the window and copied into issues.
                g.link(.{
                    .from = from_id,
                    .to = to_id,
                    .kind = .calls,
                    .confidence = .inferred,
                    .evidence = try std.fmt.allocPrint(arena, "env {s} names {s}", .{ found.name, found.host }),
                }) catch |err| switch (err) {
                    error.NoSuchNode => continue,
                    else => return err,
                };
            }
        }
    }
}

/// Walks every name Docker would answer for: the container's own name,
/// its hostname, and per network its DNS names and aliases.
///
/// An iterator rather than a slice, because the names belong to the
/// inspect reply and there is nowhere sensible to put a copy of them.
pub const Names = struct {
    it: dockermodel.Inspect,
    stage: enum { own, hostname, networks, done } = .own,
    nets: ?std.array_hash_map.String(dockermodel.Endpoint).Iterator = null,
    list: []const []const u8 = &.{},
    at: usize = 0,
    /// Within one network: DNS names first, then aliases.
    aliases_next: bool = false,
    current: ?dockermodel.Endpoint = null,

    pub fn next(n: *Names) ?[]const u8 {
        while (true) switch (n.stage) {
            .own => {
                n.stage = .hostname;
                const own = n.it.name();
                if (own.len > 0) return own;
            },
            .hostname => {
                n.stage = .networks;
                if (n.it.Config.Hostname.len > 0) return n.it.Config.Hostname;
            },
            .networks => {
                if (n.at < n.list.len) {
                    defer n.at += 1;
                    if (n.list[n.at].len > 0) return n.list[n.at];
                    continue;
                }
                // The aliases of the network just finished.
                if (n.current) |endpoint| if (!n.aliases_next) {
                    n.aliases_next = true;
                    n.list = endpoint.Aliases orelse &.{};
                    n.at = 0;
                    continue;
                };
                // On to the next network.
                if (n.nets == null) {
                    const settings = n.it.NetworkSettings orelse {
                        n.stage = .done;
                        continue;
                    };
                    const networks = settings.Networks orelse {
                        n.stage = .done;
                        continue;
                    };
                    n.nets = networks.map.iterator();
                }
                const entry = n.nets.?.next() orelse {
                    n.stage = .done;
                    continue;
                };
                n.current = entry.value_ptr.*;
                n.aliases_next = false;
                n.list = entry.value_ptr.DNSNames orelse &.{};
                n.at = 0;
            },
            .done => return null,
        };
    }
};

pub fn namesOf(it: dockermodel.Inspect) Names {
    return .{ .it = it };
}

/// Whether two containers are on a network together, which is the only
/// condition under which one's name resolves for the other.
fn shareNetwork(a: dockermodel.Inspect, b: dockermodel.Inspect) bool {
    const a_settings = a.NetworkSettings orelse return false;
    const b_settings = b.NetworkSettings orelse return false;
    const a_nets = a_settings.Networks orelse return false;
    const b_nets = b_settings.Networks orelse return false;

    var it = a_nets.map.iterator();
    while (it.next()) |entry| {
        const id = entry.value_ptr.NetworkID;
        if (id.len == 0) continue;
        var other = b_nets.map.iterator();
        while (other.next()) |candidate| {
            if (std.mem.eql(u8, candidate.value_ptr.NetworkID, id)) return true;
        }
    }
    return false;
}
