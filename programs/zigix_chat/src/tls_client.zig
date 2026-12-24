/// Direct TLS client for Zigix — bypasses std.Io by implementing custom
/// Reader/Writer vtables backed by POSIX socket read()/write().
///
/// Also includes a minimal UDP DNS resolver so we don't need hardcoded IPs.

const std = @import("std");
const tls = std.crypto.tls;
const Io = std.Io;
const linux = std.os.linux;

// Certificates are checked by Zig's standard library, whose release does not check that the one
// who signed a certificate may do so (ziglang/zig #35877, #37353). Built with that, anyone on the
// way could pass for a server, so it is refused. `isCa` is the forge's patch's own name: a Zig
// release with these checks may not have it, so this goes when the forge drops the patch.
comptime {
    if (!@hasDecl(std.crypto.Certificate.Parsed, "isCa")) @compileError(
        "this Zig's standard library lacks certificate checks that zigix_chat needs (ziglang/zig #35877, #37353). " ++
            "Build with the forge's Zig: scripts/patch-zig-0.17.sh installs it, and `zig` on PATH may be another one",
    );
}

const posix = @import("posix_c.zig");
const random = @import("random.zig");
const Bundle = std.crypto.Certificate.Bundle;

// ---- Constants ----

const API_HOST = "api.anthropic.com";
const DNS_SERVER_IP = 0x0A000202; // 10.0.2.2 — QEMU SLIRP DNS (use GCE metadata below for prod)
const DNS_SERVER_GCE = 0xA9FEA9FE; // 169.254.169.254 — GCE metadata service
const FALLBACK_API_IP = 0xA04F680A; // 160.79.104.10 — hardcoded fallback

/// Buffer sizes for TLS. The min_buffer_len is typically 16 KiB + 5 (TLS record overhead).
const TLS_BUFFER_SIZE = tls.max_ciphertext_record_len;

// ---- Socket-backed Reader ----
// Mirrors std.Io.net.Stream.Reader exactly, but uses POSIX read() instead of io.vtable.netRead()

const SocketReader = struct {
    interface: Io.Reader,
    fd: c_int,

    fn init(fd: c_int, buffer: []u8) SocketReader {
        return .{
            .fd = fd,
            .interface = .{
                .vtable = &.{
                    .stream = streamFn,
                    .readVec = readVecFn,
                },
                .buffer = buffer,
                .seek = 0,
                .end = 0,
            },
        };
    }

    // Matches std.Io.net.Stream.Reader.streamImpl exactly
    fn streamFn(io_r: *Io.Reader, io_w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const dest = limit.slice(io_w.writableSliceGreedy(1) catch return error.WriteFailed);
        var data: [1][]u8 = .{dest};
        const n = readVecFn(io_r, &data) catch return error.ReadFailed;
        io_w.advance(n);
        return n;
    }

    // Matches std.Io.net.Stream.Reader.readVec — uses writableVector for proper scatter I/O
    var readVecCallCount: u32 = 0;
    fn readVecFn(io_r: *Io.Reader, data: [][]u8) Io.Reader.Error!usize {
        const r: *SocketReader = @alignCast(@fieldParentPtr("interface", io_r));

        // Build scatter list: caller's data buffers + internal buffer
        var iovecs_buffer: [8][]u8 = undefined;
        const dest_n, const data_size = io_r.writableVector(&iovecs_buffer, data) catch
            return error.ReadFailed;
        const dest = iovecs_buffer[0..dest_n];
        if (dest_n == 0 or dest[0].len == 0) {
            if (readVecCallCount < 5) {
                _ = posix.write(2, "readVec: no writable buffers!\n", 30);
                readVecCallCount += 1;
            }
            return error.ReadFailed;
        }

        // Read into the first available buffer
        var n = posix.read(r.fd, dest[0].ptr, dest[0].len);
        // If read returns 0 (EOF), retry once after a brief pause — Zigix's TCP
        // may report EOF before all segments are delivered to userspace
        if (n == 0) {
            // Brief sleep to let TCP segments arrive
            var ts = linux.timespec{ .sec = 0, .nsec = 50_000_000 }; // 50ms
            _ = linux.nanosleep(&ts, null);
            n = posix.read(r.fd, dest[0].ptr, dest[0].len);
        }
        if (readVecCallCount < 12) {
            if (n > 0) {
                // Log first 5 bytes to verify TLS record boundaries:
                // byte 0: content_type (0x17=app_data, 0x16=handshake, 0x15=alert, 0x14=change_cipher)
                // bytes 1-2: version (0x03,0x03 = TLS 1.2 compat)
                // bytes 3-4: record length (big-endian)
                const count_u: usize = @intCast(n);
                const show = @min(count_u, 5);
                const d = dest[0].ptr;
                var db: [128]u8 = undefined;
                const dm = std.fmt.bufPrint(&db, "readVec: n={d} first=[{x:0>2} {x:0>2} {x:0>2} {x:0>2} {x:0>2}] data_size={d}\n", .{
                    n,
                    if (show > 0) d[0] else 0,
                    if (show > 1) d[1] else 0,
                    if (show > 2) d[2] else 0,
                    if (show > 3) d[3] else 0,
                    if (show > 4) d[4] else 0,
                    data_size,
                }) catch "readVec: ?\n";
                _ = posix.write(2, dm.ptr, dm.len);
            } else {
                var db: [64]u8 = undefined;
                const dm = std.fmt.bufPrint(&db, "readVec: n={d} (EOF/error)\n", .{n}) catch "readVec: ?\n";
                _ = posix.write(2, dm.ptr, dm.len);
            }
            readVecCallCount += 1;
        }
        if (n < 0) return error.ReadFailed;
        if (n == 0) return error.EndOfStream;
        const count: usize = @intCast(n);

        // If bytes went into internal buffer (past data_size), update end
        if (count > data_size) {
            io_r.end += count - data_size;
            if (readVecCallCount <= 12) {
                var sb: [80]u8 = undefined;
                const sm = std.fmt.bufPrint(&sb, "  -> internal: seek={d} end={d} added={d}\n", .{ io_r.seek, io_r.end, count - data_size }) catch "?\n";
                _ = posix.write(2, sm.ptr, sm.len);
            }
            return data_size;
        }
        return count;
    }
};

