const std = @import("std");
const electrum = @import("electrum.zig");

// =============================================================================
// ELECTRUM FFI - C-Compatible Electrum Protocol Interface
// =============================================================================
// This FFI provides protocol-level operations (scripthash computation,
// JSON-RPC message building, response parsing). Networking is handled
// by the Rust layer for better async I/O and TLS support.
// =============================================================================

// =============================================================================
// Error Codes
// =============================================================================

pub const ElectrumResult = enum(c_int) {
    success = 0,
    parse_error = -1,
    invalid_scripthash = -2,
    buffer_too_small = -3,
    null_pointer = -4,
    invalid_response = -5,
    server_error = -6,
};

// =============================================================================
// Thread-Local Error Storage
// =============================================================================

threadlocal var last_error_msg: [512]u8 = undefined;
threadlocal var last_error_len: usize = 0;

/// Map an internal parse error to a C-ABI result code. `error.ServerError`
/// (the response carried a JSON-RPC error object) maps to `server_error`;
/// everything else (malformed JSON, wrong result type/shape) is `parse_error`.
fn resultForError(err: electrum.ParseError) c_int {
    return @intFromEnum(switch (err) {
        error.ServerError => failure: {
            setLastError("Server returned an error");
            break :failure ElectrumResult.server_error;
        },
        error.ParseError => failure: {
            setLastError("Failed to parse response");
            break :failure ElectrumResult.parse_error;
        },
        error.OutOfMemory => failure: {
            setLastError("Out of memory");
            break :failure ElectrumResult.parse_error;
        },
    });
}

/// Copy a parsed list out. More entries than fit are buffer_too_small, with the buffer filled:
/// a list is never cut without a word.
fn copyList(comptime To: type, entries: anytype, out: [*c]To, max: usize, comptime convert: anytype) c_int {
    if (@intFromPtr(out) != 0) {
        for (entries[0..@min(entries.len, max)], 0..) |entry, i| out[i] = convert(entry);
        if (entries.len > max) {
            setLastError("Buffer too small for all entries");
            return @intFromEnum(ElectrumResult.buffer_too_small);
        }
    }
    return std.math.cast(c_int, entries.len) orelse @intFromEnum(ElectrumResult.buffer_too_small);
}

fn setLastError(msg: []const u8) void {
    const copy_len = @min(msg.len, last_error_msg.len - 1);
    @memcpy(last_error_msg[0..copy_len], msg[0..copy_len]);
    last_error_msg[copy_len] = 0;
    last_error_len = copy_len;
}

/// Get the last error message for this thread
export fn electrum_get_error(buf: [*c]u8, buf_size: usize) usize {
    if (buf_size == 0) return last_error_len;
    const copy_len = @min(last_error_len, buf_size - 1);
    @memcpy(buf[0..copy_len], last_error_msg[0..copy_len]);
    buf[copy_len] = 0;
    return copy_len;
}

// =============================================================================
// C-Compatible Structures
// =============================================================================

/// UTXO structure for FFI
pub const CUtxo = extern struct {
    txid: [32]u8,
    vout: u32,
    value: u64,
    height: u32,
};

/// Balance response
pub const CBalance = extern struct {
    confirmed: u64,
    unconfirmed: i64,
};

/// Transaction history entry
pub const CTxHistoryEntry = extern struct {
    txid: [32]u8,
    height: i32,
    fee: u64,
};

// =============================================================================
// Scripthash Computation Functions
// =============================================================================

/// Compute scripthash for P2WPKH from pubkey hash (20 bytes)
/// Output is 64-byte hex string
export fn electrum_scripthash_p2wpkh(
    pubkey_hash: [*c]const u8,
    out_scripthash_hex: [*c]u8, // 64 bytes for hex output
) c_int {
    if (@intFromPtr(pubkey_hash) == 0 or @intFromPtr(out_scripthash_hex) == 0) {
        return @intFromEnum(ElectrumResult.null_pointer);
    }

    var pk_hash: [20]u8 = undefined;
    @memcpy(&pk_hash, pubkey_hash[0..20]);

    const scripthash = electrum.computeP2wpkhScripthash(&pk_hash);
    const hex = electrum.scripthashToHex(&scripthash);
    @memcpy(out_scripthash_hex[0..64], &hex);

    return @intFromEnum(ElectrumResult.success);
}

