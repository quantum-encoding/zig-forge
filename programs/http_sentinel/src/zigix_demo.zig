//! Zigix bring-up demo — the first `http_sentinel` binary intended to run as a
//! Zigix userspace ELF (`os_tag = .linux`, `abi = .none`, no libc).
//!
//! Zigix implements the Linux syscall ABI (including the `syscall` instruction
//! that `std.os.linux` emits), a from-scratch TCP/IP stack with BSD socket
//! syscalls, `clone`/`futex`, and anonymous `mmap`. That is enough to run a
//! stock `std.http.Client` — no bespoke `std.Io` vtable required. This program
//! exercises the minimal path.
//!
//! It drives `HttpClient` through a caller-owned single-threaded Io (matching
//! Zigix's current BSP-only scheduler) via `HttpClient.initWithIo`, then
//! performs one GET against `build_options.zigix_url`.
//!
//! Bring-up milestones:
//!   1. plaintext `http://`  — needs only socket + mmap + Io.
//!   2. `https://`           — trust anchors are compiled in (`-Dzigix-ca-pem`,
//!      default ISRG Root X1) and handed to the client with `setCaBundlePem`,
//!      so the system trust store is never read and the image needs no CA
//!      files. Certificates are checked against the kernel's real-time clock
//!      unless `-Dzigix-cert-epoch-ns` pins a time.

const std = @import("std");
const build_options = @import("build_options");
const zigix_ca = @import("zigix_ca");
const HttpClient = @import("http-sentinel").HttpClient;

pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // Single-threaded Io: Zigix schedules application threads on the BSP only
    // (no SMP parallelism yet), so bring-up must not depend on multiple cores.
    // This is also the tightest possible exercise of the `initWithIo` seam.
    var io_threaded = std.Io.Threaded.init_single_threaded;
    const io = io_threaded.io();

    var client = HttpClient.initWithIo(allocator, io);
    defer client.deinit();

    const url = build_options.zigix_url;
    const is_https = std.mem.startsWith(u8, url, "https://");

    if (is_https) {
        if (build_options.zigix_cert_epoch_ns != 0)
            client.setCertValidationTime(.{ .nanoseconds = build_options.zigix_cert_epoch_ns });
        client.setCaBundlePem(zigix_ca.pem) catch |err| {
            std.debug.print("zigix-demo: embedded CA bundle rejected: {s}\n", .{@errorName(err)});
            return err;
        };
    }

    const headers = [_]std.http.Header{
        .{ .name = "Accept", .value = "*/*" },
        .{ .name = "User-Agent", .value = "zigix-sentinel/0.1" },
    };

    std.debug.print("zigix-demo: GET {s} ...\n", .{url});
    var resp = client.get(url, &headers) catch |err| {
        std.debug.print("zigix-demo: request failed: {s}\n", .{@errorName(err)});
        return err;
    };
    defer resp.deinit();

    const preview_len = @min(resp.body.len, 256);
    std.debug.print(
        "zigix-demo: status={d} body={d} bytes\n----\n{s}\n----\n",
        .{ @intFromEnum(resp.status), resp.body.len, resp.body[0..preview_len] },
    );
}
