//! Which target a request is for: by path, host, method and headers. Paths are compared as
//! `http.routePath` gives them, without the query; hosts without case and port.

const std = @import("std");
const http = @import("../http/parser.zig");
const Backend = @import("backend.zig").Backend;
const BackendPool = @import("backend.zig").BackendPool;

// =============================================================================
// Route Types
// =============================================================================

pub const RouteTarget = union(enum) {
    /// Proxy to a backend pool
    backend: *BackendPool,
    /// Return static response
    static: StaticResponse,
    /// Redirect to another URL
    redirect: RedirectConfig,
};

pub const StaticResponse = struct {
    status: u16 = 200,
    content_type: []const u8 = "text/plain",
    body: []const u8 = "",
};

pub const RedirectConfig = struct {
    url: []const u8,
    permanent: bool = false,
};

// =============================================================================
// Route Matching
// =============================================================================

pub const MatchType = enum {
    exact,
    prefix,
    suffix,
    contains,
    regex,
};

pub const RouteMatcher = struct {
    /// Path pattern
    path: ?PathMatcher = null,
    /// Host pattern
    host: ?[]const u8 = null,
    /// HTTP methods (empty = all)
    methods: []const http.Method = &.{},
    /// Required headers
    headers: []const HeaderMatcher = &.{},
    /// Priority (higher = matched first)
    priority: u16 = 100,

    pub fn matches(self: *const RouteMatcher, request: *const http.Request) bool {
        // Check path
        if (self.path) |path_matcher| {
            if (!path_matcher.matches(request.path)) return false;
        }

        // Check host
        if (self.host) |host_pattern| {
            const end = std.mem.lastIndexOfScalar(u8, request.host, ':') orelse request.host.len;
            const v6 = std.mem.endsWith(u8, request.host, "]");
            const name = if (v6) request.host else request.host[0..end];
            // `host.` is the same name as `host`.
            if (!matchHost(host_pattern, std.mem.trimEnd(u8, name, "."))) return false;
        }

        // Check methods
        if (self.methods.len > 0) {
            var found = false;
            for (self.methods) |m| {
                if (m == request.method) {
                    found = true;
                    break;
                }
            }
            if (!found) return false;
        }

        // Check headers
        for (self.headers) |h| {
            const value = request.headers.get(h.name) orelse {
                if (h.required) return false;
                continue;
            };
            if (!matchPattern(h.pattern, value)) return false;
        }

        return true;
    }
};

pub const PathMatcher = struct {
    pattern: []const u8,
    match_type: MatchType = .prefix,

    pub fn matches(self: *const PathMatcher, path: []const u8) bool {
        return switch (self.match_type) {
            .exact => std.mem.eql(u8, path, self.pattern),
            .prefix => std.mem.startsWith(u8, path, self.pattern),
            .suffix => std.mem.endsWith(u8, path, self.pattern),
            .contains => std.mem.indexOf(u8, path, self.pattern) != null,
            .regex => regexMatch(self.pattern, path),
        };
    }
};

pub const HeaderMatcher = struct {
    name: []const u8,
    pattern: []const u8,
    required: bool = false,
};

// =============================================================================
// Route
// =============================================================================

pub const Route = struct {
    /// Route name for logging/metrics
    name: []const u8,
    /// Match conditions
    matcher: RouteMatcher,
    /// Target for matched requests
    target: RouteTarget,
};

// =============================================================================
// Router
// =============================================================================

pub const Router = struct {
    allocator: std.mem.Allocator,
    routes: std.ArrayListUnmanaged(Route) = .empty,
    default_backend: ?*BackendPool = null,

    pub fn init(allocator: std.mem.Allocator) Router {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Router) void {
        self.routes.deinit(self.allocator);
    }

    /// Add a route
    pub fn addRoute(self: *Router, route: Route) !void {
        try self.routes.append(self.allocator, route);
        // Sort by priority (descending)
        std.mem.sort(Route, self.routes.items, {}, struct {
            fn lessThan(_: void, a: Route, b: Route) bool {
                return a.matcher.priority > b.matcher.priority;
            }
        }.lessThan);
    }

    /// Add a simple path prefix route to a backend
    pub fn addPrefix(self: *Router, path: []const u8, pool: *BackendPool) !void {
        try self.addRoute(.{
            .name = path,
            .matcher = .{
                .path = .{ .pattern = path, .match_type = .prefix },
            },
            .target = .{ .backend = pool },
        });
    }

    /// Set default backend for unmatched requests
    pub fn setDefault(self: *Router, pool: *BackendPool) void {
        self.default_backend = pool;
    }

    /// Match a request to a route
    pub fn match(self: *const Router, request: *const http.Request) ?*const Route {
        for (self.routes.items) |*route| {
            if (route.matcher.matches(request)) {
                return route;
            }
        }
        return null;
    }

    /// Get route target for a request
    pub fn getTarget(self: *const Router, request: *const http.Request) ?RouteTarget {
        if (self.match(request)) |route| {
            return route.target;
        }

        // Return default backend if set
        if (self.default_backend) |pool| {
            return .{ .backend = pool };
        }

        return null;
    }
};

