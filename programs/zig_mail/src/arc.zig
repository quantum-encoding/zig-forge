//! Authenticated Received Chain, RFC 8617: what each host on the way found, sealed by it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const text = @import("text.zig");
const header = @import("header.zig");
const tags = @import("tags.zig");
const dns = @import("dns.zig");
const rsa = @import("rsa.zig");
const dkim = @import("dkim.zig");
const Field = header.Field;

pub const Status = enum { none, pass, fail };

/// Section 4.2.1.
pub const max_sets = 50;

pub const Result = struct {
    status: Status,
    /// How many sets the message has; not reliable for `fail`.
    sets: usize = 0,
    /// The lowest instance whose signature over the message still holds, 0 if all do. Only for
    /// `pass`: hosts from this one on have not changed the message in a way that breaks it.
    oldest_pass: usize = 0,
    /// Who sealed, first host first. A chain is worth what these are worth.
    sealers: []const []const u8 = &.{},
    /// The newest set says that the chain is broken. No further set may be added.
    closed: bool = false,
};

const Set = struct { results: ?Field = null, signature: ?Field = null, seal: ?Field = null };

const Sets = struct { items: [max_sets]Set = @splat(.{}), len: usize = 0, broken: bool = false };

fn collect(src: dkim.Source) Sets {
    var out: Sets = .{};
    for (src.fields) |f| {
        const kind: enum { results, signature, seal } = if (f.is("ARC-Authentication-Results")) .results else if (f.is("ARC-Message-Signature")) .signature else if (f.is("ARC-Seal")) .seal else continue;
        const n = instance(f.value, kind == .results) orelse {
            out.broken = true;
            continue;
        };
        const set = &out.items[n - 1];
        const place = switch (kind) {
            .results => &set.results,
            .signature => &set.signature,
            .seal => &set.seal,
        };
        if (place.* != null) out.broken = true;
        place.* = f;
        out.len = @max(out.len, n);
    }
    return out;
}

fn instance(value: []const u8, first: bool) ?usize {
    var it = std.mem.splitScalar(u8, value, ';');
    while (it.next()) |part| {
        const eq = std.mem.indexOfScalar(u8, part, '=') orelse if (first) return null else continue;
        if (!std.mem.eql(u8, text.trim(part[0..eq]), "i")) if (first) return null else continue;
        const n = tags.number(text.trim(part[eq + 1 ..])) catch return null;
        return if (n >= 1 and n <= max_sets) @intCast(n) else null;
    }
    return null;
}

/// Section 5.2. Every error counts as `fail`, a failure of the DNS too. Use an arena.
pub fn verify(a: Allocator, message: []const u8, resolver: dns.Resolver) (Allocator.Error || error{TooManyFields})!Result {
    return verifySource(a, try dkim.Source.init(a, message), resolver);
}

pub fn verifySource(a: Allocator, src: dkim.Source, resolver: dns.Resolver) Allocator.Error!Result {
    const sets = collect(src);
    if (sets.len == 0) return .{ .status = if (sets.broken) .fail else .none };
    var r: Result = .{ .status = .fail, .sets = sets.len };
    const sealers = try a.alloc([]const u8, sets.len);
    var lists: [max_sets]tags.List = undefined;
    var good = !sets.broken;
    for (sets.items[0..sets.len], 1..) |s, n| {
        const seal_field = s.seal orelse {
            good = false;
            continue;
        };
        const l = tags.List.parse(seal_field.value) catch {
            good = false;
            continue;
        };
        const cv = l.get("cv") orelse "";
        if (n == sets.len and std.ascii.eqlIgnoreCase(cv, "fail")) r.closed = true;
        if (!std.ascii.eqlIgnoreCase(cv, if (n == 1) "none" else "pass")) good = false;
        if (s.results == null or s.signature == null) good = false;
        lists[n - 1] = l;
        sealers[n - 1] = l.get("d") orelse "";
    }
    if (!good) return r;
    if (!try signatureHolds(a, src, sets.items[sets.len - 1].signature.?, resolver, true)) return r;

    // What every seal signs begins with what the one before it signs.
    var signed: text.List = .empty;
    var ends: [max_sets][2]usize = undefined;
    for (sets.items[0..sets.len], 0..) |s, i| {
        for ([_]Field{ s.results.?, s.signature.? }) |f| try appendLine(a, &signed, f);
        const start = signed.items.len;
        ends[i][0] = start;
        try appendLine(a, &signed, s.seal.?);
        ends[i][1] = signed.items.len;
    }
    var i = sets.len;
    while (i > 0) {
        i -= 1;
        const l = &lists[i];
        const key = sealKey(a, l, resolver) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else r;
        const signature = tags.base64(a, l.get("b") orelse return r) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else r;
        var own: text.List = .empty;
        try own.appendSlice(a, signed.items[0..ends[i][0]]);
        try dkim.appendField(a, &own, try dkim.unsigned(a, sets.items[i].seal.?), .relaxed);
        const digest = rsa.sha256(own.items);
        if (!key.verify(&digest, signature)) return r;
    }
    r.status = .pass;
    r.sealers = sealers;
    var m = sets.len;
    while (m > 1) : (m -= 1) if (!try signatureHolds(a, src, sets.items[m - 2].signature.?, resolver, false)) break;
    r.oldest_pass = if (m == 1) 0 else m;
    return r;
}

fn appendLine(a: Allocator, out: *text.List, f: Field) Allocator.Error!void {
    try dkim.appendField(a, out, f, .relaxed);
    try out.appendSlice(a, "\r\n");
}

