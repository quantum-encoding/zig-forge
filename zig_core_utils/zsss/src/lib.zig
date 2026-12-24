//! zsss Library - C-compatible FFI interface
//!
//! Provides Shamir Secret Sharing and Steganography functions
//! callable from C, Java (JNI), Kotlin, Swift, etc.
//!
//! Memory Management:
//! - All returned buffers must be freed with zsss_free()
//! - Input buffers are not modified or freed by library functions
//! - Static libraries are compiled with PIC for shared library linking

const std = @import("std");

/// FFI panic seal, same as simd_crypto_ffi's: convert any panic into an immediate abort so it
/// can never unwind across the C ABI into a host (undefined behaviour), and so the library
/// never pulls std.debug's self-unwinder — whose Darwin path references a private dyld symbol
/// (`__dyld_get_image_header_containing_address`) that iOS does not export, failing the link.
fn ffiPanic(msg: []const u8, ret_addr: ?usize) noreturn {
    @branchHint(.cold);
    _ = ret_addr;
    // std.debug.print, not std.c.write: the Linux archives link no libc and the Windows
    // fd type is a HANDLE, so a raw write(2) does not build there. The 0.17.0 iOS failure
    // (std.Io.Threaded NullFile has no `fd`) is fixed by the forge's patched toolchain
    // (scripts/patch-zig-0.17.sh), not here.
    std.debug.print("FATAL ZSSS FFI PANIC: {s}\n", .{msg});
    std.process.abort();
}

pub const panic = std.debug.FullPanic(ffiPanic);
const Allocator = std.mem.Allocator;

// Import core modules
const main = @import("main.zig");
const stego = @import("stego.zig");
const slip39 = @import("slip39.zig");
const ticket = @import("ticket.zig");

const SSS = main.SSS;
const Share = main.Share;

// =============================================================================
// Memory Management
// =============================================================================

/// Global allocator for FFI - uses page allocator for portability
/// (No libc dependency)
const ffi_allocator = std.heap.page_allocator;

/// Result buffer returned to caller
pub const ZsssBuffer = extern struct {
    data: ?[*]u8,
    len: usize,
    error_code: i32,
};

/// Error codes
pub const ZSSS_OK: i32 = 0;
pub const ZSSS_ERR_INVALID_INPUT: i32 = -1;
pub const ZSSS_ERR_THRESHOLD_TOO_LOW: i32 = -2;
pub const ZSSS_ERR_THRESHOLD_EXCEEDS_SHARES: i32 = -3;
pub const ZSSS_ERR_TOO_MANY_SHARES: i32 = -4;
pub const ZSSS_ERR_EMPTY_SECRET: i32 = -5;
pub const ZSSS_ERR_NO_SHARES: i32 = -6;
pub const ZSSS_ERR_INSUFFICIENT_SHARES: i32 = -7;
pub const ZSSS_ERR_CHECKSUM_MISMATCH: i32 = -8;
pub const ZSSS_ERR_SECRET_VERIFICATION_FAILED: i32 = -9;
pub const ZSSS_ERR_OUT_OF_MEMORY: i32 = -10;
pub const ZSSS_ERR_IMAGE_TOO_SMALL: i32 = -11;
pub const ZSSS_ERR_INVALID_PNG: i32 = -12;
pub const ZSSS_ERR_INVALID_MAGIC: i32 = -13;
pub const ZSSS_ERR_DECRYPTION_FAILED: i32 = -14;
pub const ZSSS_ERR_INVALID_PASSWORD: i32 = -15;
pub const ZSSS_ERR_TICKET_NOT_FOUND: i32 = -16;
pub const ZSSS_ERR_TICKET_EXPIRED: i32 = -17;
pub const ZSSS_ERR_TICKET_INVALID: i32 = -18;
pub const ZSSS_ERR_LAYER_OCCUPIED: i32 = -19;
// SLIP-39 specific codes. Appended rather than reusing the generic codes so
// callers can tell a malformed mnemonic from an inconsistent share set.
pub const ZSSS_ERR_SLIP39_INVALID_MNEMONIC: i32 = -20;
pub const ZSSS_ERR_SLIP39_INVALID_SHARE_SET: i32 = -21;
pub const ZSSS_ERR_SLIP39_INVALID_DIGEST: i32 = -22;
pub const ZSSS_ERR_SLIP39_INVALID_CONFIG: i32 = -23;
pub const ZSSS_ERR_SLIP39_INVALID_PASSPHRASE: i32 = -24;
// Stego codes added 2026-10-11 (crypto test campaign, track E E-4): until then every
// zsss_stego_extract failure read as INVALID_MAGIC and every zsss_stego_embed failure as
// IMAGE_TOO_SMALL. Appended so existing numeric values stay stable for C/Rust/Swift callers.
pub const ZSSS_ERR_PNG_UNSUPPORTED: i32 = -25;
pub const ZSSS_ERR_PNG_CRC_MISMATCH: i32 = -26;
pub const ZSSS_ERR_PNG_TOO_LARGE: i32 = -27;
pub const ZSSS_ERR_STEGO_CORRUPTED: i32 = -28;
pub const ZSSS_ERR_RANDOM_FAILURE: i32 = -29;
// Native share format version 2 (zsss_split / zsss_combine).
/// A version-1 share: an older format this library no longer reads. The backup must be re-made.
pub const ZSSS_ERR_UNSUPPORTED_FORMAT_VERSION: i32 = -30;
pub const ZSSS_ERR_SHARE_SET_MISMATCH: i32 = -31;
/// A share whose version byte is neither 1 nor 2: corrupt, or from a newer zsss.
pub const ZSSS_ERR_UNKNOWN_SHARE_VERSION: i32 = -32;
/// The ticket is signed, but for another event than the caller asked about
pub const ZSSS_ERR_TICKET_OTHER_EVENT: i32 = -33;
pub const ZSSS_ERR_UNKNOWN: i32 = -99;

/// The `[len: u32 LE][bytes]` frames zsss_split and zsss_slip39_generate emit. `next` returns
/// null at the end of the buffer and error.MalformedFrames for a length running past the end
/// or trailing bytes too short to be a length prefix, so a buffer is accepted only when its
/// frames consume it exactly and no frame is ever built from bytes outside it.
const FrameReader = struct {
    data: []const u8,
    pos: usize = 0,

    fn next(self: *FrameReader) error{MalformedFrames}!?[]const u8 {
        if (self.pos == self.data.len) return null;
        if (self.data.len - self.pos < 4) return error.MalformedFrames;
        const len = std.mem.readInt(u32, self.data[self.pos..][0..4], .little);
        self.pos += 4;
        // Compare against what remains, never `pos + len`: on a 32-bit target the sum
        // wraps for a length near 2^32 and the frame would be read past the end.
        if (len > self.data.len - self.pos) return error.MalformedFrames;
        const frame = self.data[self.pos..][0..len];
        self.pos += len;
        return frame;
    }
};

/// The caller's `ptr[0..len]`, or null for a NULL pointer with a non-zero length: a caller
/// bug the C prototypes cannot exclude, refused with ZSSS_ERR_INVALID_INPUT rather than
/// dereferenced. NULL with length 0 is the empty slice.
fn borrow(ptr: ?[*]const u8, len: usize) ?[]const u8 {
    if (len == 0) return &.{};
    return (ptr orelse return null)[0..len];
}

/// An optional input (passphrase, password, seat, tier): NULL with length 0 is "absent",
/// NULL with a length is error.NullWithLength (never read as absent), anything else the slice.
fn borrowOptional(ptr: ?[*]const u8, len: usize) error{NullWithLength}!?[]const u8 {
    const p = ptr orelse return if (len == 0) null else error.NullWithLength;
    return p[0..len];
}

const invalid_input: ZsssBuffer = .{ .data = null, .len = 0, .error_code = ZSSS_ERR_INVALID_INPUT };

/// Free a buffer returned by zsss functions. The buffer is wiped first: it may hold a
/// secret, a Shamir share or SLIP-39 mnemonics. secureZero is a volatile store; a plain
/// @memset before free is a dead store the optimiser is free to drop.
export fn zsss_free(buf: ZsssBuffer) void {
    if (buf.data) |ptr| {
        const slice = ptr[0..buf.len];
        std.crypto.secureZero(u8, slice);
        ffi_allocator.free(slice);
    }
}

/// Get library version string
export fn zsss_version() [*:0]const u8 {
    return "0.1.0";
}

// =============================================================================
// Shamir Secret Sharing
// =============================================================================

/// zsss_split's work on any allocator: split the secret, then serialise every share into one
/// buffer of `[len: u32 LE][share]` frames. Every intermediate share is wiped before it is
/// freed, including on a failure part-way through.
fn splitFramed(allocator: Allocator, secret: []const u8, threshold: u8, num_shares: u8) ![]u8 {
    const shares = try SSS.split(allocator, secret, threshold, num_shares);
    defer {
        for (shares) |*share| share.deinit(allocator);
        allocator.free(shares);
    }

    // Only serialized[0..filled] has been allocated.
    const serialized = try allocator.alloc([]u8, shares.len);
    var filled: usize = 0;
    defer {
        for (serialized[0..filled]) |bytes| {
            std.crypto.secureZero(u8, bytes);
            allocator.free(bytes);
        }
        allocator.free(serialized);
    }
    var total_size: usize = 0;
    for (shares, serialized) |*share, *slot| {
        slot.* = try share.serialize(allocator);
        filled += 1;
        total_size += 4 + slot.len; // 4 bytes for length prefix
    }

    const output = try allocator.alloc(u8, total_size);
    var pos: usize = 0;
    for (serialized) |bytes| {
        std.mem.writeInt(u32, output[pos..][0..4], @intCast(bytes.len), .little);
        pos += 4;
        @memcpy(output[pos..][0..bytes.len], bytes);
        pos += bytes.len;
    }
    return output;
}