/// Compute scripthash for P2PKH from pubkey hash (20 bytes)
/// Output is 64-byte hex string
export fn electrum_scripthash_p2pkh(
    pubkey_hash: [*c]const u8,
    out_scripthash_hex: [*c]u8, // 64 bytes for hex output
) c_int {
    if (@intFromPtr(pubkey_hash) == 0 or @intFromPtr(out_scripthash_hex) == 0) {
        return @intFromEnum(ElectrumResult.null_pointer);
    }

    var pk_hash: [20]u8 = undefined;
    @memcpy(&pk_hash, pubkey_hash[0..20]);

    const scripthash = electrum.computeP2pkhScripthash(&pk_hash);
    const hex = electrum.scripthashToHex(&scripthash);
    @memcpy(out_scripthash_hex[0..64], &hex);

    return @intFromEnum(ElectrumResult.success);
}

/// Compute scripthash from arbitrary script
/// Output is 64-byte hex string
export fn electrum_scripthash_from_script(
    script: [*c]const u8,
    script_len: usize,
    out_scripthash_hex: [*c]u8,
) c_int {
    if (@intFromPtr(script) == 0 or @intFromPtr(out_scripthash_hex) == 0) {
        return @intFromEnum(ElectrumResult.null_pointer);
    }

    const scripthash = electrum.computeScripthash(script[0..script_len]);
    const hex = electrum.scripthashToHex(&scripthash);
    @memcpy(out_scripthash_hex[0..64], &hex);

    return @intFromEnum(ElectrumResult.success);
}

// =============================================================================
// JSON-RPC Request Building
// =============================================================================

/// Build a get_balance request
/// Returns length of request, or negative error code
export fn electrum_build_get_balance_request(
    scripthash_hex: [*c]const u8, // 64-byte hex scripthash
    request_id: u32,
    out_request: [*c]u8,
    out_request_size: usize,
) c_int {
    if (@intFromPtr(scripthash_hex) == 0 or @intFromPtr(out_request) == 0) {
        return @intFromEnum(ElectrumResult.null_pointer);
    }

    const allocator = std.heap.page_allocator;

    const request = electrum.buildRequest(
        allocator,
        "blockchain.scripthash.get_balance",
        .{scripthash_hex[0..64]},
        request_id,
    ) catch {
        setLastError("Failed to build request");
        return @intFromEnum(ElectrumResult.parse_error);
    };
    defer allocator.free(request);

    if (request.len > out_request_size) {
        setLastError("Buffer too small");
        return @intFromEnum(ElectrumResult.buffer_too_small);
    }

    @memcpy(out_request[0..request.len], request);
    return @intCast(request.len);
}

/// Build a listunspent request
export fn electrum_build_listunspent_request(
    scripthash_hex: [*c]const u8,
    request_id: u32,
    out_request: [*c]u8,
    out_request_size: usize,
) c_int {
    if (@intFromPtr(scripthash_hex) == 0 or @intFromPtr(out_request) == 0) {
        return @intFromEnum(ElectrumResult.null_pointer);
    }

    const allocator = std.heap.page_allocator;

    const request = electrum.buildRequest(
        allocator,
        "blockchain.scripthash.listunspent",
        .{scripthash_hex[0..64]},
        request_id,
    ) catch {
        setLastError("Failed to build request");
        return @intFromEnum(ElectrumResult.parse_error);
    };
    defer allocator.free(request);

    if (request.len > out_request_size) {
        setLastError("Buffer too small");
        return @intFromEnum(ElectrumResult.buffer_too_small);
    }

    @memcpy(out_request[0..request.len], request);
    return @intCast(request.len);
}