// ---- Socket-backed Writer ----
// Mirrors std.Io.net.Stream.Writer — uses buffered() + consume() contract

const SocketWriter = struct {
    interface: Io.Writer,
    fd: c_int,
    total_written: usize = 0,

    fn init(fd: c_int, buffer: []u8) SocketWriter {
        return .{
            .fd = fd,
            .interface = .{
                .vtable = &.{
                    .drain = drainFn,
                },
                .buffer = buffer,
            },
        };
    }

    // Write all buffered data + new data slices to the socket
    fn drainFn(io_w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const w: *SocketWriter = @alignCast(@fieldParentPtr("interface", io_w));

        // Write buffered data first
        const buffered = io_w.buffered();
        var total_written: usize = 0;
        if (buffered.len > 0) {
            writeAll(w.fd, buffered) catch return error.WriteFailed;
            total_written += buffered.len;
            w.total_written += buffered.len;
        }

        // Write each data slice (last one repeated 'splat' times)
        if (data.len > 0) {
            for (data[0 .. data.len - 1]) |slice| {
                writeAll(w.fd, slice) catch return error.WriteFailed;
                total_written += slice.len;
            }
            const last = data[data.len - 1];
            for (0..splat) |_| {
                writeAll(w.fd, last) catch return error.WriteFailed;
                total_written += last.len;
            }
        }

        return io_w.consume(total_written);
    }

    fn writeAll(fd: c_int, buf: []const u8) !void {
        var off: usize = 0;
        while (off < buf.len) {
            const n = posix.write(fd, buf.ptr + off, buf.len - off);
            if (n <= 0) return error.WriteFailed;
            off += @intCast(n);
        }
    }
};

// ---- DNS Resolver ----

/// Resolve a hostname to an IPv4 address via UDP DNS query.
/// Returns the IP in network byte order (big-endian), or null on failure.
pub fn resolveHostname(hostname: []const u8, dns_server_ip: u32) ?u32 {
    const sock = posix.socket(posix.AF_INET, posix.SOCK_DGRAM, 0);
    if (sock < 0) return null;
    defer _ = posix.close(sock);

    var addr: posix.struct_sockaddr_in = std.mem.zeroes(posix.struct_sockaddr_in);
    addr.sin_family = posix.AF_INET;
    addr.sin_port = @byteSwap(@as(u16, 53));
    addr.sin_addr.s_addr = @byteSwap(dns_server_ip);

    if (posix.connect(sock, @ptrCast(&addr), @sizeOf(posix.struct_sockaddr_in)) < 0)
        return null;

    // Build DNS query packet
    var query_buf: [512]u8 = undefined;
    const query_len = buildDnsQuery(hostname, &query_buf) orelse return null;

    // Send query
    const sent = posix.write(sock, &query_buf, query_len);
    if (sent <= 0) return null;

    // Set a read timeout (5 seconds) using SO_RCVTIMEO
    var tv: extern struct { tv_sec: c_long, tv_usec: c_long } = .{ .tv_sec = 5, .tv_usec = 0 };
    _ = posix.setsockopt(sock, posix.SOL_SOCKET, posix.SO_RCVTIMEO, &tv, @sizeOf(@TypeOf(tv)));

    // Read response
    var resp_buf: [512]u8 = undefined;
    const resp_n = posix.read(sock, &resp_buf, resp_buf.len);
    if (resp_n < 12) return null;
    const resp_len: usize = @intCast(resp_n);

    return parseDnsResponse(resp_buf[0..resp_len]);
}