/// Split a secret into n shares with threshold k
/// Returns array of serialized shares concatenated with length prefixes
/// Format: [len1:u32][share1][len2:u32][share2]...
export fn zsss_split(
    secret_ptr: ?[*]const u8,
    secret_len: usize,
    threshold: u8,
    num_shares: u8,
) ZsssBuffer {
    if (secret_len == 0) {
        return .{ .data = null, .len = 0, .error_code = ZSSS_ERR_EMPTY_SECRET };
    }
    const secret = borrow(secret_ptr, secret_len) orelse return invalid_input;

    const output = splitFramed(ffi_allocator, secret, threshold, num_shares) catch |err| {
        // Threshold and count errors share the generic code; specific ones would need
        // matching against SSS.split's inferred error set.
        const code = switch (err) {
            error.OutOfMemory => ZSSS_ERR_OUT_OF_MEMORY,
            error.RandomFailure => ZSSS_ERR_RANDOM_FAILURE,
            else => ZSSS_ERR_INVALID_INPUT,
        };
        return .{ .data = null, .len = 0, .error_code = code };
    };
    return .{ .data = output.ptr, .len = output.len, .error_code = ZSSS_OK };
}

/// Combine shares to recover secret
/// shares_ptr: concatenated length-prefixed shares (same format as zsss_split output)
export fn zsss_combine(
    shares_ptr: ?[*]const u8,
    shares_len: usize,
) ZsssBuffer {
    if (shares_len == 0) {
        return .{ .data = null, .len = 0, .error_code = ZSSS_ERR_NO_SHARES };
    }

    const shares_data = borrow(shares_ptr, shares_len) orelse return invalid_input;

    // Parse length-prefixed shares
    var shares_list: std.ArrayList(Share) = .empty;
    defer {
        for (shares_list.items) |*s| {
            s.deinit(ffi_allocator);
        }
        shares_list.deinit(ffi_allocator);
    }

    // A version-1 share anywhere in the set is reported as such before any other share is
    // judged, so an old backup always gets the "re-make it" answer, never a CRC error.
    var scan = FrameReader{ .data = shares_data };
    while (scan.next() catch return .{ .data = null, .len = 0, .error_code = ZSSS_ERR_INVALID_INPUT }) |frame| {
        if (main.isLegacyShare(frame)) {
            return .{ .data = null, .len = 0, .error_code = ZSSS_ERR_UNSUPPORTED_FORMAT_VERSION };
        }
    }

    var frames = FrameReader{ .data = shares_data };
    while (frames.next() catch return .{ .data = null, .len = 0, .error_code = ZSSS_ERR_INVALID_INPUT }) |frame| {
        var share = Share.deserialize(ffi_allocator, frame) catch |err| {
            const code = switch (err) {
                error.LegacyShareFormat => ZSSS_ERR_UNSUPPORTED_FORMAT_VERSION,
                error.UnsupportedVersion => ZSSS_ERR_UNKNOWN_SHARE_VERSION,
                error.OutOfMemory => ZSSS_ERR_OUT_OF_MEMORY,
                error.ShareTooShort, error.ChecksumMismatch => ZSSS_ERR_CHECKSUM_MISMATCH,
            };
            return .{ .data = null, .len = 0, .error_code = code };
        };
        shares_list.append(ffi_allocator, share) catch {
            share.deinit(ffi_allocator);
            return .{ .data = null, .len = 0, .error_code = ZSSS_ERR_OUT_OF_MEMORY };
        };
    }

    if (shares_list.items.len == 0) {
        return .{ .data = null, .len = 0, .error_code = ZSSS_ERR_NO_SHARES };
    }

    const secret = SSS.combine(ffi_allocator, shares_list.items) catch |err| {
        return .{ .data = null, .len = 0, .error_code = combineErrorCode(err) };
    };

    return .{ .data = secret.ptr, .len = secret.len, .error_code = ZSSS_OK };
}

/// The code zsss_combine reports for each SSS.combine refusal.
fn combineErrorCode(err: anyerror) i32 {
    return switch (err) {
        error.NoShares, error.InsufficientShares => ZSSS_ERR_INSUFFICIENT_SHARES,
        // Not one split: different set identifiers, parameters, lengths, or a repeated index.
        error.SetIdMismatch,
        error.ThresholdMismatch,
        error.DataLengthMismatch,
        error.DuplicateShareIndex,
        => ZSSS_ERR_SHARE_SET_MISMATCH,
        // One split, but a share is corrupt: the digest or an extra share disagrees.
        error.SecretVerificationFailed, error.InconsistentShares => ZSSS_ERR_SECRET_VERIFICATION_FAILED,
        error.OutOfMemory => ZSSS_ERR_OUT_OF_MEMORY,
        else => ZSSS_ERR_UNKNOWN,
    };
}

// =============================================================================
// SLIP-0039 (interoperable mnemonic shares)
// =============================================================================
//
// These are separate entry points from zsss_split/zsss_combine above, which
// implement a different (zsss-native binary) scheme and keep their existing
// signatures and behaviour.

fn slip39ErrorCode(err: anyerror) i32 {
    return switch (err) {
        slip39.Error.UnknownWord,
        slip39.Error.MnemonicTooShort,
        slip39.Error.InvalidChecksum,
        slip39.Error.InvalidPadding,
        slip39.Error.GroupThresholdExceedsCount,
        => ZSSS_ERR_SLIP39_INVALID_MNEMONIC,

        slip39.Error.MismatchedShareParameters,
        slip39.Error.MismatchedMemberThreshold,
        slip39.Error.DuplicateMemberIndex,
        slip39.Error.DuplicateGroupIndex,
        slip39.Error.WrongNumberOfGroups,
        slip39.Error.WrongNumberOfShares,
        slip39.Error.InvalidShareValueLength,
        slip39.Error.EmptyShareSet,
        => ZSSS_ERR_SLIP39_INVALID_SHARE_SET,

        slip39.Error.InvalidDigest => ZSSS_ERR_SLIP39_INVALID_DIGEST,
        slip39.Error.InvalidPassphrase => ZSSS_ERR_SLIP39_INVALID_PASSPHRASE,

        slip39.Error.InvalidMasterSecretLength,
        slip39.Error.InvalidThreshold,
        slip39.Error.ThresholdOneWithMultipleMembers,
        slip39.Error.InvalidGroupConfiguration,
        => ZSSS_ERR_SLIP39_INVALID_CONFIG,

        error.OutOfMemory => ZSSS_ERR_OUT_OF_MEMORY,
        else => ZSSS_ERR_UNKNOWN,
    };
}

/// Pack a list of byte slices into the same length-prefixed framing that
/// zsss_split uses: [len1:u32 LE][bytes1][len2:u32 LE][bytes2]...
fn packFrames(items: []const []const u8) !ZsssBuffer {
    var total: usize = 0;
    for (items) |item| total += 4 + item.len;

    const output = try ffi_allocator.alloc(u8, total);
    var pos: usize = 0;
    for (items) |item| {
        std.mem.writeInt(u32, output[pos..][0..4], @intCast(item.len), .little);
        pos += 4;
        @memcpy(output[pos..][0..item.len], item);
        pos += item.len;
    }
    return .{ .data = output.ptr, .len = output.len, .error_code = ZSSS_OK };
}

/// Split a master secret into SLIP-0039 mnemonic shares.
///
/// group_specs points at `group_count` pairs of bytes
/// (member_threshold, member_count), one pair per group.
/// iteration_exponent must be 0-15; total PBKDF2 iterations are 10000 << e.
///
/// Returns the mnemonics as length-prefixed UTF-8 strings in the same framing
/// as zsss_split, ordered group 0 members first. Free with zsss_free().
export fn zsss_slip39_generate(
    secret_ptr: ?[*]const u8,
    secret_len: usize,
    group_threshold: u8,
    group_specs_ptr: ?[*]const u8,
    group_count: usize,
    passphrase_ptr: ?[*]const u8,
    passphrase_len: usize,
    iteration_exponent: u8,
    extendable: bool,
) ZsssBuffer {
    if (secret_len == 0) {
        return .{ .data = null, .len = 0, .error_code = ZSSS_ERR_EMPTY_SECRET };
    }
    const secret = borrow(secret_ptr, secret_len) orelse return invalid_input;
    // NULL with a length is a caller bug, not the empty passphrase: the shares would be
    // encrypted under "" while the caller believes they carry a passphrase.
    const passphrase = (borrowOptional(passphrase_ptr, passphrase_len) catch return invalid_input) orelse "";
    if (group_count == 0 or group_count > slip39.MAX_SHARE_COUNT or iteration_exponent > 15) {
        return .{ .data = null, .len = 0, .error_code = ZSSS_ERR_SLIP39_INVALID_CONFIG };
    }
    const spec_bytes = borrow(group_specs_ptr, group_count * 2) orelse return invalid_input;

    const groups = ffi_allocator.alloc(slip39.GroupSpec, group_count) catch {
        return .{ .data = null, .len = 0, .error_code = ZSSS_ERR_OUT_OF_MEMORY };
    };
    defer ffi_allocator.free(groups);
    for (groups, 0..) |*g, i| {
        g.* = .{ .member_threshold = spec_bytes[i * 2], .member_count = spec_bytes[i * 2 + 1] };
    }

    const mnemonics = slip39.generateMnemonics(ffi_allocator, secret, .{
        .group_threshold = group_threshold,
        .groups = groups,
        .passphrase = passphrase,
        .extendable = extendable,
        .iteration_exponent = @intCast(iteration_exponent),
    }) catch |err| {
        return .{ .data = null, .len = 0, .error_code = slip39ErrorCode(err) };
    };
    // freeMnemonics zeroizes each mnemonic: they are the shares themselves.
    defer slip39.freeMnemonics(ffi_allocator, mnemonics);

    return packFrames(@ptrCast(mnemonics)) catch
        .{ .data = null, .len = 0, .error_code = ZSSS_ERR_OUT_OF_MEMORY };
}

