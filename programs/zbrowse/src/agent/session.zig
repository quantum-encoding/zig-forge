//! Loading for the headless commands: one target, named on the command line, and what it
//! embeds.
//!
//! The target's own origin may be on this machine or its network, because the caller named it.
//! Nothing else there may be reached: not another port, not through a redirect, not from a page
//! on the public web. A folder is served inside the program, without a listening port; nothing
//! outside it can be read, and neither can hidden files in it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("zbrowse_core");
const fetch = @import("../net/fetch.zig");
const command = @import("../script/command.zig");
const Live = command.Live;
const Asked = command.Asked;
const onBigStack = @import("../bigstack.zig").run;
const Url = core.url.Url;
const Page = core.page.Page;

/// Where a folder's pages appear to live. `.localhost` names never leave the machine.
const folder_origin = "http://folder.localhost";

pub const Outcome = struct {
    url: []const u8,
    kind: fetch.Kind,
    /// 0 when there was no answer.
    status: u16 = 0,
    failure: ?fetch.Failure = null,
    /// A picture in a format that is not drawn here.
    undrawn: bool = false,
    /// A web page came back where a picture was asked for, as many servers do for a missing one.
    page_instead: bool = false,

    pub fn ok(o: Outcome) bool {
        return o.failure == null and !o.page_instead and o.status >= 200 and o.status < 400;
    }

    /// Whether a visitor's browser would fail too. A refusal to a program, a slow line or a
    /// certificate that is not trusted here may all go differently there.
    pub fn sure(o: Outcome) bool {
        if (o.page_instead) return true;
        if (o.failure) |f| return f != .timeout and f != .network and f != .not_trusted;
        return o.status == 404 or o.status == 410 or o.status >= 500 and o.status != 503;
    }

    /// What went wrong, in the tool's own words.
    pub fn why(o: Outcome, a: Allocator) ![]const u8 {
        if (o.page_instead) return "a web page was sent instead";
        if (o.failure) |f| return std.fmt.allocPrint(a, "{t}", .{f});
        return std.fmt.allocPrint(a, "HTTP {d}", .{o.status});
    }
};

pub const Loaded = struct {
    page: *Page,
    status: u16,
};