// =============================================================================
// Helper Functions
// =============================================================================

/// Simple regex-like pattern matcher for URL paths.
/// Supports: . (any char), * (zero or more), + (one or more),
/// ? (zero or one), [abc] (char class), [^abc] (negated class),
/// \d (digit), \w (word char), \s (whitespace), \\ (literal backslash)
/// Upper bound on the number of backtracking steps the matcher may take before
/// it gives up and reports "no match". The hand-rolled matcher backtracks
/// recursively, so a `.*`-heavy pattern against a long non-matching path (the
/// path being attacker-controlled) can otherwise blow up exponentially (ReDoS).
/// Capping total steps makes the worst case linear-bounded; legitimate route
/// patterns against paths up to MAX_URI (8 KiB) stay far under this budget.
const REGEX_MAX_STEPS: usize = 100_000;

fn regexMatch(pattern: []const u8, text: []const u8) bool {
    var budget: usize = REGEX_MAX_STEPS;
    return regexMatchImpl(pattern, 0, text, 0, &budget);
}

fn regexMatchImpl(pattern: []const u8, pi: usize, text: []const u8, ti: usize, budget: *usize) bool {
    // Step budget exhausted — abort the whole match and treat it as a
    // non-match. Safe default: a route simply doesn't match rather than the
    // proxy hanging on catastrophic backtracking.
    if (budget.* == 0) return false;
    budget.* -= 1;

    var p = pi;
    var t = ti;

    while (p < pattern.len) {
        // Check for quantifiers after current element
        const elem_end = getElementEnd(pattern, p);
        const has_quantifier = elem_end < pattern.len and isQuantifier(pattern[elem_end]);

        if (has_quantifier) {
            const quantifier = pattern[elem_end];
            const next_p = elem_end + 1;

            switch (quantifier) {
                '*' => {
                    // Zero or more — try matching 0, 1, 2... characters
                    // Use non-greedy approach for correctness
                    var count: usize = 0;
                    while (true) {
                        if (regexMatchImpl(pattern, next_p, text, t + count, budget)) return true;
                        if (budget.* == 0) return false;
                        if (t + count >= text.len) break;
                        if (!matchElement(pattern, p, text[t + count])) break;
                        count += 1;
                    }
                    return false;
                },
                '+' => {
                    // One or more
                    if (t >= text.len or !matchElement(pattern, p, text[t])) return false;
                    var count: usize = 1;
                    while (true) {
                        if (regexMatchImpl(pattern, next_p, text, t + count, budget)) return true;
                        if (budget.* == 0) return false;
                        if (t + count >= text.len) break;
                        if (!matchElement(pattern, p, text[t + count])) break;
                        count += 1;
                    }
                    return false;
                },
                '?' => {
                    // Zero or one
                    if (regexMatchImpl(pattern, next_p, text, t, budget)) return true;
                    if (t < text.len and matchElement(pattern, p, text[t])) {
                        return regexMatchImpl(pattern, next_p, text, t + 1, budget);
                    }
                    return false;
                },
                else => unreachable,
            }
        }

        // No quantifier — must match exactly one
        if (t >= text.len) return false;
        if (!matchElement(pattern, p, text[t])) return false;

        p = elem_end;
        t += 1;
    }

    return t == text.len;
}

fn isQuantifier(c: u8) bool {
    return c == '*' or c == '+' or c == '?';
}

/// Get the end index of the current pattern element starting at `start`
fn getElementEnd(pattern: []const u8, start: usize) usize {
    if (start >= pattern.len) return start;

    switch (pattern[start]) {
        '\\' => return if (start + 2 <= pattern.len) start + 2 else start + 1,
        '[' => {
            var i = start + 1;
            if (i < pattern.len and pattern[i] == '^') i += 1;
            while (i < pattern.len) : (i += 1) {
                if (pattern[i] == ']') return i + 1;
            }
            return pattern.len; // Unterminated bracket
        },
        else => return start + 1,
    }
}