/// Recover a master secret from SLIP-0039 mnemonics.
///
/// mnemonics_ptr holds length-prefixed UTF-8 mnemonic strings in the same
/// framing that zsss_slip39_generate produces. Free the result with zsss_free().
///
/// There is no way to verify the passphrase (spec: "Passphrase verification"):
/// a wrong passphrase returns a different master secret, not an error.
export fn zsss_slip39_combine(
    mnemonics_ptr: ?[*]const u8,
    mnemonics_len: usize,
    passphrase_ptr: ?[*]const u8,
    passphrase_len: usize,
) ZsssBuffer {
    if (mnemonics_len == 0) {
        return .{ .data = null, .len = 0, .error_code = ZSSS_ERR_NO_SHARES };
    }
    const data = borrow(mnemonics_ptr, mnemonics_len) orelse return invalid_input;

    // As in zsss_slip39_generate: NULL with a length is not "".
    const passphrase = (borrowOptional(passphrase_ptr, passphrase_len) catch return invalid_input) orelse "";

    var mnemonics: std.ArrayList([]const u8) = .empty;
    defer mnemonics.deinit(ffi_allocator);

    var frames = FrameReader{ .data = data };
    while (frames.next() catch return .{ .data = null, .len = 0, .error_code = ZSSS_ERR_INVALID_INPUT }) |frame| {
        mnemonics.append(ffi_allocator, frame) catch {
            return .{ .data = null, .len = 0, .error_code = ZSSS_ERR_OUT_OF_MEMORY };
        };
    }

    if (mnemonics.items.len == 0) {
        return .{ .data = null, .len = 0, .error_code = ZSSS_ERR_NO_SHARES };
    }

    const secret = slip39.combineMnemonics(ffi_allocator, mnemonics.items, passphrase) catch |err| {
        return .{ .data = null, .len = 0, .error_code = slip39ErrorCode(err) };
    };

    return .{ .data = secret.ptr, .len = secret.len, .error_code = ZSSS_OK };
}

// =============================================================================
// Steganography
// =============================================================================

/// One code per distinct stego failure, shared by the picture and ticket functions.
fn stegoErrorCode(err: anyerror) i32 {
    return switch (err) {
        stego.StegoError.ImageTooSmall => ZSSS_ERR_IMAGE_TOO_SMALL,
        stego.StegoError.InvalidMagic => ZSSS_ERR_INVALID_MAGIC,
        stego.StegoError.DecryptionFailed => ZSSS_ERR_DECRYPTION_FAILED,
        stego.StegoError.InvalidPassword => ZSSS_ERR_INVALID_PASSWORD,
        stego.StegoError.InvalidPng,
        stego.StegoError.PngDecompressError,
        stego.StegoError.PngCompressError,
        => ZSSS_ERR_INVALID_PNG,
        stego.StegoError.UnsupportedPng => ZSSS_ERR_PNG_UNSUPPORTED,
        stego.StegoError.PngCrcMismatch => ZSSS_ERR_PNG_CRC_MISMATCH,
        stego.StegoError.ImageTooLarge => ZSSS_ERR_PNG_TOO_LARGE,
        stego.StegoError.LayerOccupied => ZSSS_ERR_LAYER_OCCUPIED,
        stego.StegoError.UnsupportedVersion,
        stego.StegoError.CorruptedData,
        => ZSSS_ERR_STEGO_CORRUPTED,
        error.OutOfMemory => ZSSS_ERR_OUT_OF_MEMORY,
        error.RandomFailure => ZSSS_ERR_RANDOM_FAILURE,
        error.InvalidTicketField => ZSSS_ERR_INVALID_INPUT,
        else => ZSSS_ERR_UNKNOWN,
    };
}

/// -1 is the whole image and 0-255 a layer. Anything else is refused: taken for
/// the whole image, it would go over every layer.
fn layerOf(layer_slot: i16) error{NoSuchLayer}!?u8 {
    if (layer_slot == -1) return null;
    return std.math.cast(u8, layer_slot) orelse error.NoSuchLayer;
}

/// Embed data into a PNG image
/// password can be null (with length 0) for no encryption; NULL with a length is refused,
/// since reading it as "no password" would embed the data unencrypted
/// layer_slot: -1 for default (all pixels), 0-255 for specific layer
export fn zsss_stego_embed(
    png_ptr: ?[*]const u8,
    png_len: usize,
    data_ptr: ?[*]const u8,
    data_len: usize,
    password_ptr: ?[*]const u8,
    password_len: usize,
    layer_slot: i16,
) ZsssBuffer {
    if (png_len == 0 or data_len == 0) {
        return .{ .data = null, .len = 0, .error_code = ZSSS_ERR_INVALID_INPUT };
    }

    const png_data = borrow(png_ptr, png_len) orelse return invalid_input;
    const secret_data = borrow(data_ptr, data_len) orelse return invalid_input;
    const password = borrowOptional(password_ptr, password_len) catch return invalid_input;
    const layer = layerOf(layer_slot) catch return invalid_input;

    const output = stego.embedInPngWithLayer(
        ffi_allocator,
        png_data,
        secret_data,
        password,
        layer,
    ) catch |err| {
        return .{ .data = null, .len = 0, .error_code = stegoErrorCode(err) };
    };

    return .{ .data = output.ptr, .len = output.len, .error_code = ZSSS_OK };
}

/// Extract data from a PNG image
/// password can be null (with length 0) if data was not encrypted; NULL with a length is refused
/// layer_slot: -1 for default (all pixels), 0-255 for specific layer
export fn zsss_stego_extract(
    png_ptr: ?[*]const u8,
    png_len: usize,
    password_ptr: ?[*]const u8,
    password_len: usize,
    layer_slot: i16,
) ZsssBuffer {
    if (png_len == 0) {
        return .{ .data = null, .len = 0, .error_code = ZSSS_ERR_INVALID_INPUT };
    }

    const png_data = borrow(png_ptr, png_len) orelse return invalid_input;
    const password = borrowOptional(password_ptr, password_len) catch return invalid_input;
    const layer = layerOf(layer_slot) catch return invalid_input;

    const output = stego.extractFromPngWithLayer(
        ffi_allocator,
        png_data,
        password,
        layer,
    ) catch |err| {
        return .{ .data = null, .len = 0, .error_code = stegoErrorCode(err) };
    };

    return .{ .data = output.ptr, .len = output.len, .error_code = ZSSS_OK };
}

// =============================================================================
// Event Tickets
// =============================================================================

/// What a ticket says. The strings are the caller's, for zsss_ticket_info_free.
pub const ZsssTicketInfo = extern struct {
    event_id: ?[*]u8 = null,
    event_id_len: usize = 0,
    ticket_id: ?[*]u8 = null,
    ticket_id_len: usize = 0,
    seat: ?[*]u8 = null,
    seat_len: usize = 0,
    tier: ?[*]u8 = null,
    tier_len: usize = 0,
    issued_at: i64 = 0,
    /// 0 without an expiry.
    expires_at: i64 = 0,
    layer: u8 = 0,
};

fn borrowKey(ptr: ?[*]const u8) ?[32]u8 {
    return (ptr orelse return null)[0..32].*;
}

/// Make an organizer's key pair: 32 secret bytes and the 32-byte public key.
export fn zsss_ticket_keygen(secret_out: ?[*]u8, public_out: ?[*]u8) i32 {
    const secret = secret_out orelse return ZSSS_ERR_INVALID_INPUT;
    const public = public_out orelse return ZSSS_ERR_INVALID_INPUT;
    var seed = ticket.generateSeed() catch return ZSSS_ERR_RANDOM_FAILURE;
    defer std.crypto.secureZero(u8, &seed);
    public[0..32].* = ticket.publicKey(seed) catch return ZSSS_ERR_UNKNOWN;
    secret[0..32].* = seed;
    return ZSSS_OK;
}

