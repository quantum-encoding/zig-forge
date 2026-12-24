//! --write-out: a line about the transfer when it is over.

const std = @import("std");
const core = @import("core");
const options = @import("options.zig");
const Transfer = @import("main.zig").Transfer;

const Name = enum {
    http_code,
    response_code,
    content_type,
    errormsg,
    exitcode,
    filename_effective,
    http_version,
    method,
    num_headers,
    num_redirects,
    redirect_url,
    scheme,
    size_download,
    size_upload,
    speed_download,
    speed_upload,
    stderr,
    stdout,
    onerror,
    time_starttransfer,
    time_total,
    url,
    url_effective,
    urlnum,
};

/// Variables of curl's whose value zcurl does not know. Silence would look like a value.
const unknown = [_][]const u8{
    "certs",                   "conn_id",          "ftp_entry_path", "header_json",   "http_connect",  "json",        "local_ip",     "local_port",        "num_certs",       "num_connects", "num_retries",
    "proxy_ssl_verify_result", "proxy_used",       "referer",        "remote_ip",     "remote_port",   "size_header", "size_request", "ssl_verify_result", "time_appconnect", "time_connect", "time_namelookup",
    "time_posttransfer",       "time_pretransfer", "time_queue",     "time_redirect", "tls_earlydata", "xfer_id",
};

const Piece = union(enum) { text: []const u8, name: []const u8, header: []const u8 };

/// Splits a format into text and variables.
const Pieces = struct {
    s: []const u8,

    fn next(p: *Pieces) ?Piece {
        const s = p.s;
        if (s.len == 0) return null;
        if (s[0] == '\\' and s.len > 1) {
            p.s = s[2..];
            return .{ .text = switch (s[1]) {
                'n' => "\n",
                'r' => "\r",
                't' => "\t",
                else => s[0..2],
            } };
        }
        if (s[0] == '%') {
            if (s.len > 1 and s[1] == '%') {
                p.s = s[2..];
                return .{ .text = "%" };
            }
            inline for (.{ "%{", "%header{" }) |start| if (std.mem.startsWith(u8, s, start)) {
                if (std.mem.indexOfScalar(u8, s, '}')) |end| {
                    p.s = s[end + 1 ..];
                    const name = s[start.len..end];
                    return if (start.len == 2) .{ .name = name } else .{ .header = name };
                }
            };
        }
        const n = if (std.mem.indexOfAnyPos(u8, s, 1, "%\\")) |i| i else s.len;
        p.s = s[n..];
        return .{ .text = s[0..n] };
    }
};

/// Refuse a format that asks for something zcurl cannot tell, before anything is sent.
pub fn check(format: []const u8) void {
    if (std.mem.indexOf(u8, format, "%output{") != null) options.usage("option -w: %output{{}} is not supported", .{});
    var p: Pieces = .{ .s = format };
    while (p.next()) |x| if (x == .name) for (unknown) |u| {
        if (std.mem.eql(u8, u, x.name)) options.usage("option -w: %{{{s}}} is not supported", .{u});
    };
}

pub fn write(format: []const u8, t: *const Transfer) void {
    var w = core.out;
    var p: Pieces = .{ .s = format };
    while (p.next()) |x| switch (x) {
        .text => |s| w.write(s),
        .header => |h| w.write(t.header(h) orelse ""),
        .name => |n| switch (std.meta.stringToEnum(Name, n) orelse {
            core.warn("unknown --write-out variable: '{s}'", .{n});
            continue;
        }) {
            .http_code, .response_code => w.print("{d:0>3}", .{t.status}),
            .content_type => w.write(t.header("content-type") orelse ""),
            .errormsg => w.write(t.message),
            .exitcode => w.print("{d}", .{t.exit}),
            .filename_effective => w.write(t.path),
            .http_version => w.write(t.version),
            .method => w.write(@tagName(t.method)),
            .num_headers => w.print("{d}", .{t.headers.len}),
            .num_redirects => w.print("{d}", .{t.redirects}),
            .redirect_url => if (t.status >= 300 and t.status < 400) w.write(resolved(t)),
            .scheme => w.write(std.mem.sliceTo(t.final_url, ':')),
            .size_download => w.print("{d}", .{t.received()}),
            .size_upload => w.print("{d}", .{t.sent}),
            .speed_download => w.print("{d}", .{speed(t.received(), t.total)}),
            .speed_upload => w.print("{d}", .{speed(t.sent, t.total)}),
            .stderr => {
                core.out.flush();
                w = core.errOut();
            },
            .stdout => w = core.out,
            .onerror => if (t.exit == 0) break,
            .time_starttransfer => seconds(w, t.first_byte),
            .time_total => seconds(w, t.total),
            .url => w.write(t.url),
            .url_effective => w.write(t.final_url),
            .urlnum => w.print("{d}", .{t.number}),
        },
    };
    core.errOut().flush();
}

fn speed(bytes: u64, ns: u64) u64 {
    return @intCast(@as(u128, bytes) * std.time.ns_per_s / @max(ns, 1));
}

fn seconds(w: anytype, ns: u64) void {
    w.print("{d}.{d:0>6}", .{ ns / std.time.ns_per_s, ns % std.time.ns_per_s / 1000 });
}

/// Where a redirect that was not followed leads.
fn resolved(t: *const Transfer) []const u8 {
    const location = t.header("location") orelse return "";
    const base = std.Uri.parse(t.final_url) catch return "";
    var aux = core.alloc(u8, location.len + t.final_url.len + 64);
    @memcpy(aux[0..location.len], location);
    const uri = base.resolveInPlace(location.len, &aux) catch return "";
    return std.fmt.allocPrint(core.arena, "{f}", .{uri}) catch core.oom();
}

test Pieces {
    var p: Pieces = .{ .s = "a%{http_code}\\n%%%header{x}%{open" };
    const want = [_]Piece{ .{ .text = "a" }, .{ .name = "http_code" }, .{ .text = "\n" }, .{ .text = "%" }, .{ .header = "x" }, .{ .text = "%{open" } };
    for (want) |x| try std.testing.expectEqualDeep(x, p.next().?);
    try std.testing.expectEqual(null, p.next());
}
