// SPDX-License-Identifier: MIT

//! Tests for `src/graph/infer.zig`.

const std = @import("std");
const melocal = @import("melocal");
const Graph = melocal.graph.Graph;
const dockermodel = melocal.docker.model;
const subject = melocal.graph.infer;

const Variable = subject.Variable;
const host = subject.host;
const screened = subject.screened;
const target = subject.target;

const max_name = subject.max_name;
const max_value = subject.max_value;

const testing = std.testing;

test "a name that says secret is never read" {
    // The obvious ones.
    try testing.expect(screened("PASSWORD"));
    try testing.expect(screened("DB_PASSWORD"));
    try testing.expect(screened("POSTGRES_PASSWORD"));
    try testing.expect(screened("STRIPE_SECRET_KEY"));
    try testing.expect(screened("JWT_TOKEN"));
    try testing.expect(screened("AWS_SECRET_ACCESS_KEY"));
    try testing.expect(screened("API_KEY"));
    try testing.expect(screened("PRIVATE_KEY"));
    try testing.expect(screened("SESSION_COOKIE"));
    try testing.expect(screened("OAUTH_CLIENT_SECRET"));

    // Case does not matter: Compose files are written every way.
    try testing.expect(screened("password"));
    try testing.expect(screened("Db_Passwd"));
    try testing.expect(screened("pwd"));

    // And what is allowed through.
    try testing.expect(!screened("DATABASE_URL"));
    try testing.expect(!screened("REDIS_HOST"));
    try testing.expect(!screened("POSTGRES_HOST"));
    try testing.expect(!screened("AMQP_URL"));
    try testing.expect(!screened("ELASTICSEARCH_URL"));
    try testing.expect(!screened("PATH"));
}

test "screening is generous, and that costs a guess rather than a leak" {
    // `MONKEY_URL` is skipped for the "key" in it. That is the trade made
    // on purpose: the map loses one inferred line, and a value that turned
    // out to be a credential cannot reach the window.
    try testing.expect(screened("MONKEY_URL"));
    try testing.expect(screened("KEYCLOAK_URL"));
    try testing.expect(screened("ACCESS_POINT_URL"));

    // A name too long to judge is skipped rather than read.
    var long: [max_name + 1]u8 = undefined;
    @memset(&long, 'A');
    try testing.expect(screened(&long));
}

test "the host of a connection string, with the password dropped first" {
    try testing.expectEqualStrings("db", host("postgres://user:pw@db:5432/shop").?);
    try testing.expectEqualStrings("cache", host("http://cache/healthz").?);
    try testing.expectEqualStrings("db", host("db:5432").?);
    try testing.expectEqualStrings("redis", host("redis").?);
    try testing.expectEqualStrings("rabbit", host("amqp://guest:guest@rabbit:5672/").?);
    try testing.expectEqualStrings("minio", host("https://minio:9000/bucket?x=1").?);
    try testing.expectEqualStrings("api.internal", host("https://api.internal").?);

    // A password with an @ in it: the last @ ends the userinfo, so the
    // host is still right and the password is still never looked at.
    try testing.expectEqualStrings("db", host("postgres://user:p@ss@db:5432/shop").?);

    // A bare hostname with a trailing slash, and a scheme with no host.
    try testing.expectEqualStrings("web", host("http://web/").?);
}

test "what is not a host" {
    try testing.expect(host("") == null);
    try testing.expect(host("/var/run/docker.sock") == null);
    try testing.expect(host("true") != null); // A word is a possible name.

    // Addresses are not names: a guess about a number that changes on
    // every restart is not worth drawing.
    try testing.expect(host("127.0.0.1") == null);
    try testing.expect(host("10.0.0.5:5432") == null);
    try testing.expect(host("[::1]:6379") == null);

    // Things that cannot be hostnames.
    try testing.expect(host("a value with spaces") == null);
    try testing.expect(host("-leading-dash") == null);
    try testing.expect(host("trailing-dash-") == null);

    // Absurdly long values are not parsed.
    var long: [max_value + 1]u8 = undefined;
    @memset(&long, 'a');
    try testing.expect(host(&long) == null);
}

test "a variable is split but not judged" {
    const v: Variable = .parse("DATABASE_URL=postgres://db:5432/shop");
    try testing.expectEqualStrings("DATABASE_URL", v.name);
    try testing.expectEqualStrings("postgres://db:5432/shop", v.value);

    // A value with an = in it keeps it: only the first splits.
    const q: Variable = .parse("QUERY=a=b");
    try testing.expectEqualStrings("QUERY", q.name);
    try testing.expectEqualStrings("a=b", q.value);

    // Docker writes a variable with no value as the bare name.
    const bare: Variable = .parse("DEBUG");
    try testing.expectEqualStrings("DEBUG", bare.name);
    try testing.expectEqualStrings("", bare.value);
}

test "the only door to a value refuses a screened name" {
    const found = target("DATABASE_URL=postgres://user:pw@db:5432/shop").?;
    try testing.expectEqualStrings("DATABASE_URL", found.name);
    try testing.expectEqualStrings("db", found.host);

    // The value here names a host, and is still never parsed, because the
    // name said not to.
    try testing.expect(target("DB_PASSWORD=postgres://user:pw@db:5432/shop") == null);
    try testing.expect(target("PASSWORD=db") == null);

    // Nothing to point at.
    try testing.expect(target("PATH=/usr/local/bin:/usr/bin") == null);
    try testing.expect(target("DEBUG=true") != null); // "true" is a possible name; the match decides.
    try testing.expect(target("=orphan") == null);
}