/// The public key of an organizer's secret key.
export fn zsss_ticket_public_key(secret_ptr: ?[*]const u8, public_out: ?[*]u8) i32 {
    const public = public_out orelse return ZSSS_ERR_INVALID_INPUT;
    var seed = borrowKey(secret_ptr) orelse return ZSSS_ERR_INVALID_INPUT;
    defer std.crypto.secureZero(u8, &seed);
    public[0..32].* = ticket.publicKey(seed) catch return ZSSS_ERR_UNKNOWN;
    return ZSSS_OK;
}

/// Sign one ticket with a new random ID and hide it in a layer of a PNG image.
export fn zsss_ticket_issue(
    png_ptr: ?[*]const u8,
    png_len: usize,
    secret_ptr: ?[*]const u8,
    event_id_ptr: ?[*]const u8,
    event_id_len: usize,
    password_ptr: ?[*]const u8,
    password_len: usize,
    layer: u8,
    seat_ptr: ?[*]const u8,
    seat_len: usize,
    tier_ptr: ?[*]const u8,
    tier_len: usize,
    issued_at: i64,
    expires_at: i64,
) ZsssBuffer {
    if (png_len == 0 or event_id_len == 0 or password_len == 0) return invalid_input;
    const png_data = borrow(png_ptr, png_len) orelse return invalid_input;
    const event_id = borrow(event_id_ptr, event_id_len) orelse return invalid_input;
    const password = borrow(password_ptr, password_len) orelse return invalid_input;
    const seat = borrowOptional(seat_ptr, seat_len) catch return invalid_input;
    const tier = borrowOptional(tier_ptr, tier_len) catch return invalid_input;
    if (expires_at != 0 and expires_at <= issued_at) return invalid_input;
    var seed = borrowKey(secret_ptr) orelse return invalid_input;
    defer std.crypto.secureZero(u8, &seed);

    const ticket_id = ticket.generateTicketId() catch |err| {
        return .{ .data = null, .len = 0, .error_code = stegoErrorCode(err) };
    };
    const output = ticket.issue(ffi_allocator, png_data, seed, &.{.{
        .ticket = .{
            .event_id = event_id,
            .ticket_id = &ticket_id,
            .issued_at = issued_at,
            .seat = seat,
            .tier = tier,
            .expires_at = if (expires_at == 0) null else expires_at,
        },
        .password = password,
        .layer = layer,
    }}) catch |err| {
        return .{ .data = null, .len = 0, .error_code = stegoErrorCode(err) };
    };
    return .{ .data = output.ptr, .len = output.len, .error_code = ZSSS_OK };
}

/// Find the ticket a password opens and check it against the organizer's public key, an
/// event (NULL with length 0: any) and the time. Only ZSSS_OK lets someone in.
/// `out_info` says what the ticket says when the organizer signed it, whatever the answer;
/// otherwise it is empty.
export fn zsss_ticket_verify(
    png_ptr: ?[*]const u8,
    png_len: usize,
    password_ptr: ?[*]const u8,
    password_len: usize,
    organizer_ptr: ?[*]const u8,
    event_id_ptr: ?[*]const u8,
    event_id_len: usize,
    now: i64,
    maybe_out_info: ?*ZsssTicketInfo,
) i32 {
    const out_info = maybe_out_info orelse return ZSSS_ERR_INVALID_INPUT;
    out_info.* = .{};
    if (png_len == 0 or password_len == 0) return ZSSS_ERR_INVALID_INPUT;
    const png_data = borrow(png_ptr, png_len) orelse return ZSSS_ERR_INVALID_INPUT;
    const password = borrow(password_ptr, password_len) orelse return ZSSS_ERR_INVALID_INPUT;
    const organizer = borrowKey(organizer_ptr) orelse return ZSSS_ERR_INVALID_INPUT;
    const event_id = borrowOptional(event_id_ptr, event_id_len) catch return ZSSS_ERR_INVALID_INPUT;

    const check: ticket.Check = .{ .organizer = organizer, .now = now, .event_id = event_id };
    var found = (ticket.find(ffi_allocator, png_data, password, check) catch |err| return stegoErrorCode(err)) orelse
        return ZSSS_ERR_TICKET_NOT_FOUND;
    defer found.deinit(ffi_allocator);
    const verdict = found.verdict.?;
    if (verdict == .not_signed) return ZSSS_ERR_TICKET_INVALID;
    fillInfo(out_info, &found) catch {
        zsss_ticket_info_free(out_info);
        return ZSSS_ERR_OUT_OF_MEMORY;
    };
    return switch (verdict) {
        .valid => ZSSS_OK,
        .expired => ZSSS_ERR_TICKET_EXPIRED,
        .other_event => ZSSS_ERR_TICKET_OTHER_EVENT,
        .not_signed => unreachable,
    };
}

/// What the ticket a password opens says, for showing it to its holder. Nothing is checked:
/// anyone can write a ticket that says this.
export fn zsss_ticket_read(
    png_ptr: ?[*]const u8,
    png_len: usize,
    password_ptr: ?[*]const u8,
    password_len: usize,
    maybe_out_info: ?*ZsssTicketInfo,
) i32 {
    const out_info = maybe_out_info orelse return ZSSS_ERR_INVALID_INPUT;
    out_info.* = .{};
    if (png_len == 0 or password_len == 0) return ZSSS_ERR_INVALID_INPUT;
    const png_data = borrow(png_ptr, png_len) orelse return ZSSS_ERR_INVALID_INPUT;
    const password = borrow(password_ptr, password_len) orelse return ZSSS_ERR_INVALID_INPUT;
    var found = (ticket.find(ffi_allocator, png_data, password, null) catch |err| return stegoErrorCode(err)) orelse
        return ZSSS_ERR_TICKET_NOT_FOUND;
    defer found.deinit(ffi_allocator);
    fillInfo(out_info, &found) catch {
        zsss_ticket_info_free(out_info);
        return ZSSS_ERR_OUT_OF_MEMORY;
    };
    return ZSSS_OK;
}

fn fillInfo(info: *ZsssTicketInfo, found: *const ticket.Found) !void {
    const t = &found.parsed.ticket;
    info.issued_at = t.issued_at;
    info.expires_at = t.expires_at orelse 0;
    info.layer = found.layer;
    info.event_id = (try ffi_allocator.dupe(u8, t.event_id)).ptr;
    info.event_id_len = t.event_id.len;
    info.ticket_id = (try ffi_allocator.dupe(u8, t.ticket_id)).ptr;
    info.ticket_id_len = t.ticket_id.len;
    if (t.seat) |seat| {
        info.seat = (try ffi_allocator.dupe(u8, seat)).ptr;
        info.seat_len = seat.len;
    }
    if (t.tier) |tier| {
        info.tier = (try ffi_allocator.dupe(u8, tier)).ptr;
        info.tier_len = tier.len;
    }
}

/// Free a ticket's strings and empty it. NULL is a no-op.
export fn zsss_ticket_info_free(maybe_info: ?*ZsssTicketInfo) void {
    const info = maybe_info orelse return;
    if (info.event_id) |p| ffi_allocator.free(p[0..info.event_id_len]);
    if (info.ticket_id) |p| ffi_allocator.free(p[0..info.ticket_id_len]);
    if (info.seat) |p| ffi_allocator.free(p[0..info.seat_len]);
    if (info.tier) |p| ffi_allocator.free(p[0..info.tier_len]);
    info.* = .{};
}

/// The number of layers of an image (256), or 0 for an empty or unreadable one.
/// bytes_per_ticket (may be NULL) receives the bytes of ticket text each layer holds.
export fn zsss_ticket_capacity(
    png_ptr: ?[*]const u8,
    png_len: usize,
    bytes_per_ticket: ?*usize,
) i32 {
    if (bytes_per_ticket) |out| out.* = 0;
    if (png_len == 0) return 0;
    const png_data = borrow(png_ptr, png_len) orelse return 0;
    const room = stego.layerRoom(png_data) catch return 0;
    if (bytes_per_ticket) |out| out.* = room;
    return ticket.MAX_TICKETS_PER_IMAGE;
}

// =============================================================================
// Utility Functions
// =============================================================================