fn buildDnsQuery(hostname: []const u8, buf: *[512]u8) ?usize {
    // DNS header: ID=0x1234, flags=0x0100 (standard query, recursion desired)
    // QDCOUNT=1, ANCOUNT=0, NSCOUNT=0, ARCOUNT=0
    const header = [12]u8{
        0x12, 0x34, // ID
        0x01, 0x00, // Flags: standard query, RD=1
        0x00, 0x01, // QDCOUNT=1
        0x00, 0x00, // ANCOUNT=0
        0x00, 0x00, // NSCOUNT=0
        0x00, 0x00, // ARCOUNT=0
    };
    @memcpy(buf[0..12], &header);
    var pos: usize = 12;

    // Encode hostname as DNS labels
    var remaining = hostname;
    while (remaining.len > 0) {
        const dot_pos = std.mem.indexOf(u8, remaining, ".") orelse remaining.len;
        if (dot_pos == 0 or dot_pos > 63) return null;
        if (pos + 1 + dot_pos > buf.len - 5) return null; // leave room for null + type + class
        buf[pos] = @intCast(dot_pos);
        pos += 1;
        @memcpy(buf[pos .. pos + dot_pos], remaining[0..dot_pos]);
        pos += dot_pos;
        remaining = if (dot_pos < remaining.len) remaining[dot_pos + 1 ..] else &[0]u8{};
    }
    buf[pos] = 0; // terminating label
    pos += 1;

    // QTYPE = A (1), QCLASS = IN (1)
    buf[pos] = 0;
    buf[pos + 1] = 1;
    buf[pos + 2] = 0;
    buf[pos + 3] = 1;
    pos += 4;

    return pos;
}

fn parseDnsResponse(resp: []const u8) ?u32 {
    if (resp.len < 12) return null;

    // Check ANCOUNT > 0
    const ancount = (@as(u16, resp[6]) << 8) | resp[7];
    if (ancount == 0) return null;

    // Skip header
    var pos: usize = 12;

    // Skip question section
    while (pos < resp.len and resp[pos] != 0) {
        if (resp[pos] & 0xC0 == 0xC0) {
            pos += 2;
            break;
        }
        pos += 1 + resp[pos];
    }
    if (pos < resp.len and resp[pos] == 0) pos += 1;
    pos += 4; // QTYPE + QCLASS

    // Parse answer records
    for (0..ancount) |_| {
        if (pos + 2 > resp.len) return null;

        // Skip name (may be compressed)
        if (resp[pos] & 0xC0 == 0xC0) {
            pos += 2;
        } else {
            while (pos < resp.len and resp[pos] != 0) {
                pos += 1 + resp[pos];
            }
            pos += 1;
        }

        if (pos + 10 > resp.len) return null;
        const rtype = (@as(u16, resp[pos]) << 8) | resp[pos + 1];
        const rdlength = (@as(u16, resp[pos + 8]) << 8) | resp[pos + 9];
        pos += 10;

        if (rtype == 1 and rdlength == 4 and pos + 4 <= resp.len) {
            // A record — return IP in network byte order
            return (@as(u32, resp[pos]) << 24) |
                (@as(u32, resp[pos + 1]) << 16) |
                (@as(u32, resp[pos + 2]) << 8) |
                @as(u32, resp[pos + 3]);
        }
        pos += rdlength;
    }
    return null;
}

// ---- TLS HTTPS Client ----

/// Shake hands with `host`. It must show a certificate for that name, in date, with a chain to
/// one of `roots`; there is no way to ask for less, as the API key goes over the connection.
/// The checks are those of Zig's standard library, which has known gaps (ziglang/zig #35877 and
/// #37353), so they are not proof yet of who the server is.
fn handshake(
    input: *Io.Reader,
    output: *Io.Writer,
    host: []const u8,
    roots: *Bundle,
    now: Io.Timestamp,
    entropy: *const [tls.Client.Options.entropy_len]u8,
    read_buf: []u8,
    write_buf: []u8,
) !tls.Client {
    // Nothing but this handshake uses the roots while it runs.
    var lock: Io.RwLock = .init;
    var single: Io.Threaded = .init_single_threaded;
    return tls.Client.init(input, output, .{
        .host = .{ .explicit = host },
        .ca = .{ .bundle = .{ .gpa = std.heap.page_allocator, .io = single.io(), .lock = &lock, .bundle = roots } },
        .read_buffer = read_buf,
        .write_buffer = write_buf,
        .entropy = entropy,
        .realtime_now = now,
        .allow_truncation_attacks = true,
    });
}