/// Build a get_history request
export fn electrum_build_get_history_request(
    scripthash_hex: [*c]const u8, // 64-byte hex scripthash
    request_id: u32,
    out_request: [*c]u8,
    out_request_size: usize,
) c_int {
    if (@intFromPtr(scripthash_hex) == 0 or @intFromPtr(out_request) == 0) {
        return @intFromEnum(ElectrumResult.null_pointer);
    }

    const allocator = std.heap.page_allocator;

    const request = electrum.buildRequest(
        allocator,
        "blockchain.scripthash.get_history",
        .{scripthash_hex[0..64]},
        request_id,
    ) catch {
        setLastError("Failed to build request");
        return @intFromEnum(ElectrumResult.parse_error);
    };
    defer allocator.free(request);

    if (request.len > out_request_size) {
        setLastError("Buffer too small");
        return @intFromEnum(ElectrumResult.buffer_too_small);
    }

    @memcpy(out_request[0..request.len], request);
    return @intCast(request.len);
}

/// Build a broadcast transaction request
export fn electrum_build_broadcast_request(
    raw_tx_hex: [*c]const u8,
    raw_tx_hex_len: usize,
    request_id: u32,
    out_request: [*c]u8,
    out_request_size: usize,
) c_int {
    if (@intFromPtr(raw_tx_hex) == 0 or @intFromPtr(out_request) == 0) {
        return @intFromEnum(ElectrumResult.null_pointer);
    }

    const allocator = std.heap.page_allocator;

    const request = electrum.buildRequest(
        allocator,
        "blockchain.transaction.broadcast",
        .{raw_tx_hex[0..raw_tx_hex_len]},
        request_id,
    ) catch {
        setLastError("Failed to build request");
        return @intFromEnum(ElectrumResult.parse_error);
    };
    defer allocator.free(request);

    if (request.len > out_request_size) {
        setLastError("Buffer too small");
        return @intFromEnum(ElectrumResult.buffer_too_small);
    }

    @memcpy(out_request[0..request.len], request);
    return @intCast(request.len);
}

/// Build a get_transaction request
export fn electrum_build_get_tx_request(
    txid_hex: [*c]const u8, // 64-byte hex txid
    request_id: u32,
    out_request: [*c]u8,
    out_request_size: usize,
) c_int {
    if (@intFromPtr(txid_hex) == 0 or @intFromPtr(out_request) == 0) {
        return @intFromEnum(ElectrumResult.null_pointer);
    }

    const allocator = std.heap.page_allocator;

    const request = electrum.buildRequest(
        allocator,
        "blockchain.transaction.get",
        .{txid_hex[0..64]},
        request_id,
    ) catch {
        setLastError("Failed to build request");
        return @intFromEnum(ElectrumResult.parse_error);
    };
    defer allocator.free(request);

    if (request.len > out_request_size) {
        setLastError("Buffer too small");
        return @intFromEnum(ElectrumResult.buffer_too_small);
    }

    @memcpy(out_request[0..request.len], request);
    return @intCast(request.len);
}

/// Build a headers.subscribe request (to get current tip)
export fn electrum_build_subscribe_headers_request(
    request_id: u32,
    out_request: [*c]u8,
    out_request_size: usize,
) c_int {
    if (@intFromPtr(out_request) == 0) {
        return @intFromEnum(ElectrumResult.null_pointer);
    }

    const allocator = std.heap.page_allocator;

    const request = electrum.buildRequest(
        allocator,
        "blockchain.headers.subscribe",
        {},
        request_id,
    ) catch {
        setLastError("Failed to build request");
        return @intFromEnum(ElectrumResult.parse_error);
    };
    defer allocator.free(request);

    if (request.len > out_request_size) {
        setLastError("Buffer too small");
        return @intFromEnum(ElectrumResult.buffer_too_small);
    }

    @memcpy(out_request[0..request.len], request);
    return @intCast(request.len);
}