/// Get error message for error code
export fn zsss_error_message(error_code: i32) [*:0]const u8 {
    return switch (error_code) {
        ZSSS_OK => "Success",
        ZSSS_ERR_INVALID_INPUT => "Invalid input",
        ZSSS_ERR_THRESHOLD_TOO_LOW => "Threshold too low (minimum 2)",
        ZSSS_ERR_THRESHOLD_EXCEEDS_SHARES => "Threshold exceeds number of shares",
        ZSSS_ERR_TOO_MANY_SHARES => "Too many shares (maximum 255)",
        ZSSS_ERR_EMPTY_SECRET => "Empty secret",
        ZSSS_ERR_NO_SHARES => "No shares provided",
        ZSSS_ERR_INSUFFICIENT_SHARES => "Insufficient shares to recover secret",
        ZSSS_ERR_CHECKSUM_MISMATCH => "Share checksum mismatch (corrupted)",
        ZSSS_ERR_SECRET_VERIFICATION_FAILED => "Secret verification failed",
        ZSSS_ERR_OUT_OF_MEMORY => "Out of memory",
        ZSSS_ERR_IMAGE_TOO_SMALL => "Image too small for data",
        ZSSS_ERR_INVALID_PNG => "Invalid PNG image",
        ZSSS_ERR_INVALID_MAGIC => "No hidden data found",
        ZSSS_ERR_DECRYPTION_FAILED => "Decryption failed (wrong password)",
        ZSSS_ERR_INVALID_PASSWORD => "Password required but not provided",
        ZSSS_ERR_TICKET_NOT_FOUND => "No ticket found for this password",
        ZSSS_ERR_TICKET_EXPIRED => "Ticket has expired",
        ZSSS_ERR_TICKET_INVALID => "Ticket is not signed by this organizer",
        ZSSS_ERR_LAYER_OCCUPIED => "The image already holds hidden data that this would destroy",
        ZSSS_ERR_SLIP39_INVALID_MNEMONIC => "Invalid SLIP-39 mnemonic (word, length, checksum or padding)",
        ZSSS_ERR_SLIP39_INVALID_SHARE_SET => "Invalid SLIP-39 share set (mismatched or wrong number of shares)",
        ZSSS_ERR_SLIP39_INVALID_DIGEST => "SLIP-39 digest check failed (shares do not belong to one secret)",
        ZSSS_ERR_SLIP39_INVALID_CONFIG => "Invalid SLIP-39 configuration (secret length, threshold or groups)",
        ZSSS_ERR_SLIP39_INVALID_PASSPHRASE => "SLIP-39 passphrase must be printable ASCII (32-126)",
        ZSSS_ERR_PNG_UNSUPPORTED => "Unsupported PNG (needs 8-bit samples, no interlace; indexed images cannot carry data)",
        ZSSS_ERR_PNG_CRC_MISMATCH => "PNG integrity check failed (chunk CRC or zlib Adler-32)",
        ZSSS_ERR_PNG_TOO_LARGE => "PNG exceeds the decode budget (16 megapixels, 65536 px per side)",
        ZSSS_ERR_STEGO_CORRUPTED => "Hidden data header is corrupt or from an unsupported version",
        ZSSS_ERR_RANDOM_FAILURE => "System random number source failed",
        ZSSS_ERR_UNSUPPORTED_FORMAT_VERSION => "Share is in an older zsss format (version 1) that this library no longer reads; the backup must be re-made",
        ZSSS_ERR_SHARE_SET_MISMATCH => "Shares do not form one set (different splits, parameters or a repeated index)",
        ZSSS_ERR_UNKNOWN_SHARE_VERSION => "Share format version not recognised (corrupt, or written by a newer zsss)",
        ZSSS_ERR_TICKET_OTHER_EVENT => "Ticket is for another event",
        else => "Unknown error",
    };
}

/// Does nothing: the library has no global state to set up. Kept for the C ABI; safe to call
/// any number of times from any thread, and the other entry points never depend on it.
export fn zsss_init() void {}

// =============================================================================
// Tests
// =============================================================================

test "zsss_split's framing frees exactly what it allocated when any allocation fails" {
    const run = struct {
        fn run(allocator: Allocator) !void {
            const out = try splitFramed(allocator, "framed allocation-failure secret", 3, 5);
            defer {
                std.crypto.secureZero(u8, out);
                allocator.free(out);
            }
            var frames = FrameReader{ .data = out };
            var n: usize = 0;
            while (try frames.next()) |_| n += 1;
            try std.testing.expectEqual(@as(usize, 5), n);
        }
    }.run;
    try std.testing.checkAllAllocationFailures(std.testing.allocator, run, .{});
}

test "every zsss export refuses NULL with a non-zero length instead of dereferencing it" {
    const P = ?[*]const u8;
    const split: *const fn (P, usize, u8, u8) callconv(.c) ZsssBuffer = @ptrCast(&zsss_split);
    const combine: *const fn (P, usize) callconv(.c) ZsssBuffer = @ptrCast(&zsss_combine);
    const generate: *const fn (P, usize, u8, P, usize, P, usize, u8, bool) callconv(.c) ZsssBuffer = @ptrCast(&zsss_slip39_generate);
    const slip_combine: *const fn (P, usize, P, usize) callconv(.c) ZsssBuffer = @ptrCast(&zsss_slip39_combine);
    const embed: *const fn (P, usize, P, usize, P, usize, i16) callconv(.c) ZsssBuffer = @ptrCast(&zsss_stego_embed);
    const extract: *const fn (P, usize, P, usize, i16) callconv(.c) ZsssBuffer = @ptrCast(&zsss_stego_extract);
    const issue: *const fn (P, usize, P, P, usize, P, usize, u8, P, usize, P, usize, i64, i64) callconv(.c) ZsssBuffer = @ptrCast(&zsss_ticket_issue);
    const ticket_verify: *const fn (P, usize, P, usize, P, P, usize, i64, ?*ZsssTicketInfo) callconv(.c) i32 = @ptrCast(&zsss_ticket_verify);
    const ticket_info_free: *const fn (?*ZsssTicketInfo) callconv(.c) void = @ptrCast(&zsss_ticket_info_free);
    const capacity: *const fn (P, usize, ?*usize) callconv(.c) i32 = @ptrCast(&zsss_ticket_capacity);

    const bytes = "0123456789abcdef";
    const specs = [_]u8{ 2, 3 };
    const bad = ZSSS_ERR_INVALID_INPUT;
    const expectRefused = struct {
        fn check(buf: ZsssBuffer) !void {
            defer zsss_free(buf);
            try std.testing.expectEqual(ZSSS_ERR_INVALID_INPUT, buf.error_code);
            try std.testing.expect(buf.data == null);
        }
    }.check;

    try expectRefused(split(null, 16, 2, 3));
    try expectRefused(combine(null, 16));
    try expectRefused(generate(null, 16, 1, &specs, 1, null, 0, 0, true));
    try expectRefused(generate(bytes, 16, 1, null, 1, null, 0, 0, true));
    try expectRefused(slip_combine(null, 16, null, 0));
    try expectRefused(embed(null, 16, bytes, 16, null, 0, -1));
    try expectRefused(embed(bytes, 16, null, 16, null, 0, -1));
    // A NULL password with a length would have embedded the data unencrypted.
    try expectRefused(embed(bytes, 16, bytes, 16, null, 4, -1));
    try expectRefused(extract(null, 16, null, 0, -1));
    try expectRefused(extract(bytes, 16, null, 4, -1));
    var key: [32]u8 = @splat(5);
    try expectRefused(issue(null, 16, &key, bytes, 4, bytes, 4, 0, null, 0, null, 0, 1, 2));
    try expectRefused(issue(bytes, 16, null, bytes, 4, bytes, 4, 0, null, 0, null, 0, 1, 2));
    try expectRefused(issue(bytes, 16, &key, null, 4, bytes, 4, 0, null, 0, null, 0, 1, 2));
    try expectRefused(issue(bytes, 16, &key, bytes, 4, null, 4, 0, null, 0, null, 0, 1, 2));
    try expectRefused(issue(bytes, 16, &key, bytes, 4, bytes, 4, 0, null, 3, null, 0, 1, 2));
    try expectRefused(issue(bytes, 16, &key, bytes, 4, bytes, 4, 0, null, 0, null, 3, 1, 2));

    var info: ZsssTicketInfo = undefined;
    try std.testing.expectEqual(bad, ticket_verify(null, 16, bytes, 4, &key, null, 0, 1, &info));
    try std.testing.expectEqual(bad, ticket_verify(bytes, 16, null, 4, &key, null, 0, 1, &info));
    try std.testing.expectEqual(bad, ticket_verify(bytes, 16, bytes, 4, null, null, 0, 1, &info));
    // A NULL event with a length would have let any event in.
    try std.testing.expectEqual(bad, ticket_verify(bytes, 16, bytes, 4, &key, null, 4, 1, &info));
    try std.testing.expectEqual(bad, ticket_verify(bytes, 16, bytes, 4, &key, null, 0, 1, null));
    try std.testing.expectEqual(null, info.event_id);
    const read: *const fn (P, usize, P, usize, ?*ZsssTicketInfo) callconv(.c) i32 = @ptrCast(&zsss_ticket_read);
    try std.testing.expectEqual(bad, read(null, 16, bytes, 4, &info));
    try std.testing.expectEqual(bad, read(bytes, 16, null, 4, &info));
    try std.testing.expectEqual(bad, read(bytes, 16, bytes, 4, null));
    try std.testing.expectEqual(bad, zsss_ticket_keygen(null, &key));
    try std.testing.expectEqual(bad, zsss_ticket_keygen(&key, null));
    try std.testing.expectEqual(bad, zsss_ticket_public_key(null, &key));
    try std.testing.expectEqual(bad, zsss_ticket_public_key(&key, null));
    ticket_info_free(null);
    var per_ticket: usize = 99;
    try std.testing.expectEqual(@as(i32, 0), capacity(null, 16, &per_ticket));
    try std.testing.expectEqual(@as(usize, 0), per_ticket);
    try std.testing.expectEqual(@as(i32, 0), capacity(bytes, 16, null));

    // Zero lengths keep their existing codes; NULL is fine there.
    try std.testing.expectEqual(ZSSS_ERR_EMPTY_SECRET, split(null, 0, 2, 3).error_code);
    try std.testing.expectEqual(ZSSS_ERR_NO_SHARES, combine(null, 0).error_code);
    try std.testing.expectEqual(ZSSS_ERR_NO_SHARES, slip_combine(null, 0, null, 0).error_code);
}