/// Check if a character matches a pattern element starting at `p`
fn matchElement(pattern: []const u8, p: usize, c: u8) bool {
    if (p >= pattern.len) return false;

    switch (pattern[p]) {
        '.' => return true, // Any character
        '\\' => {
            if (p + 1 >= pattern.len) return false;
            return switch (pattern[p + 1]) {
                'd' => c >= '0' and c <= '9',
                'w' => (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_',
                's' => c == ' ' or c == '\t' or c == '\n' or c == '\r',
                else => c == pattern[p + 1], // Escaped literal
            };
        },
        '[' => {
            var i = p + 1;
            var negated = false;
            if (i < pattern.len and pattern[i] == '^') {
                negated = true;
                i += 1;
            }
            var matched = false;
            while (i < pattern.len and pattern[i] != ']') {
                // Range: a-z
                if (i + 2 < pattern.len and pattern[i + 1] == '-' and pattern[i + 2] != ']') {
                    if (c >= pattern[i] and c <= pattern[i + 2]) matched = true;
                    i += 3;
                } else {
                    if (c == pattern[i]) matched = true;
                    i += 1;
                }
            }
            return if (negated) !matched else matched;
        },
        else => return c == pattern[p], // Literal
    }
}

fn matchHost(pattern: []const u8, host: []const u8) bool {
    var lower: [2][256]u8 = undefined;
    if (pattern.len > 256 or host.len > 256) return false;
    return matchPattern(std.ascii.lowerString(&lower[0], pattern), std.ascii.lowerString(&lower[1], host));
}

fn matchPattern(pattern: []const u8, value: []const u8) bool {
    // Simple wildcard matching
    if (std.mem.eql(u8, pattern, "*")) return true;

    if (std.mem.indexOf(u8, pattern, "*")) |star_pos| {
        const prefix = pattern[0..star_pos];
        const suffix = pattern[star_pos + 1 ..];

        if (value.len < prefix.len + suffix.len) return false;
        if (!std.mem.startsWith(u8, value, prefix)) return false;
        if (!std.mem.endsWith(u8, value, suffix)) return false;
        return true;
    }

    return std.mem.eql(u8, pattern, value);
}

// =============================================================================
// Tests
// =============================================================================

test "route matching - path prefix" {
    const allocator = std.testing.allocator;

    var router = Router.init(allocator);
    defer router.deinit();

    // Create a dummy pool
    var pool = BackendPool.init(allocator);
    defer pool.deinit();

    try router.addPrefix("/api/", &pool);

    const request_match = http.Request{
        .method = .GET,
        .path = "/api/users",
        .host = "example.com",
    };

    const request_no_match = http.Request{
        .method = .GET,
        .path = "/other/path",
        .host = "example.com",
    };

    try std.testing.expect(router.match(&request_match) != null);
    try std.testing.expect(router.match(&request_no_match) == null);
}

test "route matching - method filter" {
    const allocator = std.testing.allocator;

    var router = Router.init(allocator);
    defer router.deinit();

    var pool = BackendPool.init(allocator);
    defer pool.deinit();

    try router.addRoute(.{
        .name = "post-only",
        .matcher = .{
            .path = .{ .pattern = "/submit", .match_type = .exact },
            .methods = &.{ .POST, .PUT },
        },
        .target = .{ .backend = &pool },
    });

    const get_request = http.Request{ .method = .GET, .path = "/submit" };
    const post_request = http.Request{ .method = .POST, .path = "/submit" };

    try std.testing.expect(router.match(&get_request) == null);
    try std.testing.expect(router.match(&post_request) != null);
}

test "pattern matching" {
    try std.testing.expect(matchPattern("*", "anything"));
    try std.testing.expect(matchPattern("api.*", "api.example.com"));
    try std.testing.expect(matchPattern("*.example.com", "www.example.com"));
    try std.testing.expect(!matchPattern("api.*", "www.example.com"));
    try std.testing.expect(!matchPattern("ab*ba", "aba"));
}

test "hosts are compared without case, port and final dot" {
    const m: RouteMatcher = .{ .host = "*.Example.com" };
    for ([_][]const u8{ "a.example.com", "A.EXAMPLE.COM:80", "a.example.com.", "a.example.com.:80" }) |h| try std.testing.expect(m.matches(&.{ .host = h }));
    for ([_][]const u8{ "example.com", "a.example.com.evil", "a.example.org:80", "" }) |h| try std.testing.expect(!m.matches(&.{ .host = h }));
    const v6: RouteMatcher = .{ .host = "[::1]" };
    for ([_][]const u8{ "[::1]", "[::1]:80" }) |h| try std.testing.expect(v6.matches(&.{ .host = h }));
}

test "regex matcher still matches valid patterns" {
    try std.testing.expect(regexMatch("/api/.*", "/api/users"));
    try std.testing.expect(!regexMatch("/api/.*", "/other"));
    try std.testing.expect(regexMatch("/user/\\d+", "/user/12345"));
    try std.testing.expect(!regexMatch("/user/\\d+", "/user/"));
}

test "regex matcher is bounded against catastrophic backtracking (ReDoS)" {
    // A `.*`-heavy pattern against a long path with no satisfying suffix forces
    // maximal backtracking. Without the step budget this would blow up
    // exponentially and hang the proxy; with it, the match simply terminates
    // and reports no match.
    const pattern = ".*.*.*.*.*.*.*.*x";
    const text: [128]u8 = @splat('a'); // no trailing 'x'
    try std.testing.expect(!regexMatch(pattern, &text));
}