/// Build a server.version request (for protocol negotiation)
export fn electrum_build_version_request(
    client_name: [*c]const u8,
    client_name_len: usize,
    protocol_version: [*c]const u8,
    protocol_version_len: usize,
    request_id: u32,
    out_request: [*c]u8,
    out_request_size: usize,
) c_int {
    if (@intFromPtr(client_name) == 0 or @intFromPtr(protocol_version) == 0 or @intFromPtr(out_request) == 0) {
        return @intFromEnum(ElectrumResult.null_pointer);
    }

    const allocator = std.heap.page_allocator;

    const request = electrum.buildRequest(
        allocator,
        "server.version",
        .{ client_name[0..client_name_len], protocol_version[0..protocol_version_len] },
        request_id,
    ) catch {
        setLastError("Failed to build request");
        return @intFromEnum(ElectrumResult.parse_error);
    };
    defer allocator.free(request);

    if (request.len > out_request_size) {
        setLastError("Buffer too small");
        return @intFromEnum(ElectrumResult.buffer_too_small);
    }

    @memcpy(out_request[0..request.len], request);
    return @intCast(request.len);
}

// =============================================================================
// Response Parsing Functions
// =============================================================================

/// Parse a balance response
export fn electrum_parse_balance_response(
    response: [*c]const u8,
    response_len: usize,
    maybe_out_balance: ?*CBalance,
) c_int {
    const out_balance = maybe_out_balance orelse return @intFromEnum(ElectrumResult.null_pointer);
    if (@intFromPtr(response) == 0) {
        return @intFromEnum(ElectrumResult.null_pointer);
    }

    const balance = electrum.parseBalanceResponse(response[0..response_len]) catch |err| return resultForError(err);

    out_balance.confirmed = balance.confirmed;
    out_balance.unconfirmed = balance.unconfirmed;

    return @intFromEnum(ElectrumResult.success);
}

/// Parse a listunspent response
///
/// Returns the number of UTXOs, or a negative error code; buffer_too_small when there are more
/// than max_utxos, with the first max_utxos written. With out_utxos null and max_utxos 0 it
/// only counts them.
export fn electrum_parse_listunspent_response(
    response: [*c]const u8,
    response_len: usize,
    out_utxos: [*c]CUtxo,
    max_utxos: usize,
) c_int {
    if (@intFromPtr(response) == 0 or (@intFromPtr(out_utxos) == 0 and max_utxos != 0)) {
        return @intFromEnum(ElectrumResult.null_pointer);
    }
    const allocator = std.heap.page_allocator;
    const utxos = electrum.parseUtxoResponse(allocator, response[0..response_len]) catch |err| return resultForError(err);
    defer allocator.free(utxos);
    return copyList(CUtxo, utxos, out_utxos, max_utxos, struct {
        fn convert(utxo: electrum.Utxo) CUtxo {
            return .{ .txid = utxo.txid, .vout = utxo.vout, .value = utxo.value, .height = utxo.height };
        }
    }.convert);
}

/// Parse a get_history response
///
/// Returns the number of entries, or a negative error code; buffer_too_small and counting are
/// as for electrum_parse_listunspent_response.
export fn electrum_parse_history_response(
    response: [*c]const u8,
    response_len: usize,
    out_entries: [*c]CTxHistoryEntry,
    max_entries: usize,
) c_int {
    if (@intFromPtr(response) == 0 or (@intFromPtr(out_entries) == 0 and max_entries != 0)) {
        return @intFromEnum(ElectrumResult.null_pointer);
    }
    const allocator = std.heap.page_allocator;
    const entries = electrum.parseHistoryResponse(allocator, response[0..response_len]) catch |err| return resultForError(err);
    defer allocator.free(entries);
    return copyList(CTxHistoryEntry, entries, out_entries, max_entries, struct {
        fn convert(entry: electrum.TxHistoryEntry) CTxHistoryEntry {
            return .{ .txid = entry.txid, .height = entry.height, .fee = entry.fee };
        }
    }.convert);
}