test "FFI split and combine" {
    zsss_init();

    const secret = "Test secret for FFI";
    const result = zsss_split(secret.ptr, secret.len, 3, 5);
    defer zsss_free(result);

    try std.testing.expect(result.error_code == ZSSS_OK);
    try std.testing.expect(result.data != null);

    // Combine using the same buffer
    const combined = zsss_combine(result.data.?, result.len);
    defer zsss_free(combined);

    try std.testing.expect(combined.error_code == ZSSS_OK);
    try std.testing.expectEqualStrings(secret, combined.data.?[0..combined.len]);
}

/// Extract the Nth length-prefixed share frame (including its 4-byte length
/// prefix) from a `zsss_split` output buffer. Returns an empty slice if absent.
fn nthShareFrame(buf: []const u8, n: usize) []const u8 {
    var pos: usize = 0;
    var idx: usize = 0;
    while (buf.len - pos >= 4) {
        const len: u32 = @as(u32, buf[pos]) |
            (@as(u32, buf[pos + 1]) << 8) |
            (@as(u32, buf[pos + 2]) << 16) |
            (@as(u32, buf[pos + 3]) << 24);
        const start = pos;
        pos += 4;
        if (len > buf.len - pos) break;
        pos += len;
        if (idx == n) return buf[start..pos];
        idx += 1;
    }
    return buf[0..0];
}

// Regression for audit finding X-3: feeding `zsss_combine` shares drawn from
// two INDEPENDENT splits of the SAME secret (same n,k, distinct indices) used
// to SIGSEGV via a double-free on the secret-verification failure path. It must
// now return a clean negative error code and never crash. This is the exact
// shape reproduced from the Rust seed-recovery path.
test "FFI combine mismatched same-secret shares returns error, no crash" {
    zsss_init();

    const secret = "SAME-SECRET-FOR-FFI-MIX-TEST!!!!";
    const split_a = zsss_split(secret.ptr, secret.len, 3, 5);
    defer zsss_free(split_a);
    const split_b = zsss_split(secret.ptr, secret.len, 3, 5);
    defer zsss_free(split_b);

    try std.testing.expectEqual(ZSSS_OK, split_a.error_code);
    try std.testing.expectEqual(ZSSS_OK, split_b.error_code);

    const buf_a = split_a.data.?[0..split_a.len];
    const buf_b = split_b.data.?[0..split_b.len];

    // Distinct indices (A#1, B#2, B#3) from two splits: must surface as an error code,
    // not a crash.
    const a = std.testing.allocator;
    var combo: std.ArrayList(u8) = .empty;
    defer combo.deinit(a);
    try combo.appendSlice(a, nthShareFrame(buf_a, 0));
    try combo.appendSlice(a, nthShareFrame(buf_b, 1));
    try combo.appendSlice(a, nthShareFrame(buf_b, 2));

    const result = zsss_combine(combo.items.ptr, combo.items.len);
    defer zsss_free(result);

    // No SIGSEGV reaching here is the primary assertion. Each split has its own random
    // set identifier, so the mix is refused before any interpolation.
    try std.testing.expect(result.error_code != ZSSS_OK);
    try std.testing.expectEqual(ZSSS_ERR_SHARE_SET_MISMATCH, result.error_code);
}

test "FFI combine refuses a share past the threshold that is not on the shares' polynomial" {
    const a = std.testing.allocator;
    const secret = "sixteen-byte-sec";
    const split = zsss_split(secret.ptr, secret.len, 3, 5);
    defer zsss_free(split);
    try std.testing.expectEqual(ZSSS_OK, split.error_code);
    const buf = split.data.?[0..split.len];

    // Re-serialise the fourth share with one bit flipped, so its CRC is valid again.
    const frame = nthShareFrame(buf, 3);
    var share = try Share.deserialize(a, frame[4..]);
    defer share.deinit(a);
    share.data[5] ^= 0x01;
    const tampered = try share.serialize(a);
    defer a.free(tampered);

    var combo: std.ArrayList(u8) = .empty;
    defer combo.deinit(a);
    for (0..3) |i| try combo.appendSlice(a, nthShareFrame(buf, i));
    var prefix: [4]u8 = undefined;
    std.mem.writeInt(u32, &prefix, @intCast(tampered.len), .little);
    try combo.appendSlice(a, &prefix);
    try combo.appendSlice(a, tampered);

    const r = zsss_combine(combo.items.ptr, combo.items.len);
    defer zsss_free(r);
    try std.testing.expectEqual(ZSSS_ERR_SECRET_VERIFICATION_FAILED, r.error_code);

    // The same four frames untampered recover.
    const ok = zsss_combine(buf.ptr, nthShareFrame(buf, 0).len * 4);
    defer zsss_free(ok);
    try std.testing.expectEqual(ZSSS_OK, ok.error_code);
    try std.testing.expectEqualStrings(secret, ok.data.?[0..ok.len]);
}

test "FFI combine: version-1 shares, mixed splits and a corrupted share each get their own code" {
    const a = std.testing.allocator;
    const secret = "native share format v2";

    // A well-formed version-1 share (header, secret_id, length, data, CRC) is refused.
    var v1 = [_]u8{ 1, 2, 3, 1, 0xde, 0xad, 0xbe, 0xef, 3, 0, 0, 0, 0x11, 0x22, 0x33, 0, 0, 0, 0 };
    std.mem.writeInt(u32, v1[15..19], std.hash.Crc32.hash(v1[0..15]), .little);
    var framed: [4 + v1.len]u8 = undefined;
    std.mem.writeInt(u32, framed[0..4], v1.len, .little);
    @memcpy(framed[4..], &v1);
    const r_v1 = zsss_combine(&framed, framed.len);
    defer zsss_free(r_v1);
    try std.testing.expectEqual(ZSSS_ERR_UNSUPPORTED_FORMAT_VERSION, r_v1.error_code);

    const split_a = zsss_split(secret.ptr, secret.len, 2, 3);
    defer zsss_free(split_a);
    const split_b = zsss_split(secret.ptr, secret.len, 2, 3);
    defer zsss_free(split_b);
    const buf_a = split_a.data.?[0..split_a.len];
    const buf_b = split_b.data.?[0..split_b.len];

    // Two splits of one secret: different set identifiers.
    var mixed: std.ArrayList(u8) = .empty;
    defer mixed.deinit(a);
    try mixed.appendSlice(a, nthShareFrame(buf_a, 0));
    try mixed.appendSlice(a, nthShareFrame(buf_b, 1));
    const r_mix = zsss_combine(mixed.items.ptr, mixed.items.len);
    defer zsss_free(r_mix);
    try std.testing.expectEqual(ZSSS_ERR_SHARE_SET_MISMATCH, r_mix.error_code);

    // Exactly a threshold of shares, one corrupted with its CRC recomputed: the digest.
    var share = try Share.deserialize(a, nthShareFrame(buf_a, 1)[4..]);
    defer share.deinit(a);
    share.data[main.PAYLOAD_OVERHEAD] ^= 0x01;
    const tampered = try share.serialize(a);
    defer a.free(tampered);
    var corrupt: std.ArrayList(u8) = .empty;
    defer corrupt.deinit(a);
    try corrupt.appendSlice(a, nthShareFrame(buf_a, 0));
    var prefix: [4]u8 = undefined;
    std.mem.writeInt(u32, &prefix, @intCast(tampered.len), .little);
    try corrupt.appendSlice(a, &prefix);
    try corrupt.appendSlice(a, tampered);
    const r_bad = zsss_combine(corrupt.items.ptr, corrupt.items.len);
    defer zsss_free(r_bad);
    try std.testing.expectEqual(ZSSS_ERR_SECRET_VERIFICATION_FAILED, r_bad.error_code);

    // The untouched pair recovers.
    const ok = zsss_combine(buf_a.ptr, buf_a.len);
    defer zsss_free(ok);
    try std.testing.expectEqual(ZSSS_OK, ok.error_code);
    try std.testing.expectEqualStrings(secret, ok.data.?[0..ok.len]);
}

/// Shares written by zig-forge ae46b99a (format version 1), see main.zig v1_fixtures.
const v1_fixtures = [_][]const u8{
    @embedFile("testdata/v1-native-share-1.sss"),
    @embedFile("testdata/v1-native-share-2.sss"),
    @embedFile("testdata/v1-native-share-3.sss"),
};

/// [len: u32 LE][share]... as zsss_split emits and quantum_vault's concat_shares_to_buffer
/// rebuilds from stored shares.
fn frameShares(a: Allocator, shares: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (shares) |share| {
        var prefix: [4]u8 = undefined;
        std.mem.writeInt(u32, &prefix, @intCast(share.len), .little);
        try out.appendSlice(a, &prefix);
        try out.appendSlice(a, share);
    }
    return out.toOwnedSlice(a);
}