fn sealKey(a: Allocator, l: *const tags.List, resolver: dns.Resolver) (dkim.Key.Error || error{ Syntax, Algorithm })!dkim.Key {
    // Section 4.1.3: the seal always covers the same fields.
    if (l.get("h") != null) return error.Syntax;
    const algorithm = try dkim.Signature.algorithmOf(l.get("a") orelse return error.Syntax);
    if (l.get("t")) |t| _ = tags.number(t) catch return error.Syntax;
    const selector = l.get("s") orelse return error.Syntax;
    const domain = l.get("d") orelse return error.Syntax;
    if (!dns.isName(selector) or !dns.isName(domain)) return error.Syntax;
    return .fetch(a, resolver, selector, domain, algorithm);
}

/// `partial`: also over a part of the body (l=). Each of those costs a hash of its own.
fn signatureHolds(a: Allocator, src: dkim.Source, f: Field, resolver: dns.Resolver, partial: bool) Allocator.Error!bool {
    const l = tags.List.parse(f.value) catch return false;
    const s = dkim.Signature.parse(a, &l) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else false;
    if (s.length != null and !partial) return false;
    // Section 4.1.2 forbids signers all three ARC fields. Chains with their results signed too are
    // about, and nothing is wrong with them; a seal cannot be there yet when this is signed.
    if (tags.listHas(s.names, "ARC-Seal")) return false;
    const key = dkim.Key.fetch(a, resolver, s.selector, s.domain, s.algorithm) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else false;
    const bh = src.bodyHash(s.body_canon, s.length) orelse return false;
    // zig-lens-ignore: EQL-FOR-SECRETS both hashes follow from the message
    if (!std.mem.eql(u8, &bh, s.body_hash)) return false;
    const digest = rsa.sha256(try dkim.signedHeader(a, src.fields, s.names, f, s.header_canon));
    return key.verify(&digest, s.signature);
}

pub const SealOptions = struct {
    domain: []const u8,
    selector: []const u8,
    key: *const dkim.PrivateKey,
    now: i64,
    /// What this host found: the value of its Authentication-Results field, see `authres.write`.
    results: []const u8,
    /// Of `verify`, done when the message came in, before anything in it was changed.
    chain: Result,
};

pub const SealError = dkim.SignError || error{ ChainClosed, ChainFull, BadResults };

/// Signed when they are there, each as often as it occurs.
const covered = [_][]const u8{ "From", "Sender", "Reply-To", "To", "Cc", "Subject", "Date", "Message-ID", "In-Reply-To", "References", "MIME-Version", "Content-Type", "Content-Transfer-Encoding", "List-Id", "List-Unsubscribe", "List-Unsubscribe-Post", "DKIM-Signature" };

/// The three fields of a new set, to put in front of the message as it goes out.
pub fn seal(a: Allocator, message: []const u8, o: SealOptions) SealError![]const u8 {
    if (o.chain.closed) return error.ChainClosed;
    const src = try dkim.Source.init(a, message);
    const sets = collect(src);
    if (sets.len == max_sets) return error.ChainFull;
    const n = sets.len + 1;
    if (src.count("From") == 0) return error.NoFrom;
    // The field must stay one field.
    var checked: header.Iterator = .{ .bytes = try std.mem.concat(a, u8, &.{ "X:", o.results, "\r\n\r\n" }) };
    const whole = checked.next() orelse return error.BadResults;
    if (!std.mem.eql(u8, whole.value, o.results) or checked.next() != null or checked.unterminated) return error.BadResults;
    for (try header.unfold(a, o.results)) |c| if (text.isControl(c) and c != '\t') return error.BadResults;

    var names: text.List = .empty;
    for (covered) |name| for (0..src.count(name)) |_| try dkim.appendName(a, &names, name);
    if (std.mem.count(u8, names.items, ":") >= dkim.max_signed_names) return error.TooManyFields;
    const first = try std.fmt.allocPrint(a, "i={d}", .{n});
    const results = try std.fmt.allocPrint(a, "ARC-Authentication-Results: {s};{s}{s}\r\n", .{ first, if (o.results.len != 0 and text.isWsp(o.results[0])) "" else " ", o.results });
    const signature = try dkim.signFields(a, src, names.items, "ARC-Message-Signature", first, .{ .domain = o.domain, .selector = o.selector, .key = o.key, .now = o.now });

    const cv: Status = if (n == 1 and !sets.broken) .none else if (o.chain.status == .pass and o.chain.sets == sets.len and !sets.broken) .pass else .fail;
    var signed: text.List = .empty;
    if (cv == .pass) for (sets.items[0..sets.len]) |s| {
        for ([_]?Field{ s.results, s.signature, s.seal }) |f| try appendLine(a, &signed, f orelse return error.ChainClosed);
    };
    for ([_][]const u8{ "ARC-Authentication-Results", "ARC-Message-Signature" }, [_][]const u8{ results, signature }) |name, raw| try appendLine(a, &signed, dkim.fieldOf(name, raw[0 .. raw.len - 2]));
    var out: text.List = .empty;
    try out.print(a, "ARC-Seal: {s}; a={s}; cv={s};\r\n d={s}; s={s};\r\n t={d};\r\n b=", .{ first, o.key.name(), @tagName(cv), o.domain, o.selector, o.now });
    try dkim.appendField(a, &signed, dkim.fieldOf("ARC-Seal", out.items), .relaxed);
    _ = try dkim.finish(a, &out, o.key, signed.items);
    return std.mem.concat(a, u8, &.{ out.items, signature, results });
}