/// Parse a broadcast response to extract txid
/// Returns 0 on success (txid written to out_txid), negative on error
export fn electrum_parse_broadcast_response(
    response: [*c]const u8,
    response_len: usize,
    out_txid_hex: [*c]u8, // 64 bytes
) c_int {
    if (@intFromPtr(response) == 0 or @intFromPtr(out_txid_hex) == 0) {
        return @intFromEnum(ElectrumResult.null_pointer);
    }

    const resp = response[0..response_len];

    // Structural parse (F2): reject error responses first, require a
    // `result` that is exactly 64 lowercase-hex chars before writing a txid.
    const txid = electrum.parseBroadcastResponse(resp) catch |err| return resultForError(err);
    @memcpy(out_txid_hex[0..64], &txid);
    return @intFromEnum(ElectrumResult.success);
}

/// Parse a get_transaction response to extract raw tx hex
/// Returns length of raw tx hex, or negative error code
export fn electrum_parse_get_tx_response(
    response: [*c]const u8,
    response_len: usize,
    out_raw_tx_hex: [*c]u8,
    out_raw_tx_size: usize,
) c_int {
    if (@intFromPtr(response) == 0 or @intFromPtr(out_raw_tx_hex) == 0) {
        return @intFromEnum(ElectrumResult.null_pointer);
    }

    const resp = response[0..response_len];
    const allocator = std.heap.page_allocator;

    // Structural parse (F2): reject error responses first, require a
    // non-empty, even-length, lowercase-hex string `result`.
    const raw = electrum.parseTxResponse(allocator, resp) catch |err| return resultForError(err);
    defer allocator.free(raw);

    if (raw.len > out_raw_tx_size) {
        setLastError("Buffer too small for transaction");
        return @intFromEnum(ElectrumResult.buffer_too_small);
    }
    @memcpy(out_raw_tx_hex[0..raw.len], raw);
    return @intCast(raw.len);
}

/// Parse headers.subscribe response to get current height
/// Returns height, or negative error code
export fn electrum_parse_headers_response(
    response: [*c]const u8,
    response_len: usize,
) c_int {
    if (@intFromPtr(response) == 0) {
        return @intFromEnum(ElectrumResult.null_pointer);
    }

    const resp = response[0..response_len];

    // Structural parse (F2): reject error responses first, require an object
    // `result` with a non-negative integer `height` that fits in c_int.
    const height = electrum.parseHeadersResponse(resp) catch |err| return resultForError(err);
    // parseHeadersResponse guarantees height <= maxInt(c_int).
    return @intCast(height);
}

// =============================================================================
// Utility Functions
// =============================================================================

/// Get size of CUtxo struct
export fn electrum_utxo_size() usize {
    return @sizeOf(CUtxo);
}

/// Get size of CBalance struct
export fn electrum_balance_size() usize {
    return @sizeOf(CBalance);
}

/// Convert scripthash hex to bytes
export fn electrum_hex_to_scripthash(
    hex: [*c]const u8,
    out_scripthash: [*c]u8, // 32 bytes
) c_int {
    if (@intFromPtr(hex) == 0 or @intFromPtr(out_scripthash) == 0) {
        return @intFromEnum(ElectrumResult.null_pointer);
    }

    const scripthash = electrum.hexToScripthash(hex[0..64]) catch {
        setLastError("Invalid hex string");
        return @intFromEnum(ElectrumResult.invalid_scripthash);
    };

    @memcpy(out_scripthash[0..32], &scripthash);
    return @intFromEnum(ElectrumResult.success);
}

// =============================================================================
// Tests
// =============================================================================

test "scripthash computation" {
    var out: [64]u8 = undefined;
    const pubkey_hash = [_]u8{
        0x75, 0x1e, 0x76, 0xe8, 0x19, 0x91, 0x96, 0xd4,
        0x54, 0x94, 0x1c, 0x45, 0xd1, 0xb3, 0xa3, 0x23,
        0xf1, 0x43, 0x3b, 0xd6,
    };

    const result = electrum_scripthash_p2wpkh(&pubkey_hash, &out);
    try std.testing.expect(result == 0);
    try std.testing.expect(out.len == 64);
}