test "FFI combine reports real version-1 shares with their own code, however they arrive" {
    const a = std.testing.allocator;
    const legacy = ZSSS_ERR_UNSUPPORTED_FORMAT_VERSION;

    // Two of the v1 backup, as quantum_vault 1.0.x stored it.
    const pair = try frameShares(a, &.{ v1_fixtures[0], v1_fixtures[2] });
    defer a.free(pair);
    const r = zsss_combine(pair.ptr, pair.len);
    defer zsss_free(r);
    try std.testing.expectEqual(legacy, r.error_code);
    try std.testing.expect(std.mem.startsWith(u8, std.mem.span(zsss_error_message(legacy)), "Share is in an older zsss format"));

    // A v1 share anywhere in the set wins over a v2 share's own error: here a v2 share with
    // a broken CRC comes first.
    const secret = "a new v2 secret";
    const split = zsss_split(secret.ptr, secret.len, 2, 3);
    defer zsss_free(split);
    var v2 = try a.dupe(u8, nthShareFrame(split.data.?[0..split.len], 0)[4..]);
    defer a.free(v2);
    v2[v2.len - 1] ^= 0xff;
    const mixed = try frameShares(a, &.{ v2, v1_fixtures[1] });
    defer a.free(mixed);
    const r_mixed = zsss_combine(mixed.ptr, mixed.len);
    defer zsss_free(r_mixed);
    try std.testing.expectEqual(legacy, r_mixed.error_code);

    // The photo path: a v1 share embedded in one layer of a carrier, as quantum_vault's
    // shamir_split_to_photos does, and extracted again.
    const carrier = try a.alloc(u8, 320 * 320 * 3);
    defer a.free(carrier);
    for (carrier, 0..) |*px, i| px.* = @truncate(i *% 29);
    try stego.embedInPixelsWithLayer(a, carrier, v1_fixtures[0], "photo password", 7);
    const extracted = try stego.extractFromPixelsWithLayer(a, carrier, "photo password", 7);
    defer a.free(extracted);
    const from_photos = try frameShares(a, &.{ extracted, v1_fixtures[1] });
    defer a.free(from_photos);
    const r_photo = zsss_combine(from_photos.ptr, from_photos.len);
    defer zsss_free(r_photo);
    try std.testing.expectEqual(legacy, r_photo.error_code);

    // A version that never existed is a different code from the legacy one.
    var future = try a.dupe(u8, v1_fixtures[0]);
    defer a.free(future);
    future[0] = 3;
    const unknown = try frameShares(a, &.{future});
    defer a.free(unknown);
    const r_unknown = zsss_combine(unknown.ptr, unknown.len);
    defer zsss_free(r_unknown);
    try std.testing.expect(r_unknown.error_code != legacy and r_unknown.error_code != ZSSS_OK);
}

test "FFI SLIP-39 generate and combine, single group" {
    const master_secret = [_]u8{
        0xBB, 0x54, 0xAA, 0xC4, 0xB8, 0x9D, 0xC8, 0x68,
        0xBA, 0x37, 0xD9, 0xCC, 0x21, 0xB2, 0xCE, 0xCE,
    };
    // One group, 3 of 5.
    const specs = [_]u8{ 3, 5 };
    const passphrase = "TREZOR";

    const generated = zsss_slip39_generate(
        &master_secret,
        master_secret.len,
        1,
        &specs,
        1,
        passphrase.ptr,
        passphrase.len,
        0,
        true,
    );
    defer zsss_free(generated);
    try std.testing.expectEqual(ZSSS_OK, generated.error_code);

    // Feed back three of the five frames.
    const a = std.testing.allocator;
    var combo: std.ArrayList(u8) = .empty;
    defer combo.deinit(a);
    const buf = generated.data.?[0..generated.len];
    for ([_]usize{ 0, 2, 4 }) |i| {
        try combo.appendSlice(a, nthShareFrame(buf, i));
    }

    const combined = zsss_slip39_combine(combo.items.ptr, combo.items.len, passphrase.ptr, passphrase.len);
    defer zsss_free(combined);
    try std.testing.expectEqual(ZSSS_OK, combined.error_code);
    try std.testing.expectEqualSlices(u8, &master_secret, combined.data.?[0..combined.len]);

    // Two frames is below the member threshold: a clean error, not a crash.
    var short: std.ArrayList(u8) = .empty;
    defer short.deinit(a);
    try short.appendSlice(a, nthShareFrame(buf, 0));
    try short.appendSlice(a, nthShareFrame(buf, 2));
    const insufficient = zsss_slip39_combine(short.items.ptr, short.items.len, passphrase.ptr, passphrase.len);
    defer zsss_free(insufficient);
    try std.testing.expectEqual(ZSSS_ERR_SLIP39_INVALID_SHARE_SET, insufficient.error_code);
}

test "FFI SLIP-39 combine refuses a repeated share, bytes that are not whole frames and a NULL passphrase with a length" {
    const master_secret: [16]u8 = @splat(0x42);
    const specs = [_]u8{ 2, 3 };
    const generated = zsss_slip39_generate(&master_secret, master_secret.len, 1, &specs, 1, null, 0, 0, true);
    defer zsss_free(generated);
    try std.testing.expectEqual(ZSSS_OK, generated.error_code);
    const buf = generated.data.?[0..generated.len];
    const a = std.testing.allocator;

    var pair: std.ArrayList(u8) = .empty;
    defer pair.deinit(a);
    try pair.appendSlice(a, nthShareFrame(buf, 0));
    try pair.appendSlice(a, nthShareFrame(buf, 1));

    // [s0, s0, s1] for a 2-of-3 group: s0 twice.
    var dup: std.ArrayList(u8) = .empty;
    defer dup.deinit(a);
    try dup.appendSlice(a, nthShareFrame(buf, 0));
    try dup.appendSlice(a, pair.items);
    const r_dup = zsss_slip39_combine(dup.items.ptr, dup.items.len, null, 0);
    defer zsss_free(r_dup);
    try std.testing.expectEqual(ZSSS_ERR_SLIP39_INVALID_SHARE_SET, r_dup.error_code);

    // [s0, s1] followed by bytes that are not a whole frame: a length running past the end,
    // and 1-3 stray bytes too short to be a length prefix.
    for ([_][]const u8{ &.{ 0xff, 0xff, 0xff, 0x7f, 'x' }, &.{ 5, 0, 0, 0, 'a', 'b' }, &.{0}, &.{ 0, 0, 0 } }) |tail| {
        var trailing: std.ArrayList(u8) = .empty;
        defer trailing.deinit(a);
        try trailing.appendSlice(a, pair.items);
        try trailing.appendSlice(a, tail);
        const r = zsss_slip39_combine(trailing.items.ptr, trailing.items.len, null, 0);
        defer zsss_free(r);
        try std.testing.expectEqual(ZSSS_ERR_INVALID_INPUT, r.error_code);
    }

    // NULL with a non-zero length is a caller bug, not the empty passphrase: a backup made
    // that way would be encrypted under "" while the caller believes it has a passphrase.
    const r_null = zsss_slip39_combine(pair.items.ptr, pair.items.len, null, 5);
    defer zsss_free(r_null);
    try std.testing.expectEqual(ZSSS_ERR_INVALID_INPUT, r_null.error_code);
    const g_null = zsss_slip39_generate(&master_secret, master_secret.len, 1, &specs, 1, null, 5, 0, true);
    defer zsss_free(g_null);
    try std.testing.expectEqual(ZSSS_ERR_INVALID_INPUT, g_null.error_code);

    // [s0, s1], exactly framed, recovers.
    const ok = zsss_slip39_combine(pair.items.ptr, pair.items.len, null, 0);
    defer zsss_free(ok);
    try std.testing.expectEqual(ZSSS_OK, ok.error_code);
    try std.testing.expectEqualSlices(u8, &master_secret, ok.data.?[0..ok.len]);
}

test "FFI SLIP-39 generate rejects a too-short secret and a bad group spec" {
    const short_secret = [_]u8{ 1, 2, 3, 4 };
    const specs = [_]u8{ 2, 3 };
    const too_short = zsss_slip39_generate(&short_secret, short_secret.len, 1, &specs, 1, null, 0, 1, true);
    defer zsss_free(too_short);
    try std.testing.expectEqual(ZSSS_ERR_SLIP39_INVALID_CONFIG, too_short.error_code);

    const secret: [16]u8 = @splat(0x42);
    // Group threshold above the number of groups.
    const bad_gt = zsss_slip39_generate(&secret, secret.len, 3, &specs, 1, null, 0, 1, true);
    defer zsss_free(bad_gt);
    try std.testing.expectEqual(ZSSS_ERR_SLIP39_INVALID_CONFIG, bad_gt.error_code);

    // Iteration exponent out of the 4-bit field's range.
    const bad_e = zsss_slip39_generate(&secret, secret.len, 1, &specs, 1, null, 0, 16, true);
    defer zsss_free(bad_e);
    try std.testing.expectEqual(ZSSS_ERR_SLIP39_INVALID_CONFIG, bad_e.error_code);
}