/// Linux and Zigix have a program that asks for random bytes wait until there are any, which on a
/// machine without a source of them may be for ever. Say so, as nothing else would.
fn sayIfRandomBytesWait() void {
    if (@import("builtin").os.tag != .linux) return;
    const without_waiting = 1;
    var byte: [1]u8 = undefined;
    if (linux.errno(linux.getrandom(&byte, 1, without_waiting)) != .AGAIN) return;
    const message = "tls: waiting for the system to have random numbers, which a secure connection needs\n";
    _ = posix.write(2, message, message.len);
}

/// The time, by which certificates are judged.
fn clock() error{NoClock}!Io.Timestamp {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.REALTIME, &ts) != 0) return error.NoClock;
    return .{ .nanoseconds = @as(i96, ts.sec) * std.time.ns_per_s + ts.nsec };
}

/// Where systems keep the certificates they trust: Linux and Zigix, then the BSDs and macOS.
const root_files = [_][*:0]const u8{ "/etc/ssl/certs/ca-certificates.crt", "/etc/ssl/cert.pem" };

/// Read once and kept for as long as the program runs, which has one thread.
var system_roots: Bundle = .empty;

fn systemRoots(now: Io.Timestamp) !*Bundle {
    if (system_roots.map.count() > 0) return &system_roots;
    for (root_files) |path| {
        const pem = readFile(path) catch continue;
        defer std.heap.page_allocator.free(pem);
        system_roots = readRoots(pem, now) catch continue;
        return &system_roots;
    }
    const message = "tls: no trusted certificates in /etc/ssl/certs/ca-certificates.crt, so no secure connection can be made\n";
    if (!@import("builtin").is_test) _ = posix.write(2, message, message.len);
    return error.NoTrustedCertificates;
}

fn readFile(path: [*:0]const u8) ![]u8 {
    const gpa = std.heap.page_allocator;
    const fd = std.c.open(path, .{}, @as(c_uint, 0));
    if (fd < 0) return error.NoFile;
    defer _ = posix.close(fd);
    var all: std.ArrayList(u8) = .empty;
    errdefer all.deinit(gpa);
    while (true) {
        try all.ensureUnusedCapacity(gpa, 64 << 10);
        const room = all.unusedCapacitySlice();
        const n = posix.read(fd, room.ptr, room.len);
        if (n < 0) return error.ReadFailed;
        if (n == 0) return all.toOwnedSlice(gpa);
        all.items.len += @intCast(n);
        if (all.items.len > 8 << 20) return error.TooLong;
    }
}

/// The certificates of a PEM file. Fails when it has none that can be used.
fn readRoots(pem: []const u8, now: Io.Timestamp) !Bundle {
    const gpa = std.heap.page_allocator;
    const decoder = std.base64.standard.decoderWithIgnore(" \t\r\n");
    var found: Bundle = .empty;
    errdefer found.deinit(gpa);
    const begin = "-----BEGIN CERTIFICATE-----";
    var rest = pem;
    while (std.mem.indexOf(u8, rest, begin)) |at| {
        const body = rest[at + begin.len ..];
        const end = std.mem.indexOf(u8, body, "-----END CERTIFICATE-----") orelse return error.CutShort;
        const start: u32 = @intCast(found.bytes.items.len);
        try found.bytes.ensureUnusedCapacity(gpa, end);
        found.bytes.items.len += try decoder.decode(found.bytes.unusedCapacitySlice(), body[0..end]);
        try found.parseCert(gpa, start, @intCast(@divFloor(now.nanoseconds, std.time.ns_per_s)));
        rest = body[end..];
    }
    if (found.map.count() == 0) return error.NoneUsable;
    return found;
}