test "build balance request" {
    var request: [256]u8 = undefined;
    const scripthash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

    const len = electrum_build_get_balance_request(scripthash, 1, &request, 256);
    try std.testing.expect(len > 0);

    const req_str = request[0..@intCast(len)];
    try std.testing.expect(std.mem.indexOf(u8, req_str, "blockchain.scripthash.get_balance") != null);
}

test "parse balance response" {
    const response = "{\"jsonrpc\":\"2.0\",\"result\":{\"confirmed\":123456,\"unconfirmed\":-1000},\"id\":1}";
    var balance: CBalance = undefined;

    const result = electrum_parse_balance_response(response, response.len, &balance);
    try std.testing.expect(result == 0);
    try std.testing.expectEqual(@as(u64, 123456), balance.confirmed);
    try std.testing.expectEqual(@as(i64, -1000), balance.unconfirmed);
}

test "a list longer than the buffer is buffer_too_small, and can be counted" {
    const hash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const one = "{\"tx_hash\":\"" ++ hash ++ "\",\"tx_pos\":7,\"value\":42,\"height\":5}";
    const response = "{\"id\":1,\"result\":[" ++ one ++ "," ++ one ++ "," ++ one ++ "]}";
    inline for (.{
        .{ electrum_parse_listunspent_response, CUtxo },
        .{ electrum_parse_history_response, CTxHistoryEntry },
    }) |case| {
        const parse, const Entry = case;
        var out: [3]Entry = undefined;
        out[2].height = 99;
        try std.testing.expectEqual(@as(c_int, 3), parse(response, response.len, null, 0));
        try std.testing.expectEqual(@as(c_int, -4), parse(response, response.len, null, 1));
        try std.testing.expectEqual(@as(c_int, -3), parse(response, response.len, &out, 2));
        try std.testing.expectEqual(5, out[1].height);
        try std.testing.expectEqual(99, out[2].height);
        try std.testing.expectEqual(@as(c_int, -3), parse(response, response.len, &out, 0));
        try std.testing.expectEqual(@as(c_int, 3), parse(response, response.len, &out, 3));
        try std.testing.expectEqual(5, out[2].height);
    }
}

test "a server's error has a code and a message of its own" {
    const response = "{\"id\":1,\"error\":{\"code\":1,\"message\":\"busy\"}}";
    var utxos: [1]CUtxo = undefined;
    var history: [1]CTxHistoryEntry = undefined;
    var balance: CBalance = undefined;
    var text: [64]u8 = undefined;
    for ([_]c_int{
        electrum_parse_listunspent_response(response, response.len, &utxos, 1),
        electrum_parse_history_response(response, response.len, &history, 1),
        electrum_parse_balance_response(response, response.len, &balance),
        electrum_parse_broadcast_response(response, response.len, &text),
        electrum_parse_get_tx_response(response, response.len, &text, text.len),
        electrum_parse_headers_response(response, response.len),
    }) |code| try std.testing.expectEqual(@as(c_int, -6), code);
    const len = electrum_get_error(&text, text.len);
    try std.testing.expectEqualStrings("Server returned an error", text[0..len]);
}

/// FFI panic seal: convert any panic into an immediate abort() so it can never
/// unwind across the C ABI into the Rust host (which would be undefined behaviour).
fn ffiPanic(msg: []const u8, ret_addr: ?usize) noreturn {
    @branchHint(.cold);
    _ = ret_addr;
    std.debug.print("FATAL ZIG FFI PANIC: {s}\n", .{msg});
    std.process.abort();
}

/// Zig 0.16 panic interface: the root module must expose `pub const panic` as a
/// namespace. `std.debug.FullPanic` wraps `ffiPanic` and routes every safety
/// check (outOfBounds, unwrapNull, integerOverflow, …) into it. The previous
/// 3-arg `pub fn panic` form only worked via a deprecated 0.16 compat shim.
pub const panic = std.debug.FullPanic(ffiPanic);