test "FFI SLIP-39 multi-group round-trip" {
    const master_secret: [32]u8 = @splat(0x5A);
    // Three groups: 1of1, 2of3, 2of2; two groups required.
    const specs = [_]u8{ 1, 1, 2, 3, 2, 2 };

    const generated = zsss_slip39_generate(&master_secret, master_secret.len, 2, &specs, 3, null, 0, 0, true);
    defer zsss_free(generated);
    try std.testing.expectEqual(ZSSS_OK, generated.error_code);

    const buf = generated.data.?[0..generated.len];
    const a = std.testing.allocator;
    var combo: std.ArrayList(u8) = .empty;
    defer combo.deinit(a);
    // Group 0's only share (frame 0) plus two of group 1's three (frames 1, 3).
    for ([_]usize{ 0, 1, 3 }) |i| {
        try combo.appendSlice(a, nthShareFrame(buf, i));
    }

    const combined = zsss_slip39_combine(combo.items.ptr, combo.items.len, null, 0);
    defer zsss_free(combined);
    try std.testing.expectEqual(ZSSS_OK, combined.error_code);
    try std.testing.expectEqualSlices(u8, &master_secret, combined.data.?[0..combined.len]);
}

// Mixing shares of two DIFFERENT secrets with overlapping indices must also be
// rejected cleanly (duplicate-index / secret-id mismatch), never crash.
test "FFI combine cross-secret shares with colliding indices returns error" {
    zsss_init();

    const secret_a = "AAAAAAAAAAAAAAAA";
    const secret_b = "BBBBBBBBBBBBBBBB";
    const split_a = zsss_split(secret_a.ptr, secret_a.len, 3, 5);
    defer zsss_free(split_a);
    const split_b = zsss_split(secret_b.ptr, secret_b.len, 3, 5);
    defer zsss_free(split_b);

    const a = std.testing.allocator;
    var combo: std.ArrayList(u8) = .empty;
    defer combo.deinit(a);
    // Full concatenation -> indices 1..5 appear twice -> duplicate index.
    try combo.appendSlice(a, split_a.data.?[0..split_a.len]);
    try combo.appendSlice(a, split_b.data.?[0..split_b.len]);

    const result = zsss_combine(combo.items.ptr, combo.items.len);
    defer zsss_free(result);
    try std.testing.expect(result.error_code != ZSSS_OK);
}

// Crypto test campaign 2026-10-11, track E E-3: a frame length near 2^32 made `pos + len`
// wrap on the 32-bit Android archives, so the bound passed and the frame was read past the
// buffer. The parsers compare the length with what remains, and a buffer whose frames do
// not consume it exactly is refused. On a 64-bit host the bound passes either way; the
// wasm32 run of the same binary is what proves it.
test "FFI combine: a frame length near 2^32 is refused, never read, on every target" {
    zsss_init();
    for ([_]u32{ 0xFFFFFFFD, 0xFFFFFFFF, 0xFFFFFFF0 }) |len| {
        var buf: [8]u8 = @splat(0);
        std.mem.writeInt(u32, buf[0..4], len, .little);
        const r = zsss_combine(&buf, buf.len);
        defer zsss_free(r);
        try std.testing.expectEqual(ZSSS_ERR_INVALID_INPUT, r.error_code);
        const s = zsss_slip39_combine(&buf, buf.len, null, 0);
        defer zsss_free(s);
        try std.testing.expectEqual(ZSSS_ERR_INVALID_INPUT, s.error_code);
    }
    // The same length after one good frame: the whole buffer is refused.
    const secret = "frame-bound-test";
    const split = zsss_split(secret.ptr, secret.len, 2, 3);
    defer zsss_free(split);
    try std.testing.expectEqual(ZSSS_OK, split.error_code);
    const first = nthShareFrame(split.data.?[0..split.len], 0);
    var mixed: std.ArrayList(u8) = .empty;
    defer mixed.deinit(std.testing.allocator);
    try mixed.appendSlice(std.testing.allocator, first);
    try mixed.appendSlice(std.testing.allocator, &[_]u8{ 0xFD, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0 });
    const r = zsss_combine(mixed.items.ptr, mixed.items.len);
    defer zsss_free(r);
    try std.testing.expectEqual(ZSSS_ERR_INVALID_INPUT, r.error_code);
}

test "a layer number that is no layer is refused, not taken for the whole image" {
    try std.testing.expectEqual(null, try layerOf(-1));
    try std.testing.expectEqual(0, try layerOf(0));
    try std.testing.expectEqual(255, try layerOf(255));
    for ([_]i16{ -2, 256, 259, std.math.minInt(i16), std.math.maxInt(i16) }) |slot|
        try std.testing.expectError(error.NoSuchLayer, layerOf(slot));
    const png = "\x89PNG\r\n\x1a\n";
    try std.testing.expectEqual(ZSSS_ERR_INVALID_INPUT, zsss_stego_embed(png, png.len, "x", 1, null, 0, 259).error_code);
    try std.testing.expectEqual(ZSSS_ERR_INVALID_INPUT, zsss_stego_extract(png, png.len, null, 0, 259).error_code);
}

test "tickets through the C ABI: issue, verify, and each reason to refuse" {
    var secret: [32]u8 = undefined;
    var public: [32]u8 = undefined;
    var again: [32]u8 = undefined;
    try std.testing.expectEqual(ZSSS_OK, zsss_ticket_keygen(&secret, &public));
    try std.testing.expectEqual(ZSSS_OK, zsss_ticket_public_key(&secret, &again));
    try std.testing.expectEqual(public, again);

    const a = std.testing.allocator;
    const pixels = try a.alloc(u8, 1024 * 1024 * 3);
    defer a.free(pixels);
    @memset(pixels, 120);
    var image: stego.PngImage = .{ .width = 1024, .height = 1024, .bit_depth = 8, .color_type = 2, .pixels = pixels, .allocator = a };
    const png = try stego.encodePng(a, &image);
    defer a.free(png);
    var room: usize = 0;
    try std.testing.expectEqual(256, zsss_ticket_capacity(png.ptr, png.len, &room));
    try std.testing.expectEqual(1536 - 37, room);

    const out = zsss_ticket_issue(png.ptr, png.len, &secret, "EVENT", 5, "pw", 2, 4, "A-1", 3, null, 0, 100, 200);
    defer zsss_free(out);
    try std.testing.expectEqual(ZSSS_OK, out.error_code);
    try std.testing.expectEqual(ZSSS_ERR_INVALID_INPUT, zsss_ticket_issue(png.ptr, png.len, &secret, "EV\nENT", 6, "pw", 2, 4, null, 0, null, 0, 100, 200).error_code);
    try std.testing.expectEqual(ZSSS_ERR_INVALID_INPUT, zsss_ticket_issue(png.ptr, png.len, &secret, "EVENT", 5, "pw", 2, 4, null, 0, null, 0, 200, 200).error_code);
    try std.testing.expectEqual(ZSSS_ERR_INVALID_INPUT, zsss_ticket_issue(png.ptr, png.len, null, "EVENT", 5, "pw", 2, 4, null, 0, null, 0, 100, 200).error_code);

    var said: ZsssTicketInfo = undefined;
    try std.testing.expectEqual(ZSSS_OK, zsss_ticket_read(out.data, out.len, "pw", 2, &said));
    try std.testing.expectEqualStrings("EVENT", said.event_id.?[0..said.event_id_len]);
    zsss_ticket_info_free(&said);
    try std.testing.expectEqual(ZSSS_ERR_TICKET_NOT_FOUND, zsss_ticket_read(out.data, out.len, "no", 2, &said));
    try std.testing.expectEqual(null, said.event_id);

    var wrong = public;
    wrong[0] ^= 1;
    const Case = struct { pw: []const u8, key: *const [32]u8, event: ?[]const u8, now: i64, code: i32 };
    for ([_]Case{
        .{ .pw = "pw", .key = &public, .event = "EVENT", .now = 199, .code = ZSSS_OK },
        .{ .pw = "pw", .key = &public, .event = null, .now = 199, .code = ZSSS_OK },
        .{ .pw = "pw", .key = &public, .event = "EVENT", .now = 200, .code = ZSSS_ERR_TICKET_EXPIRED },
        .{ .pw = "pw", .key = &public, .event = "OTHER", .now = 199, .code = ZSSS_ERR_TICKET_OTHER_EVENT },
        .{ .pw = "pw", .key = &wrong, .event = "EVENT", .now = 199, .code = ZSSS_ERR_TICKET_INVALID },
        .{ .pw = "PW", .key = &public, .event = "EVENT", .now = 199, .code = ZSSS_ERR_TICKET_NOT_FOUND },
    }) |case| {
        var info: ZsssTicketInfo = undefined;
        const event: []const u8 = case.event orelse "";
        const code = zsss_ticket_verify(out.data, out.len, case.pw.ptr, case.pw.len, case.key, if (case.event != null) event.ptr else null, event.len, case.now, &info);
        defer zsss_ticket_info_free(&info);
        try std.testing.expectEqual(case.code, code);
        const signed = code == ZSSS_OK or code == ZSSS_ERR_TICKET_EXPIRED or code == ZSSS_ERR_TICKET_OTHER_EVENT;
        try std.testing.expectEqual(signed, info.event_id != null);
        if (!signed) continue;
        try std.testing.expectEqualStrings("EVENT", info.event_id.?[0..info.event_id_len]);
        try std.testing.expectEqualStrings("A-1", info.seat.?[0..info.seat_len]);
        try std.testing.expectEqual(null, info.tier);
        try std.testing.expectEqual(4, info.layer);
        try std.testing.expectEqual(200, info.expires_at);
    }
}