/// Call the Claude API directly over TLS. Returns allocator-owned response body.
pub fn callClaudeDirectTls(
    allocator: std.mem.Allocator,
    api_key: []const u8,
    request_body: []const u8,
) ![]u8 {
    // What the handshake needs, before there is a connection.
    var entropy: [tls.Client.Options.entropy_len]u8 = undefined;
    defer std.crypto.secureZero(u8, &entropy);
    sayIfRandomBytesWait();
    try random.fill(&entropy);
    const now = try clock();
    const roots = try systemRoots(now);

    // Use hardcoded IP for now — DNS resolution requires UDP support + SO_RCVTIMEO
    // which Zigix doesn't fully implement yet
    const api_ip: u32 = FALLBACK_API_IP;
    _ = posix.write(2, "tls: connecting to 160.79.104.10:443\n", 37);

    // Create TCP socket and connect to port 443
    const sock = posix.socket(posix.AF_INET, posix.SOCK_STREAM, 0);
    if (sock < 0) return error.SocketCreateFailed;
    defer _ = posix.close(sock);

    var addr: posix.struct_sockaddr_in = std.mem.zeroes(posix.struct_sockaddr_in);
    addr.sin_family = posix.AF_INET;
    addr.sin_port = @byteSwap(@as(u16, 443));
    addr.sin_addr.s_addr = @byteSwap(api_ip);

    if (posix.connect(sock, @ptrCast(&addr), @sizeOf(posix.struct_sockaddr_in)) < 0)
        return error.ConnectFailed;
    _ = posix.write(2, "tls: TCP connected, starting handshake\n", 39);

    // Quick test: can we read raw bytes from the socket after connect?
    // (Don't actually do this — just verify the connection is alive)
    // The server won't send anything until we send ClientHello, so skip this.

    // Allocate buffers for TLS
    const read_buf = try allocator.alloc(u8, TLS_BUFFER_SIZE);
    defer allocator.free(read_buf);
    const write_buf = try allocator.alloc(u8, TLS_BUFFER_SIZE);
    defer allocator.free(write_buf);
    const tls_read_buf = try allocator.alloc(u8, TLS_BUFFER_SIZE);
    defer allocator.free(tls_read_buf);
    const tls_write_buf = try allocator.alloc(u8, TLS_BUFFER_SIZE);
    defer allocator.free(tls_write_buf);

    // Create socket-backed reader and writer for the encrypted stream
    var sock_reader = SocketReader.init(sock, read_buf);
    var sock_writer = SocketWriter.init(sock, write_buf);

    // Perform TLS handshake
    var tls_client = handshake(
        &sock_reader.interface,
        &sock_writer.interface,
        API_HOST,
        roots,
        now,
        &entropy,
        tls_read_buf,
        tls_write_buf,
    ) catch |err| {
        // Log the error type for debugging
        var err_msg_buf: [128]u8 = undefined;
        const err_msg = std.fmt.bufPrint(&err_msg_buf, "TLS handshake failed: {s}\n", .{@errorName(err)}) catch "TLS handshake failed\n";
        _ = posix.write(2, err_msg.ptr, err_msg.len);
        return error.TlsHandshakeFailed;
    };

    {
        var dbg: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(&dbg, "tls: handshake OK, reader s={d} e={d}, input s={d} e={d}\n", .{
            tls_client.reader.seek, tls_client.reader.end,
            tls_client.input.seek, tls_client.input.end,
        }) catch "tls: handshake OK\n";
        _ = posix.write(2, msg.ptr, msg.len);
        // Log first bytes of any leftover input data
        const leftover = tls_client.input.buffered();
        if (leftover.len > 0 and leftover.len >= 5) {
            var lb: [80]u8 = undefined;
            const lm = std.fmt.bufPrint(&lb, "tls: input leftover={d} first=[{x:0>2} {x:0>2} {x:0>2} {x:0>2} {x:0>2}]\n", .{
                leftover.len, leftover[0], leftover[1], leftover[2], leftover[3], leftover[4],
            }) catch "leftover?\n";
            _ = posix.write(2, lm.ptr, lm.len);
        }
    }

    // Build HTTP request
    var hdr_buf: [512]u8 = undefined;
    const http_header = std.fmt.bufPrint(&hdr_buf, "POST /v1/messages HTTP/1.1\r\nHost: {s}\r\nContent-Type: application/json\r\nx-api-key: {s}\r\nanthropic-version: 2023-06-01\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ API_HOST, api_key, request_body.len }) catch
        return error.HeaderTooLong;

    // Send HTTP request over TLS
    tls_client.writer.writeAll(http_header) catch return error.TlsWriteFailed;
    tls_client.writer.writeAll(request_body) catch return error.TlsWriteFailed;
    tls_client.writer.flush() catch return error.TlsWriteFailed;
    // CRITICAL: TLS drain encrypts into output buffer but doesn't flush it.
    // Must flush the underlying socket writer to actually send the bytes.
    sock_writer.interface.flush() catch return error.TlsWriteFailed;

    // No sleep — let the blocking read() handle waiting for data

    {
        var fb: [128]u8 = undefined;
        const fm = std.fmt.bufPrint(&fb, "tls: flushed {d}+{d} bytes, sock_written={d}\n", .{ http_header.len, request_body.len, sock_writer.total_written }) catch "tls: flushed\n";
        _ = posix.write(2, fm.ptr, fm.len);
    }

    // NOTE: Do NOT use recv(MSG_PEEK) here — Zigix doesn't implement MSG_PEEK,
    // so it consumes data, causing the TLS reader to miss the record header.

    // Read HTTP response over TLS using fillMore + buffered
    const max_response = 256 * 1024;
    var response = try allocator.alloc(u8, max_response);
    errdefer allocator.free(response);
    var total: usize = 0;

    while (total < max_response) {
        // Check if there's already decrypted data buffered
        var avail = tls_client.reader.buffered();
        if (avail.len == 0) {
            // Pull more TLS records until we get application data or hit EOF.
            // NewSessionTicket records return successfully from fillMore but
            // don't add to buffered(). Keep trying until data appears or EOF.
            var attempts: u32 = 0;
            while (attempts < 32) : (attempts += 1) {
                // Log input buffer state before fillMore
                {
                    const in_buf = tls_client.input.buffered();
                    var ib: [128]u8 = undefined;
                    const im = std.fmt.bufPrint(&ib, "tls: pre-fill#{d}: input_avail={d} input_seek={d} input_end={d}\n", .{
                        attempts, in_buf.len, tls_client.input.seek, tls_client.input.end,
                    }) catch "pre-fill?\n";
                    _ = posix.write(2, im.ptr, im.len);
                    // Log first 5 bytes of input buffer to verify record alignment
                    if (in_buf.len >= 5) {
                        var hb: [80]u8 = undefined;
                        const hm = std.fmt.bufPrint(&hb, "tls: input[0..5]=[{x:0>2} {x:0>2} {x:0>2} {x:0>2} {x:0>2}]\n", .{
                            in_buf[0], in_buf[1], in_buf[2], in_buf[3], in_buf[4],
                        }) catch "input bytes?\n";
                        _ = posix.write(2, hm.ptr, hm.len);
                    }
                }
                tls_client.reader.fillMore() catch |err| {
                    var eb2: [128]u8 = undefined;
                    const em2 = std.fmt.bufPrint(&eb2, "tls: fill#{d} err={s} end={d} eof={}\n", .{ attempts, @errorName(err), tls_client.reader.end, tls_client.eof() }) catch "fill err\n";
                    _ = posix.write(2, em2.ptr, em2.len);
                    break;
                };
                avail = tls_client.reader.buffered();
                {
                    var db3: [64]u8 = undefined;
                    const dm3 = std.fmt.bufPrint(&db3, "tls: fill#{d} end={d} avail={d}\n", .{ attempts, tls_client.reader.end, avail.len }) catch "?\n";
                    _ = posix.write(2, dm3.ptr, dm3.len);
                }
                if (avail.len > 0) break;
            }
            // Final check — even if fillMore errored, there may be data
            if (avail.len == 0) avail = tls_client.reader.buffered();
            if (avail.len == 0) break;
        }

        const to_copy = @min(avail.len, max_response - total);
        @memcpy(response[total..][0..to_copy], avail[0..to_copy]);
        total += to_copy;
        // Advance reader past consumed data
        tls_client.reader.seek += to_copy;
    }

    // Send TLS close_notify
    tls_client.end() catch {};

    // Log how much we read
    {
        var len_buf: [64]u8 = undefined;
        const len_msg = std.fmt.bufPrint(&len_buf, "tls: read {d} bytes response\n", .{total}) catch "tls: read unknown bytes\n";
        _ = posix.write(2, len_msg.ptr, len_msg.len);
        // Log first 100 bytes for debugging
        if (total > 0) {
            const show = @min(total, 100);
            _ = posix.write(2, response.ptr, show);
            _ = posix.write(2, "\n", 1);
        }
    }

    // Find HTTP body (after \r\n\r\n)
    const body_sep = std.mem.indexOf(u8, response[0..total], "\r\n\r\n") orelse
        return error.InvalidHttpResponse;

    var body = response[body_sep + 4 .. total];

    // Handle chunked transfer encoding: strip chunk size headers
    // Chunked format: "<hex_size>\r\n<data>\r\n<hex_size>\r\n<data>\r\n0\r\n\r\n"
    // Detect chunked by checking if body starts with a hex number followed by \r\n
    if (body.len > 2 and isHexDigit(body[0])) {
        // Likely chunked — extract just the JSON
        // Find the first '{' which starts the JSON body
        if (std.mem.indexOf(u8, body, "{")) |json_start| {
            // Find the last '}' which ends the JSON
            if (std.mem.lastIndexOf(u8, body, "}")) |json_end| {
                body = body[json_start .. json_end + 1];
            }
        }
    }

    // Copy body to a properly sized allocation
    const result = try allocator.alloc(u8, body.len);
    @memcpy(result, body);
    allocator.free(response);
    return result;
}

fn isHexDigit(c: u8) bool {
    return (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
}

// ---- Tests ----

const testing = std.testing;

fn certificate(comptime name: []const u8) []const u8 {
    return @embedFile("testdata/tls/" ++ name ++ ".der");
}

const test_day: Io.Timestamp = .{ .nanoseconds = 1_800_000_000 * std.time.ns_per_s }; // 2027-01-15

/// Shake hands over a socket whose other end shows `shown` as a TLS 1.2 server would, then a
/// worthless signature. A 1.2 server sends its certificate unencrypted, so fixed bytes reach
/// every check on it.
fn expectRefused(want: anyerror, shown: []const u8) !void {
    var pair: [2]c_int = undefined;
    try testing.expectEqual(0, std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &pair));
    defer for (pair) |fd| {
        _ = posix.close(fd);
    };
    var flight: [4096]u8 = undefined;
    var w: Io.Writer = .fixed(&flight);
    // ServerHello: 1.2, a random, no session id, ECDHE_RSA_WITH_AES_128_GCM_SHA256.
    const hello: [32]u8 = @splat(7);
    try w.writeAll("\x16\x03\x03\x00\x2a" ++ "\x02\x00\x00\x26" ++ "\x03\x03" ++ hello ++ "\x00" ++ "\xc0\x2f" ++ "\x00");
    try w.writeAll("\x16\x03\x03");
    try w.writeInt(u16, @intCast(4 + 3 + 3 + shown.len), .big);
    try w.writeByte(11);
    try w.writeInt(u24, @intCast(3 + 3 + shown.len), .big);
    try w.writeInt(u24, @intCast(3 + shown.len), .big);
    try w.writeInt(u24, @intCast(shown.len), .big);
    try w.writeAll(shown);
    // named_curve secp256r1, a 65-byte point, rsa_pkcs1_sha256, 256 bytes.
    const point: [65]u8 = @splat(4);
    const signature: [256]u8 = @splat(9);
    try w.writeAll("\x16\x03\x03\x01\x4d" ++ "\x0c\x00\x01\x49" ++ "\x03\x00\x17\x41" ++ point ++ "\x04\x01\x01\x00" ++ signature);
    try testing.expectEqual(@as(isize, @intCast(w.end)), posix.write(pair[1], &flight, w.end));

    const bufs = try testing.allocator.create([4][TLS_BUFFER_SIZE]u8);
    defer testing.allocator.destroy(bufs);
    var reader = SocketReader.init(pair[0], &bufs[0]);
    var writer = SocketWriter.init(pair[0], &bufs[1]);
    var roots: Bundle = .empty;
    defer roots.deinit(testing.allocator);
    try roots.bytes.appendSlice(testing.allocator, certificate("root"));
    try roots.parseCert(testing.allocator, 0, 1_800_000_000);
    try testing.expectError(want, handshake(&reader.interface, &writer.interface, "secure.example", &roots, test_day, &@splat(5), &bufs[2], &bufs[3]));
}

test "a server with the wrong name, out of date or from an unknown issuer is refused" {
    try expectRefused(error.CertificateHostMismatch, certificate("wrong_name"));
    try expectRefused(error.CertificateExpired, certificate("expired"));
    try expectRefused(error.CertificateNotYetValid, certificate("not_yet"));
    try expectRefused(error.TlsCertificateNotVerified, certificate("untrusted"));
    try expectRefused(error.TlsCertificateNotVerified, certificate("self_signed"));
    // Names the trusted root as its issuer, signed by another key.
    try expectRefused(error.CertificateSignatureInvalid, certificate("forged"));
    // A good certificate passes, and the handshake breaks off at the signature after it.
    try expectRefused(error.InvalidSignature, certificate("good"));
}

test "trusted certificates are read from a PEM file, and a file without any is refused" {
    var text: [4096]u8 = undefined;
    var encoded: [3000]u8 = undefined;
    const pem = try std.fmt.bufPrint(&text, "# a root\n-----BEGIN CERTIFICATE-----\n{s}\n-----END CERTIFICATE-----\n", .{std.base64.standard.Encoder.encode(&encoded, certificate("root"))});
    var roots = try readRoots(pem, test_day);
    defer roots.deinit(std.heap.page_allocator);
    try testing.expectEqualSlices(u8, certificate("root"), roots.bytes.items);
    try testing.expectEqual(1, roots.map.count());
    try testing.expectError(error.NoneUsable, readRoots("", test_day));
    try testing.expectError(error.CutShort, readRoots(pem[0 .. pem.len - 30], test_day));
}

test "nothing is sent without random bytes" {
    try random.expectRefusal(struct {
        fn f() !void {
            _ = try callClaudeDirectTls(std.heap.page_allocator, "key", "{}");
        }
    }.f);
}

// Set ZIGIX_CHAT_LIVE_TLS to run it: a handshake with the service itself, and nothing sent after.
test "the real service is accepted" {
    if (std.c.getenv("ZIGIX_CHAT_LIVE_TLS") == null) return error.SkipZigTest;
    const now = try clock();
    const sock = posix.socket(posix.AF_INET, posix.SOCK_STREAM, 0);
    defer _ = posix.close(sock);
    var addr: posix.struct_sockaddr_in = std.mem.zeroes(posix.struct_sockaddr_in);
    addr.sin_family = posix.AF_INET;
    addr.sin_port = @byteSwap(@as(u16, 443));
    addr.sin_addr.s_addr = @byteSwap(@as(u32, FALLBACK_API_IP));
    try testing.expectEqual(0, posix.connect(sock, @ptrCast(&addr), @sizeOf(posix.struct_sockaddr_in)));
    const bufs = try testing.allocator.create([4][TLS_BUFFER_SIZE]u8);
    defer testing.allocator.destroy(bufs);
    var reader = SocketReader.init(sock, &bufs[0]);
    var writer = SocketWriter.init(sock, &bufs[1]);
    var entropy: [tls.Client.Options.entropy_len]u8 = undefined;
    try random.fill(&entropy);
    _ = try handshake(&reader.interface, &writer.interface, API_HOST, try systemRoots(now), now, &entropy, &bufs[2], &bufs[3]);
}

/// Run in a process of its own: what it says on standard error, asking for random bytes as a
/// connection does. With `not_yet`, the kernel has none for those who will not wait.
fn saysWhenAsked(not_yet: bool, said: []u8) ![]const u8 {
    var pipe: [2]c_int = undefined;
    try testing.expectEqual(0, std.c.pipe(&pipe));
    defer _ = posix.close(pipe[0]);
    const pid = std.c.fork();
    if (pid == 0) {
        if (std.c.dup2(pipe[1], 2) < 0) std.c._exit(2);
        if (not_yet) {
            const Step = extern struct { code: u16, jt: u8 = 0, jf: u8 = 0, k: u32 };
            const steps = [_]Step{
                .{ .code = 0x20, .k = 0 }, // the call's number
                .{ .code = 0x15, .jf = 3, .k = @intCast(@intFromEnum(linux.SYS.getrandom)) },
                .{ .code = 0x20, .k = 32 }, // its flags
                .{ .code = 0x15, .jf = 1, .k = 1 },
                .{ .code = 0x06, .k = 0x00050000 | 11 }, // EAGAIN
                .{ .code = 0x06, .k = 0x7fff0000 }, // allowed
            };
            const program: extern struct { len: c_ushort, steps: [*]const Step } = .{ .len = steps.len, .steps = &steps };
            const no_new_privs = 38;
            if (linux.prctl(no_new_privs, 1, 0, 0, 0) != 0) std.c._exit(2);
            if (linux.syscall3(.seccomp, 1, 0, @intFromPtr(&program)) != 0) std.c._exit(2);
        }
        var bytes: [32]u8 = @splat(0);
        sayIfRandomBytesWait();
        random.fill(&bytes) catch std.c._exit(3);
        std.c._exit(if (std.mem.allEqual(u8, &bytes, 0)) 4 else 0);
    }
    _ = posix.close(pipe[1]);
    if (pid < 0) return error.ForkFailed;
    var len: usize = 0;
    while (len < said.len) {
        const n = posix.read(pipe[0], said[len..].ptr, said.len - len);
        if (n <= 0) break;
        len += @intCast(n);
    }
    var status: c_int = 0;
    try testing.expectEqual(pid, std.c.waitpid(pid, &status, 0));
    try testing.expectEqual(0, status);
    return said[0..len];
}

test "waiting for random bytes is said once, and the bytes are waited for" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var buf: [400]u8 = undefined;
    try testing.expectEqualStrings("", try saysWhenAsked(false, &buf));
    const said = try saysWhenAsked(true, &buf);
    try testing.expect(std.mem.startsWith(u8, said, "tls: waiting for the system to have random numbers"));
    try testing.expectEqual(1, std.mem.count(u8, said, "\n"));
}