pub const Session = struct {
    gpa: Allocator,
    io: std.Io,
    arena: std.heap.ArenaAllocator,
    fonts: *core.text.Fonts,
    strict: fetch.Strict = .{},
    fetchers: [workers]?fetch.Fetcher = @splat(null),
    /// Canonical path of the folder served, when the target is a folder or a file.
    root: ?[]const u8 = null,
    origin: Url,
    address: []const u8,
    outcomes: std.ArrayList(Outcome) = .empty,
    /// The window a page's scripts find. Null: scripts are off.
    scripts: ?core.page.Options = null,
    /// See `Live.steps`.
    steps: []const []const u8 = &.{},
    live: ?*Live = null,
    /// What scripts may load. Only the tests ever set another.
    rules: core.script_policy.Rules = core.script_policy.rules,
    /// The target is one file; `root` is the folder it lies in.
    single: bool = false,

    const workers = 6;

    /// Take a target as written: a folder, a file or an address.
    pub fn open(gpa: Allocator, io: std.Io, fonts: *core.text.Fonts, target: []const u8) !*Session {
        const s = try gpa.create(Session);
        errdefer gpa.destroy(s);
        s.* = .{ .gpa = gpa, .io = io, .arena = .init(gpa), .fonts = fonts, .origin = undefined, .address = undefined };
        errdefer s.arena.deinit();
        const a = s.arena.allocator();
        const web = std.ascii.startsWithIgnoreCase(target, "http://") or std.ascii.startsWithIgnoreCase(target, "https://");
        if (web) {
            s.address = target;
        } else if (std.Io.Dir.cwd().statFile(io, target, .{})) |st| {
            const full = try std.Io.Dir.cwd().realPathFileAlloc(io, target, a);
            if (st.kind == .directory) {
                s.root = full;
                s.address = folder_origin ++ "/";
            } else {
                s.root = std.fs.path.dirname(full) orelse return error.BadTarget;
                s.single = true;
                s.rules = .of(.file);
                var out: std.ArrayList(u8) = .empty;
                try out.appendSlice(a, folder_origin ++ "/");
                for (std.fs.path.basename(full)) |c| {
                    if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.') try out.append(a, c) else try out.print(a, "%{X:0>2}", .{c});
                }
                s.address = out.items;
            }
        } else |_| {
            // Not on disk, so an address without its scheme. A port or a bare name is a
            // development server, which speaks http.
            const host = target[0 .. std.mem.indexOfAny(u8, target, "/?#") orelse target.len];
            const dev = std.mem.indexOfScalar(u8, host, ':') != null or std.mem.eql(u8, host, "localhost");
            if (!dev and (std.mem.indexOfScalar(u8, host, '.') == null or std.mem.startsWith(u8, target, ".") or std.mem.startsWith(u8, target, "/") or std.ascii.endsWithIgnoreCase(target, ".html"))) return error.NoSuchTarget;
            s.address = try std.fmt.allocPrint(a, "{s}{s}", .{ if (dev) "http://" else "https://", target });
        }
        s.origin = core.url.parse(a, s.address, null) catch return error.BadTarget;
        return s;
    }

    pub fn deinit(s: *Session) void {
        for (&s.fetchers) |*f| if (f.*) |*x| x.deinit();
        s.strict.deinit(s.gpa);
        s.arena.deinit();
        const gpa = s.gpa;
        gpa.destroy(s);
    }

    fn get(s: *Session, worker: usize, a: Allocator, address: []const u8, kind: fetch.Kind) fetch.Result {
        const u = core.url.parse(a, address, null) catch return .{ .failed = .bad_address };
        if (s.root) |root| if (u.sameOrigin(&s.origin)) return s.file(a, root, &u, kind) catch .{ .failed = .out_of_memory };
        if (s.fetchers[worker] == null) s.fetchers[worker] = fetch.Fetcher.init(s.gpa, s.io, &s.strict);
        const own = s.root == null;
        return s.fetchers[worker].?.fetch(a, .{
            .url = address,
            .kind = kind,
            .trusted = own,
            .origin = if (own) &s.origin else null,
            .secure_parent = own and std.mem.eql(u8, s.origin.scheme, "https"),
        });
    }

    // ---- folders ----------------------------------------------------------------------------------

    pub fn file(s: *Session, a: Allocator, root: []const u8, u: *const Url, kind: fetch.Kind) !fetch.Result {
        const missing: fetch.Result = .{ .ok = .{ .status = 404, .url = try u.toString(a), .body = "" } };
        const path = try core.url.percentDecode(a, u.path);
        if (std.mem.indexOfScalar(u8, path, 0) != null or std.mem.indexOfScalar(u8, path, '\\') != null) return missing;
        var it = std.mem.tokenizeScalar(u8, path, '/');
        // Hidden files (`.env`, `.git`) are not part of a site.
        while (it.next()) |part| if (part[0] == '.' and !std.mem.eql(u8, part, ".well-known")) return missing;
        const rel = std.mem.trim(u8, path, "/");
        const slash = path.len == 0 or path[path.len - 1] == '/';
        // Clean addresses, as static hosts serve them: /about is about.html or about/index.html.
        const tries = [_][]const u8{
            if (slash) "" else rel,
            if (rel.len == 0) "" else if (slash) "" else try std.mem.concat(a, u8, &.{ rel, ".html" }),
            if (rel.len == 0) "index.html" else try std.mem.concat(a, u8, &.{ rel, "/index.html" }),
        };
        for (tries) |t| {
            if (t.len == 0) continue;
            const bytes = s.read(a, root, t, limitOf(kind)) catch |e| switch (e) {
                error.OutOfMemory => return e,
                error.StreamTooLong => return .{ .failed = .too_large },
                else => continue,
            };
            return .{ .ok = .{ .status = 200, .url = try u.toString(a), .body = bytes, .content_type = typeOf(t), .local = true } };
        }
        return missing;
    }

    fn limitOf(kind: fetch.Kind) usize {
        return switch (kind) {
            .document => fetch.limits.document_bytes,
            .sheet => fetch.limits.sheet_bytes,
            .image => fetch.limits.image_bytes,
            .font => fetch.limits.font_bytes,
            .script, .data => fetch.limits.answer_bytes,
        };
    }

    /// Read a file whose canonical path, links followed, is inside `root`.
    fn read(s: *Session, a: Allocator, root: []const u8, rel: []const u8, max: usize) ![]u8 {
        var dir = try std.Io.Dir.openDirAbsolute(s.io, root, .{});
        defer dir.close(s.io);
        const real = try dir.realPathFileAlloc(s.io, rel, a);
        if (!std.mem.startsWith(u8, real, root) or (root.len > 1 and (real.len <= root.len or real[root.len] != '/'))) return error.AccessDenied;
        const st = try dir.statFile(s.io, real[@min(real.len, root.len + @intFromBool(root.len > 1))..], .{ .follow_symlinks = false });
        if (st.kind != .file) return error.AccessDenied;
        return dir.readFileAlloc(s.io, real[root.len + @intFromBool(root.len > 1) ..], a, .limited(max));
    }

    fn typeOf(path: []const u8) []const u8 {
        const map = .{
            .{ ".html", "text/html; charset=utf-8" }, .{ ".htm", "text/html; charset=utf-8" }, .{ ".css", "text/css; charset=utf-8" },
            .{ ".js", "text/javascript" },            .{ ".mjs", "text/javascript" },          .{ ".svg", "image/svg+xml" },
            .{ ".png", "image/png" },                 .{ ".jpg", "image/jpeg" },               .{ ".jpeg", "image/jpeg" },
            .{ ".gif", "image/gif" },                 .{ ".webp", "image/webp" },              .{ ".avif", "image/avif" },
            .{ ".json", "application/json" },         .{ ".wasm", "application/wasm" },
            .{ ".woff2", "font/woff2" },              .{ ".woff", "font/woff" },               .{ ".txt", "text/plain; charset=utf-8" },
        };
        inline for (map) |m| if (std.ascii.endsWithIgnoreCase(path, m[0])) return m[1];
        return "application/octet-stream";
    }

    // ---- pages ----------------------------------------------------------------------------------------

    pub const LoadError = error{ NotLoaded, NotAPage, OutOfMemory };

    /// Load the page at `address`. What went wrong is the last entry of `outcomes`.
    pub fn load(s: *Session, address: []const u8) LoadError!Loaded {
        var arena = std.heap.ArenaAllocator.init(s.gpa);
        defer arena.deinit();
        const a = s.arena.allocator();
        const r = s.get(0, arena.allocator(), address, .document);
        var o: Outcome = .{ .url = try a.dupe(u8, address), .kind = .document };
        switch (r) {
            .failed => |f| {
                o.failure = f;
                try s.outcomes.append(a, o);
                return error.NotLoaded;
            },
            .ok => |d| {
                o.status = d.status;
                o.url = try a.dupe(u8, d.url);
                try s.outcomes.append(a, o);
                if (d.body.len == 0) return error.NotLoaded;
                const t = d.content_type;
                if (t.len > 0 and std.ascii.findIgnoreCase(t, "html") == null) return error.NotAPage;
                if (s.scripts) |o_| if (Live.load(s.gpa, s.io, s.fonts, .{ .url = d.url, .bytes = d.body, .content_type = d.content_type, .source = s.source() }, o_) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.NotAPage) |live| {
                    s.live = live;
                    live.steps = s.steps;
                    return .{ .page = live.engine.page, .status = d.status };
                };
                const p = onBigStack(Page.init, .{ s.gpa, s.fonts, d.url, d.body, @as(?[]const u8, d.content_type) }) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.NotAPage;
                return .{ .page = p, .status = d.status };
            },
        }
    }

    pub fn source(s: *const Session) core.script_policy.Source {
        if (s.root != null) return if (s.single) .file else .folder;
        return if (core.script_policy.isThisComputer(s.origin.host orelse "")) .this_computer else .elsewhere;
    }

    pub fn close(s: *Session, p: *Page) void {
        if (s.live) |l| if (l.engine.page == p) {
            s.live = null;
            return l.deinit();
        };
        p.deinit();
    }

    fn place(s: *Session, p: *Page, o: core.page.Options) !void {
        if (s.live) |l| if (l.engine.page == p) return l.layout(o);
        try p.layout(o);
    }

    /// Lay the page out, fetching what it wants until it wants nothing more.
    pub fn layout(s: *Session, p: *Page, o: core.page.Options) !void {
        for (0..if (s.live == null) 8 else 256) |_| {
            try onBigStack(place, .{ s, p, o });
            const wants = p.takeWants();
            var asked: std.ArrayList(Asked) = .empty;
            defer {
                for (asked.items) |x| x.arena.deinit();
                asked.deinit(s.gpa);
            }
            if (s.live) |l| if (l.engine.page == p) std.mem.swap(std.ArrayList(Asked), &asked, &l.asks);
            if (wants.len + asked.items.len == 0) {
                if (s.live) |l| if (l.engine.page == p) if (try onBigStack(Live.settle, .{l})) continue;
                return;
            }
            const urls = try s.gpa.alloc(Ask, wants.len + asked.items.len);
            defer s.gpa.free(urls);
            for (wants, urls[0..wants.len]) |w, *q| q.* = .{ .url = w.url, .kind = kindOf(w.kind) };
            for (asked.items, urls[wants.len..]) |*x, *q| q.* = .{ .url = x.request.url, .kind = if (x.request.kind == .script) .script else .data, .request = &x.request, .page = &p.url };
            var arena = std.heap.ArenaAllocator.init(s.gpa);
            defer arena.deinit();
            const got = try s.all(arena.allocator(), urls);
            for (wants, got[0..wants.len]) |w, *g| {
                var out: Outcome = .{ .url = w.url, .kind = kindOf(w.kind) };
                switch (g.result) {
                    .failed => |f| out.failure = f,
                    .ok => |d| out.status = d.status,
                }
                if (w.kind == .sheet) {
                    const good = g.result == .ok and g.result.ok.status == 200;
                    try p.giveSheet(w.slot, if (good) g.result.ok.body else null, if (good) g.result.ok.content_type else null);
                } else if (w.kind == .font) {
                    const good = g.result == .ok and g.result.ok.status == 200;
                    if (good) out.page_instead = std.ascii.findIgnoreCase(g.result.ok.content_type, "text/html") != null;
                    try p.giveFont(w.url, if (good) g.result.ok.body else null);
                } else {
                    if (g.result == .ok) out.page_instead = std.ascii.findIgnoreCase(g.result.ok.content_type, "text/html") != null;
                    out.undrawn = out.ok() and g.picture == null;
                    p.giveImage(w.url, g.picture);
                }
                if (s.live) |l| try l.arrived(w.url, out.ok() and !out.undrawn);
                try s.outcomes.append(s.arena.allocator(), out);
            }
            for (asked.items, got[wants.len..]) |*x, *g| {
                switch (g.result) {
                    // Refused before anything was sent. The page's console says why.
                    .failed => |f| if (f != .canceled) try s.note(x.request.url, .{ .url = "", .kind = if (x.request.kind == .script) .script else .data, .failure = f }),
                    .ok => |d| try s.note(x.request.url, .{ .url = "", .kind = if (x.request.kind == .script) .script else .data, .status = d.status }),
                }
                try onBigStack(core.script_engine.Engine.answer, .{ s.live.?.engine, x.request.id, &g.answer });
            }
        }
    }

    fn note(s: *Session, url: []const u8, o: Outcome) !void {
        const a = s.arena.allocator();
        var own = o;
        own.url = try a.dupe(u8, url);
        try s.outcomes.append(a, own);
    }

    fn kindOf(k: core.page.Want.Kind) fetch.Kind {
        return switch (k) {
            .sheet => .sheet,
            .image => .image,
            .font => .font,
        };
    }

    pub const Ask = struct {
        url: []const u8,
        kind: fetch.Kind,
        /// Of a script on `page`: answered by the rules for scripts.
        request: ?*const core.script_host.Request = null,
        page: *const Url = undefined,
    };
    pub const Answer = struct { result: fetch.Result = .{ .failed = .canceled }, picture: ?core.image.Image = null, answer: core.script_host.Answer = .{} };

    const Work = struct {
        s: *Session,
        asks: []const Ask,
        answers: []Answer,
        arenas: []std.heap.ArenaAllocator,
        next: std.atomic.Value(usize) = .init(0),

        fn run(w: *Work, worker: usize) void {
            while (true) {
                const i = w.next.fetchAdd(1, .monotonic);
                if (i >= w.asks.len) return;
                if (w.asks[i].request) |r| {
                    w.answers[i].answer = command.answer(w.s, worker, w.arenas[worker].allocator(), w.asks[i].page, r, &w.answers[i].result);
                    continue;
                }
                w.answers[i].result = w.s.get(worker, w.arenas[worker].allocator(), w.asks[i].url, w.asks[i].kind);
                if (w.asks[i].kind == .image and w.answers[i].result == .ok and w.answers[i].result.ok.status == 200)
                    w.answers[i].picture = core.decode.decode(w.s.gpa, w.answers[i].result.ok.body) catch null;
            }
        }
    };

    /// Fetch several addresses, a few at a time. Answers come in the order asked.
    pub fn all(s: *Session, a: Allocator, asks: []const Ask) ![]Answer {
        const answers = try a.alloc(Answer, asks.len);
        @memset(answers, .{});
        if (asks.len == 0) return answers;
        const arenas = try a.alloc(std.heap.ArenaAllocator, workers);
        var w: Work = .{ .s = s, .asks = asks, .answers = answers, .arenas = arenas };
        // The caller's arena is not for sharing, so each worker's pages come from the heap and
        // are copied over at the end.
        for (arenas) |*x| x.* = .init(s.gpa);
        defer for (arenas) |*x| x.deinit();
        var threads: [workers]?std.Thread = @splat(null);
        for (1..@min(workers, asks.len)) |i| threads[i] = std.Thread.spawn(.{}, Work.run, .{ &w, i }) catch null;
        w.run(0);
        for (threads) |t| if (t) |x| x.join();
        for (answers) |*x| if (x.result == .ok) {
            const d = &x.result.ok;
            if (d.url.len + d.body.len == 0) continue;
            inline for (.{ "url", "body", "content_type", "disposition", "etag", "last_modified" }) |n| @field(d, n) = try a.dupe(u8, @field(d, n));
        };
        for (answers, asks) |*x, q| if (q.request != null) {
            x.answer = try x.answer.copy(a);
        };
        return answers;
    }
};
